import Foundation

/// PP1–PP3 (row 20261125-37). The post-publish probe checks one asset, and a single transient 5xx
/// used to fail a feed that had already been committed and read back from Pages — twice on
/// 2026-11-25. It now retries with bounded backoff and then reports what it could not check,
/// while a real byte mismatch is still named as a mismatch.
func feedProbeRetryTests() {
    final class ProbeHTTP: HTTPClient, @unchecked Sendable {
        let answers: [Int]
        let body: Data
        var asked = 0
        init(_ answers: [Int], body: Data) { self.answers = answers; self.body = body }
        func get(_ url: URL, headers: [String: String]) throws -> (Data, Int) {
            let code = answers[min(asked, answers.count - 1)]
            asked += 1
            return (code == 200 ? body : Data(), code)
        }
        func post(_ url: URL, headers: [String: String], body: Data) throws -> (Data, Int) { (Data(), 404) }
        func download(_ url: URL, headers: [String: String], to file: URL, limit: Int64) throws -> Int { 404 }
    }

    let bytes = Data("published-bytes".utf8)
    let sha = Signing.sha256Hex(bytes)
    var app = FeedApp(version: "0.1.84", file: "a.dmg", sha256: sha, bytes: Int64(bytes.count), kind: "app-dmg")
    app.url = "https://example.invalid/a.dmg"
    let feed = Feed(published_at: "2026-11-25T00:00:00Z", apps: ["displays-studio": app])
    let envelope = try! JSONSerialization.data(withJSONObject: ["feed": JSON.encode(feed).base64EncodedString()])

    // PP1. Two transient failures then the matching bytes: the probe verifies, it does not fail.
    var pauses: [TimeInterval] = []
    let flaky = ProbeHTTP([503, 500, 200], body: bytes)
    let verified = FeedPages.verifyOneAsset(envelope: envelope, http: flaky, attempts: 3) { pauses.append($0) }
    expect(verified == nil, "PP1 two transient failures then a match: the probe verifies without failing the publish")
    expect(flaky.asked == 3, "PP1 the probe asked three times, not once")
    expect(pauses == [2, 4], "PP1 the backoff is bounded and grows: 2 s then 4 s")

    // PP2. A persistent failure names the app and gives up after the declared attempts.
    let dead = ProbeHTTP([503], body: bytes)
    let reason = FeedPages.verifyOneAsset(envelope: envelope, http: dead, attempts: 3) { _ in }
    expect(reason == "displays-studio (did not answer)", "PP2 a persistent failure reports the app and the reason, never a pass")
    expect(dead.asked == 3, "PP2 it stops after the declared attempts")

    // PP4. A feed commit never carries a personal address by default, and an override still wins.
    expect(FeedPages.commitEmail([:]) == "kh-studio@invalid",
           "PP4 an unset variable gives the neutral feed address")
    expect(FeedPages.commitEmail(["KH_FEED_COMMIT_EMAIL": "   "]) == "kh-studio@invalid",
           "PP4 a blank variable gives the neutral feed address")
    expect(FeedPages.commitEmail(["KH_FEED_COMMIT_EMAIL": "someone@example.invalid"]) == "someone@example.invalid",
           "PP4 an explicit address is kept as the override")

    // PP3. Wrong bytes are a mismatch, not a silent pass.
    let wrong = ProbeHTTP([200], body: Data("something-else".utf8))
    let mismatch = FeedPages.verifyOneAsset(envelope: envelope, http: wrong, attempts: 2) { _ in }
    expect(mismatch?.hasPrefix("displays-studio (does not match") == true,
           "PP3 bytes that fail the row's sha256 are reported as a mismatch")

    // IC1–IC3. Icons: the producer keeps the bytes a row names, fills a row that has none from its
    // bundle, and never invents one — so a placeholder card is named, not silent.
    do {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("khu-icons-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let named = Data("icon-bytes-named".utf8)
        let namedSha = Signing.sha256Hex(named)
        try! named.write(to: dir.appendingPathComponent("\(namedSha.prefix(12))-icon.png"))
        let bundlePng = Data("icon-bytes-bundle".utf8)
        try! bundlePng.write(to: dir.appendingPathComponent("com.t.new.png"))

        var kept = FeedApp(version: "1.0", file: "a.dmg", sha256: namedSha, bytes: 1, kind: "app-dmg")
        kept.icon = "\(namedSha.prefix(12))-icon.png"; kept.iconSha256 = namedSha
        var fresh = FeedApp(version: "1.0", file: "b.dmg", sha256: String(repeating: "d", count: 64), bytes: 1, kind: "app-dmg")
        fresh.bundleID = "com.t.new"
        var bare = FeedApp(version: "1.0", file: "khu", sha256: String(repeating: "e", count: 64), bytes: 1, kind: "updater")
        let feed = Feed(published_at: "2026-11-30T00:00:00Z", apps: ["kept": kept, "fresh": fresh, "bare": bare])
        let (out, icons, lines) = FeedGenerator.attachIcons(feed, store: IconStore(directory: dir))

        expect(out.apps["kept"]?.icon == "\(namedSha.prefix(12))-icon.png",
               "IC1 a row naming an icon keeps its name when those bytes are held")
        let bundleSha = Signing.sha256Hex(bundlePng)
        expect(out.apps["fresh"]?.icon == "\(bundleSha.prefix(12))-icon.png" && out.apps["fresh"]?.iconSha256 == bundleSha,
               "IC2 a row with no icon gets one named by the sha of its bundle's PNG")
        expect(icons.count == 2 && icons.contains { $0.name == "\(bundleSha.prefix(12))-icon.png" && $0.app == "fresh" },
               "IC2 the bytes to publish are returned for the filled row")
        expect(out.apps["bare"]?.icon == nil && lines.contains { $0.hasPrefix("icon: bare has no icon") },
               "IC3 a row with no bundle and no held bytes keeps no icon and says so")
    }

    // IC5. The same bundle read that fills a missing icon also carries `min_macos` into the row's
    // extras, so the catalog projection can read it (a row with no floor is never catalogued blank).
    do {
        let iconBytes = Data("icon-from-bundle".utf8)
        let facts = BundleFacts(icon: iconBytes, minimumSystem: "13.0")
        let store = IconStore(directory: nil, fromBundle: { _ in facts })
        var row = FeedApp(version: "1.0", file: "a.dmg", sha256: String(repeating: "a", count: 64), bytes: 1, kind: "app-dmg")
        row.bundleID = "com.t.floor"
        row.url = "https://example.invalid/app.dmg"   // the bundle read is keyed on the release DMG
        let feed = Feed(published_at: "2026-12-02T00:00:00Z", apps: ["x": row])
        let out = FeedGenerator.attachIcons(feed, store: store).feed
        let floor: String? = out.apps["x"]?.extras["min_macos"].flatMap { if case .string(let s) = $0 { return s } else { return nil } }
        expect(floor == "13.0", "IC5 the bundle read sets the row's min_macos from LSMinimumSystemVersion")
        expect(out.apps["x"]?.icon == "\(Signing.sha256Hex(iconBytes).prefix(12))-icon.png",
               "IC5 the same read fills the missing icon")
    }

    // IC4. The readback audit speaks for every icon: one that answers, and the required placeholder line.
    do {
        var ok = FeedApp(version: "1.0", file: "a.dmg", sha256: String(repeating: "a", count: 64), bytes: 1, kind: "app-dmg")
        ok.icon = "aaaa-icon.png"
        let goodBytes = Data("good-icon".utf8)
        let icon = FeedIcon(app: "displays-studio", name: "aaaa-icon.png", data: goodBytes)
        let missing = FeedIcon(app: "hub", name: "bbbb-icon.png", data: Data("gone".utf8))
        let answered = ProbeHTTP([200], body: goodBytes)
        let gone = ProbeHTTP([404], body: Data())
        let yes = FeedPages.auditIcons([icon], base: URL(string: "https://example.invalid/feed/")!, http: answered, attempts: 1) { _ in }
        expect(yes == ["icon: displays-studio aaaa-icon.png answers anonymously"],
               "IC4 an icon that answers with matching bytes reads back as answered")
        let no = FeedPages.auditIcons([missing], base: URL(string: "https://example.invalid/feed/")!, http: gone, attempts: 1) { _ in }
        expect(no == ["icon: hub bbbb-icon.png does not answer (404); its card shows a placeholder"],
               "IC4 an icon that 404s prints the required placeholder line")
    }
}
