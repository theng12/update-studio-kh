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

/// What one read of an app's shipped bundle yields: its icon PNG and its declared minimum macOS. The
/// icon is optional (a helper has none); the floor is set when the bundle declares `LSMinimumSystemVersion`.
public struct BundleFacts: Sendable, Equatable {
    public var icon: Data?
    public var minimumSystem: String?
    public init(icon: Data?, minimumSystem: String?) { self.icon = icon; self.minimumSystem = minimumSystem }
}

/// Where a row's icon bytes come from, read-only and never invented. The name is the SHA-256 of its
/// bytes, so a cached file whose hash does not match the row is not used.
public struct IconStore: Sendable {
    /// The local cache the Launcher keeps: `<sha>-icon.png` (a row's own name) and `<bundleID>.png`.
    public var directory: URL?
    /// Download the app at this release-DMG address and read its shipped bundle once, or nil.
    public var fromBundle: (@Sendable (URL) -> BundleFacts?)?

    public init(directory: URL? = nil, fromBundle: (@Sendable (URL) -> BundleFacts?)? = nil) {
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

    /// The app's own bundle, the source for what the caches cannot answer: a missing icon, or a row
    /// that does not yet carry `min_macos`. The row's address is its release DMG.
    func facts(fromRelease url: String?) -> BundleFacts? {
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

/// Reading the icon and the minimum macOS out of a release DMG: streamed to a temp file (a 1.4 GB
/// image never sits in memory), mounted read-only, the single app's bundle read once, then detached
/// and removed.
public enum FeedIconDerivation {
    public static func bundleFacts(from address: URL) -> BundleFacts? {
        guard let file = download(address) else { return nil }
        defer { try? FileManager.default.removeItem(at: file) }
        guard let meta = try? AppMeta.read(dmg: file.path) else { return nil }
        return BundleFacts(icon: meta.iconPNG, minimumSystem: meta.minimumSystem)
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
    /// Give every row an icon whose bytes we can publish, and every row its `min_macos` when the
    /// bundle declares one. A row that already names an icon keeps it when those exact bytes are held;
    /// every other row gets `<sha12>-icon.png` from its bundle. The bundle is read once and answers
    /// both what the caches could not: a missing icon and a missing `min_macos`. Returns the feed to
    /// sign, the bytes to upload beside it, and one line per row that could not get an icon — so a
    /// card that shows a placeholder says so, and a row pointing at nothing is never silent.
    public static func attachIcons(_ feed: Feed, store: IconStore) -> (feed: Feed, icons: [FeedIcon], lines: [String]) {
        var feed = feed
        var icons: [FeedIcon] = []
        var lines: [String] = []
        for app in feed.apps.keys.sorted() {
            guard var row = feed.apps[app] else { continue }
            var data: Data?
            if let name = row.icon, let held = store.named(name), Signing.sha256Hex(held) == row.iconSha256 {
                data = held
            }
            var minimum: String? = row.extras["min_macos"].flatMap { if case .string(let text) = $0 { return text } else { return nil } }
            // One bundle read answers whatever the caches could not: a missing icon, or a row still
            // lacking `min_macos`. A row with both already known is never mounted.
            var facts: BundleFacts?
            if data == nil || minimum == nil { facts = store.facts(fromRelease: row.url) }
            if data == nil { data = store.bundle(row.bundleID) ?? facts?.icon }
            if minimum == nil { minimum = facts?.minimumSystem }

            if let data {
                let sha = Signing.sha256Hex(data)
                let name = "\(sha.prefix(12))-icon.png"
                row.icon = name; row.iconSha256 = sha
                icons.append(FeedIcon(app: app, name: name, data: data))
            } else {
                lines.append("icon: \(app) has no icon; its card shows a placeholder")
            }
            if let minimum { row.extras["min_macos"] = .string(minimum) }
            feed.apps[app] = row
        }
        return (feed, icons, lines)
    }
}
