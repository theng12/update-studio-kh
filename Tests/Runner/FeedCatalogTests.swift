import Foundation

/// FC1–FC3. catalog.json is a projection of the signed feed (CATALOG-SCHEMA.md): a row's own words, the
/// helper left out, and a row missing a required value refusing the whole catalog by naming app + field.
func feedCatalogTests() {
    func row(_ name: String, _ bundle: String, _ type: String, _ tagline: String,
             url: String, minOS: String?, kind: String = "app-dmg") -> FeedApp {
        var r = FeedApp(version: "1.2.3", file: "a.dmg", sha256: String(repeating: "a", count: 64),
                        bytes: 42, kind: kind)
        r.name = name; r.bundleID = bundle; r.type = type; r.tagline = tagline; r.url = url
        if let minOS { r.extras["min_macos"] = .string(minOS) }
        return r
    }
    let base = URL(string: "https://example.invalid/feed/")!

    // FC1. A complete row projects every field, bytes as a number, and no invented value.
    do {
        let feed = Feed(published_at: "2026-11-30T00:00:00Z",
                        apps: ["displays-studio": row("Displays Studio KH", "com.t.displays", "utility",
                                                      "Set the brightness.", url: "https://example.invalid/d.dmg", minOS: "13.0")])
        let data = try FeedCatalog.build(feed, base: base, now: Date(timeIntervalSince1970: 0))
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        let apps = object["apps"] as? [[String: Any]] ?? []
        let first = apps.first ?? [:]
        expect(object["schema"] as? Int == 1, "FC1 catalog carries schema 1")
        expect(apps.count == 1, "FC1 one installable row becomes one app")
        expect(first["id"] as? String == "displays-studio", "FC1 id is the feed's app id")
        expect(first["category"] as? String == "utility", "FC1 category is the feed row's type")
        expect(first["blurb"] as? String == "Set the brightness.", "FC1 blurb is the feed row's tagline")
        expect(first["min_macos"] as? String == "13.0", "FC1 min_macos is the feed row's own, never guessed")
        expect((first["bytes"] as? NSNumber)?.intValue == 42, "FC1 bytes is a number, not a string")
    } catch { expect(false, "FC1 fixture: \(error)") }

    // FC2. A row without min_macos refuses the whole catalog, naming the app and the field.
    do {
        let feed = Feed(published_at: "2026-11-30T00:00:00Z",
                        apps: ["hub": row("Hub Studio KH", "com.t.hub", "system", "One hub.",
                                          url: "https://example.invalid/h.dmg", minOS: nil)])
        do {
            _ = try FeedCatalog.build(feed, base: base)
            expect(false, "FC2 a missing min_macos must refuse, not blank the field")
        } catch {
            let said = "\(error)"
            expect(said.contains("hub") && said.contains("min_macos"),
                   "FC2 the refusal names the app and the missing field")
        }
    }

    // FC3. The helper is a feed row but not a catalog app: it is not installed from this page.
    do {
        let feed = Feed(published_at: "2026-11-30T00:00:00Z",
                        apps: ["updater": row("Studio Launcher KH Agent", "com.khupdater.agent", "helper", "",
                                              url: "https://example.invalid/khu", minOS: nil, kind: "updater")])
        let data = try FeedCatalog.build(feed, base: base)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        expect((object["apps"] as? [[String: Any]])?.isEmpty == true, "FC3 the helper never appears as an installable app")
    } catch { expect(false, "FC3 fixture: \(error)") }

    // FC4. A version bump clears carried-over min_macos so attachIcons re-reads the new DMG's floor.
    do {
        let sha = String(repeating: "b", count: 64)
        let repo = "o/displays-kh"
        let encodedMeta = (try! JSONSerialization.data(withJSONObject: [
            "name": "Displays Studio KH", "bundle_id": "app.displaysstudiokh.desktop",
            "bundle_name": "Displays Studio KH.app", "type": "utility",
            "tagline": "Set the brightness.", "description": "Set external display brightness."
        ])).base64EncodedString()
        let releaseData = try! JSONSerialization.data(withJSONObject: [
            "tag_name": "0.2.0", "draft": false, "prerelease": false, "published_at": "2026-12-04T00:00:00Z",
            "assets": [["name": "Displays.dmg", "size": 100, "digest": "sha256:\(sha)",
                        "browser_download_url": "https://github.com/\(repo)/releases/download/0.2.0/Displays.dmg"]]
        ])
        let metaData = try! JSONSerialization.data(withJSONObject: [
            "name": "app-meta.json", "path": "app-meta.json", "size": encodedMeta.utf8.count,
            "encoding": "base64", "content": encodedMeta
        ])
        struct MockGH: GitHubReader {
            let paths: [String: Data]
            func json(_ path: String) throws -> Data {
                guard let d = paths[path] else { throw khuFail("404 \(path)") }
                return d
            }
        }
        let gh = MockGH(paths: [
            "repos/\(repo)/releases/latest": releaseData,
            "repos/\(repo)/contents/app-meta.json?ref=0.2.0": metaData,
        ])
        var oldRow = row("Displays Studio KH", "app.displaysstudiokh.desktop", "utility",
                         "Set the brightness.", url: "https://example.invalid/old.dmg", minOS: "13.0")
        oldRow.version = "0.1.19"
        let previous = Feed(published_at: "2026-12-01T00:00:00Z", apps: ["displays-studio": oldRow])
        let generated = try FeedGenerator.generate(apps: ["displays-studio": repo], previous: previous,
                                                   gh: gh, verifier: UnverifiedAsset())
        expect(generated.feed.apps["displays-studio"]?.extras["min_macos"] == nil,
               "FC4 version bump drops stale min_macos before attachIcons")
        let store = IconStore(directory: nil, fromBundle: { _ in
            BundleFacts(icon: Data("new-icon".utf8), minimumSystem: "14.0")
        })
        let attached = FeedGenerator.attachIcons(generated.feed, store: store).feed
        let refreshed: String? = attached.apps["displays-studio"]?.extras["min_macos"].flatMap {
            if case .string(let s) = $0 { return s } else { return nil }
        }
        expect(refreshed == "14.0", "FC4 attachIcons captures updated min_macos on version bump (\(refreshed ?? "nil"))")
    } catch { expect(false, "FC4 fixture: \(error)") }
}
