import Foundation
#if canImport(AppKit)
import AppKit
#endif

/// One icon ready to publish beside the feed: the bytes and the content-hashed name the row carries.
public struct FeedIcon: Sendable, Equatable {
    public var app: String
    public var name: String
    public var data: Data
    public init(app: String, name: String, data: Data) { self.app = app; self.name = name; self.data = data }
}

/// Where a row's icon bytes come from, read-only and never invented. The name is the SHA-256 of its
/// bytes, so a cached file whose hash does not match the row is not used.
public struct IconStore: Sendable {
    /// The local cache the Launcher keeps: `<sha>-icon.png` (a row's own name) and `<bundleID>.png`.
    public var directory: URL?
    /// Download the app at this release-DMG address and return its bundle's icon PNG, or nil.
    public var fromBundle: (@Sendable (URL) -> Data?)?

    public init(directory: URL? = nil, fromBundle: (@Sendable (URL) -> Data?)? = nil) {
        self.directory = directory; self.fromBundle = fromBundle
    }

    func named(_ name: String) -> Data? {
        guard let directory else { return nil }
        return try? Data(contentsOf: directory.appendingPathComponent(name))
    }

    func bundle(_ id: String?) -> Data? {
        guard let directory, let id, !id.isEmpty else { return nil }
        return try? Data(contentsOf: directory.appendingPathComponent("\(id).png"))
    }

    /// The app's own bundle, the only source a fresh machine is guaranteed to reach: the row's
    /// address is its release DMG, streamed to a temp file and read read-only.
    func fromRelease(_ url: String?) -> Data? {
        guard let fromBundle, let url, let address = URL(string: url),
              address.pathExtension.lowercased() == "dmg" else { return nil }
        return fromBundle(address)
    }

    /// The cache the Launcher keeps on this Mac, or nil when it has none yet.
    public static var launcherCache: URL? {
        let url = URL(fileURLWithPath: NSHomeDirectory() + "/Library/KHUpdater/state/icons")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
}

/// Reading the icon out of a release DMG: streamed to a temp file (a 1.4 GB image never sits in
/// memory), mounted read-only, the single app's icon read, then detached and removed.
public enum FeedIconDerivation {
    public static func bundleIcon(from address: URL) -> Data? {
        guard let file = download(address) else { return nil }
        defer { try? FileManager.default.removeItem(at: file) }
        return (try? AppMeta.read(dmg: file.path))?.iconPNG
    }

    static func download(_ address: URL) -> URL? {
        var request = URLRequest(url: address, timeoutInterval: 600)
        request.setValue("Studio Launcher KH feed icons", forHTTPHeaderField: "User-Agent")
        let semaphore = DispatchSemaphore(value: 0)
        var saved: URL?
        URLSession.shared.downloadTask(with: request) { file, response, error in
            defer { semaphore.signal() }
            guard error == nil, let file, let http = response as? HTTPURLResponse, http.statusCode == 200 else { return }
            let dest = FileManager.default.temporaryDirectory.appendingPathComponent("khu-icon-\(UUID().uuidString).dmg")
            if (try? FileManager.default.copyItem(at: file, to: dest)) != nil { saved = dest }
        }.resume()
        _ = semaphore.wait(timeout: .now() + 660)
        return saved
    }
}

extension FeedGenerator {
    /// Give every row an icon whose bytes we can publish. A row that already names an icon keeps it
    /// when those exact bytes are held; every other row gets `<sha12>-icon.png` from its bundle (the
    /// local cache first, then its release DMG). Returns the feed to sign, the bytes to upload beside
    /// it, and one line per row that could not get one — so a card that shows a placeholder says so,
    /// and a row pointing at nothing is never silent.
    public static func attachIcons(_ feed: Feed, store: IconStore) -> (feed: Feed, icons: [FeedIcon], lines: [String]) {
        var feed = feed
        var icons: [FeedIcon] = []
        var lines: [String] = []
        for app in feed.apps.keys.sorted() {
            guard var row = feed.apps[app] else { continue }
            var data: Data?
            if let name = row.icon, let held = store.named(name), Signing.sha256Hex(held) == row.iconSha256 {
                data = held
            } else {
                data = store.bundle(row.bundleID) ?? store.fromRelease(row.url)
            }
            guard let data else {
                lines.append("icon: \(app) has no icon; its card shows a placeholder")
                continue
            }
            let sha = Signing.sha256Hex(data)
            let name = "\(sha.prefix(12))-icon.png"
            row.icon = name; row.iconSha256 = sha
            feed.apps[app] = row
            icons.append(FeedIcon(app: app, name: name, data: data))
        }
        return (feed, icons, lines)
    }
}
