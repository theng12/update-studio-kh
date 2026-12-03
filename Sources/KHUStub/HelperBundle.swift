import Foundation

/// A small app bundle around one executable, so Activity Monitor and the menu bar show the
/// product name instead of a bare `khu`. The executable is a hard link to the real file (or a
/// copy when linking is refused): the version tree stays the one the stub owns, and nothing here
/// changes what runs.
public enum HelperBundle {
    /// The executable's own file name is the product name: every process list shows it, even when
    /// the process never registers with LaunchServices.
    public static let helperExecutable = "Studio Launcher KH Agent"
    /// The bundle that executable lives in, and the names a Mac installed before 2026-11-30 used:
    /// an upgrade keeps those bundles where they are and this code still runs them.
    public static let helperBundleName = "Studio Launcher KH Agent.app"
    public static let legacyHelperBundleNames = ["Studio Launcher KH Helper.app", "Update Studio KH Helper.app"]
    public static let legacyHelperExecutables = ["Studio Launcher KH Helper", "Update Studio KH Helper"]
    public static let publisherExecutable = "Update Studio KH Publisher"

    public struct Spec: Sendable {
        public var name: String
        public var bundleID: String
        public var executableName: String
        public var version: String?
        public var icon: URL?
        /// The agent's own Dock icon, so its window is reachable after Close; the other bundles
        /// made here are headless and stay out of the Dock.
        public var dockIcon: Bool

        public init(name: String, bundleID: String, executableName: String, version: String? = nil,
                    icon: URL? = nil, dockIcon: Bool = false) {
            self.name = name
            self.bundleID = bundleID
            self.executableName = executableName
            self.version = version
            self.icon = icon
            self.dockIcon = dockIcon
        }
    }

    /// Create or confirm `<out>/Contents/MacOS/<executableName>` for `source`, and return it.
    @discardableResult
    public static func ensure(_ spec: Spec, source: URL, out: URL, fileManager: FileManager = .default) throws -> URL {
        if let version = spec.version {
            // Loose on purpose: the version is display text here, not a path or a comparison.
            guard !version.isEmpty, !version.contains("/"), !version.contains("..") else {
                throw khuFail("not a version: \(version)")
            }
        }
        guard !spec.executableName.isEmpty, !spec.executableName.contains("/") else {
            throw khuFail("not an executable name: \(spec.executableName)")
        }
        let contents = out.appendingPathComponent("Contents", isDirectory: true)
        let macos = contents.appendingPathComponent("MacOS", isDirectory: true)
        let resources = contents.appendingPathComponent("Resources", isDirectory: true)
        try fileManager.createDirectory(at: macos, withIntermediateDirectories: true)
        let executable = macos.appendingPathComponent(spec.executableName)
        var created = false
        if !fileManager.fileExists(atPath: executable.path) {
            // A copy, never a link: signing the bundle below must not touch the version tree's own
            // binary, and a bundle whose executable is signed only as a bare binary is refused by
            // macOS ("code has no resources but signature indicates they must be present").
            try fileManager.copyItem(at: source, to: executable)
            created = true
        }
        var iconChanged = false
        if let icon = spec.icon, fileManager.fileExists(atPath: icon.path) {
            try fileManager.createDirectory(at: resources, withIntermediateDirectories: true)
            let dest = resources.appendingPathComponent("AppIcon.icns")
            if !fileManager.fileExists(atPath: dest.path) {
                try fileManager.copyItem(at: icon, to: dest)
                iconChanged = true
            }
        }
        let versionKeys = spec.version.map { """
        <key>CFBundleShortVersionString</key><string>\(xml($0))</string>
        <key>CFBundleVersion</key><string>\(xml($0))</string>
        """ } ?? ""
        // The feed is HTTP on the tailnet; inside a bundle macOS applies ATS, unlike the bare
        // binary this replaces. The Launcher's own Info.plist carries the same exception.
        // The agent's bundle carries no LSUIElement: its Dock icon is the one obvious way back to
        // its window after Close (owner, 2026-11-18). The menu-bar icon stays as well.
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
        <key>CFBundleExecutable</key><string>\(xml(spec.executableName))</string>
        <key>CFBundleIdentifier</key><string>\(xml(spec.bundleID))</string>
        <key>CFBundleName</key><string>\(xml(spec.name))</string>
        <key>CFBundleDisplayName</key><string>\(xml(spec.name))</string>
        <key>CFBundleIconFile</key><string>AppIcon</string>
        <key>CFBundlePackageType</key><string>APPL</string>
        \(versionKeys)
        <key>LSMinimumSystemVersion</key><string>13.0</string>
        \(spec.dockIcon ? "" : "<key>LSUIElement</key><true/>")
        <key>NSAppTransportSecurity</key><dict><key>NSExceptionDomains</key><dict><key>ts.net</key><dict><key>NSIncludesSubdomains</key><true/><key>NSExceptionAllowsInsecureHTTPLoads</key><true/></dict></dict></dict>
        </dict>
        </plist>
        """
        let plistURL = contents.appendingPathComponent("Info.plist")
        let plistChanged = (try? String(contentsOf: plistURL, encoding: .utf8)) != plist
        if plistChanged { try AtomicFile.write(Data(plist.utf8), to: plistURL) }
        // The bundle must carry a signature that seals its executable and Resources/, or
        // LaunchServices refuses it ("code has no resources but signature indicates they must be
        // present"). Re-sign whenever created, plist/icon changed, or deep verification fails.
        if created || plistChanged || iconChanged || !isSignedValid(out) { try sign(out) }
        return executable
    }

    private static func isSignedValid(_ bundle: URL) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = ["--verify", "--deep", "--strict", bundle.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    /// Ad-hoc, in place: the bundle is local to this Mac and never handed to anyone.
    private static func sign(_ bundle: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = ["--force", "--sign", "-", bundle.path]
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        try process.run()
        let data = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw khuFail("the helper bundle at \(bundle.path) could not be signed: "
                + "\(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        guard isSignedValid(bundle) else {
            throw khuFail("the helper bundle at \(bundle.path) failed codesign --verify --deep --strict after signing")
        }
    }

    private static func xml(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}
