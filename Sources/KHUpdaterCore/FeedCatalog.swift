import Foundation

/// `catalog.json` — the Launcher's catalog, a projection of the signed feed (CATALOG-SCHEMA.md). One
/// generator, one word source: every field is a feed row's own, so the catalog can never say a
/// different thing than the feed it sits beside. A row missing a required value refuses the whole
/// catalog by naming the app and the field — never a blank field, never a silently dropped app.
public enum FeedCatalog {
    public static let schemaVersion = 1

    /// The app rows a page installs: an app DMG, a gateway and a status app. The helper, an extension
    /// and a plugin are feed rows but not things the catalog installs, so they are not catalogued.
    static let installableKinds: Set<String> = ["app-dmg", "gateway", "status"]

    public static func build(_ feed: Feed, base: URL, now: Date = Date()) throws -> Data {
        var apps: [[String: Any]] = []
        for app in feed.apps.keys.sorted() {
            guard let row = feed.apps[app] else { continue }
            guard installableKinds.contains(row.kind ?? "app-dmg") else { continue }
            func require<T>(_ value: T?, _ field: String) throws -> T {
                guard let value else {
                    throw khuFail("refused: \(app) would be catalogued without \(field); nothing was catalogued")
                }
                return value
            }
            let name = try require(row.name, "name")
            let bundle = try require(row.bundleID, "bundle_id")
            let category = try require(row.type, "type")
            let blurb = try require(row.tagline, "tagline")
            let url = try require(row.url, "url")
            let minOS: String? = row.extras["min_macos"].flatMap { if case .string(let text) = $0 { return text } else { return nil } }
            let minimum = try require(minOS, "min_macos")
            var entry: [String: Any] = [
                "id": app, "name": name, "bundle_id": bundle, "category": category, "blurb": blurb,
                "version": row.version, "download_url": url, "sha256": row.sha256,
                "bytes": row.bytes, "min_macos": minimum
            ]
            // The four words come through the feed row already; the icon resolves against the same
            // site the feed is served from, beside the feed under `artifacts/`.
            if let icon = row.icon {
                entry["icon_url"] = base.appendingPathComponent("artifacts").appendingPathComponent(icon).absoluteString
            }
            apps.append(entry)
        }
        let catalog: [String: Any] = ["schema": schemaVersion, "generated_at": ISO.string(now), "apps": apps]
        return try JSONSerialization.data(withJSONObject: catalog, options: [.prettyPrinted, .sortedKeys])
    }
}
