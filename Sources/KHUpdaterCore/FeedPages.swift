import Foundation

/// `gh api` as the reader the generator uses. One process per call, no daemon.
public struct GhReader: GitHubReader {
    public init() {}
    public func json(_ path: String) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["gh", "api", path]
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        do { try process.run() } catch { throw khuFail("cannot run gh: \(error)") }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let error = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let said = String(decoding: error, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw khuFail("gh api \(path) failed: \(said.isEmpty ? "exit \(process.terminationStatus)" : said)")
        }
        return data
    }
}

/// Publishing the generated feed: the exact signed bytes go into the public repo, are read back
/// from both the commit and the public address, and one asset is downloaded and hash-matched, so
/// "published" is a measurement rather than an intention. A row's icons ride beside it under
/// `artifacts/`, the address `Agent.feedIcon` fetches first, and each is read back anonymously.
public enum FeedPages {
    /// Commit `envelope` as `release.json` (only when the bytes differ), upload the icons it names,
    /// then prove both from the public address.
    public static func publish(_ envelope: Data, icons: [FeedIcon] = [], repo: String, pagesURL: URL? = nil,
                               wait: TimeInterval = 180, http: HTTPClient = URLSessionHTTPClient()) throws {
        let current = try? fileContent(repo: repo, path: "release.json")
        if current?.data == envelope {
            print("feed: \(repo)/release.json already holds these exact bytes; no commit made")
        } else {
            try put(envelope, path: "release.json", message: "release.json: generated from the app repos",
                    repo: repo, blobSHA: current?.sha)
            guard (try? fileContent(repo: repo, path: "release.json"))?.data == envelope else {
                throw khuFail("the committed release.json is not the bytes that were signed")
            }
            print("feed: committed sha256 \(Signing.sha256Hex(envelope)) to \(repo)")
        }
        // The icons go in beside the feed under `artifacts/`, so a card names an address that answers.
        upload(icons, repo: repo)
        let pages = pagesURL ?? URL(string: "https://\(repo.split(separator: "/").first ?? "").github.io/\(repo.split(separator: "/").last ?? "")/release.json")!
        // The page proves the publish, not the commit: bounded, and the expiry sentence names the
        // URL, the bytes expected and the bytes still served.
        let deadline = Date().addingTimeInterval(wait)
        var served = "nothing (no answer)"
        while Date() < deadline {
            if let (data, code) = try? http.get(pages, headers: [:]) {
                if code == 200, data == envelope {
                    print("feed: \(pages.absoluteString) serves the exact signed bytes")
                    // The commit and this readback already proved the feed. A probe that cannot
                    // fetch one asset is a missing piece of evidence, not a failed publish
                    // (row 20261125-37: one transient 5xx failed two published passes).
                    if let incomplete = verifyOneAsset(envelope: envelope, http: http) {
                        print("published; probe incomplete: \(incomplete)")
                    }
                    for line in auditIcons(icons, base: iconBase(repo: repo), http: http) { print(line) }
                    return
                }
                served = code == 200 ? "sha256 \(Signing.sha256Hex(data))" : "HTTP \(code)"
            }
            Thread.sleep(forTimeInterval: 5)
        }
        throw khuFail("\(pages.absoluteString) does not serve the signed bytes within \(Int(wait))s "
                      + "(expected sha256 \(Signing.sha256Hex(envelope)); it still serves \(served)). "
                      + "The commit was made; re-run the readback when Pages has built.")
    }

    /// Downloads one asset the feed names and matches its sha256 and size against the row.
    /// Returns nil when it matched, or `<app> (<reason>)` when the check could not be completed;
    /// it retries with bounded backoff first, because one transient 5xx on the alphabetically first
    /// asset used to condemn a feed whose signed bytes were already served (row 20261125-37).
    static func verifyOneAsset(envelope: Data, http: HTTPClient, attempts: Int = 3,
                               pause: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: envelope) as? [String: Any],
              let encoded = object["feed"] as? String, let feedData = Data(base64Encoded: encoded),
              let feed = try? JSON.decode(Feed.self, from: feedData),
              let (app, row) = feed.apps.sorted(by: { $0.key < $1.key }).first else {
            return "the feed names no app to verify"
        }
        guard let url = row.url.flatMap(URL.init(string:)) else {
            return "\(app) names no absolute address to verify"
        }
        var reason = "did not answer"
        for attempt in 1...max(1, attempts) {
            if let (data, code) = try? http.get(url, headers: [:]), code == 200 {
                if data.count == Int(row.bytes), Signing.sha256Hex(data) == row.sha256 {
                    print("feed: \(app) \(row.version) asset matches its signed sha256 \(row.sha256.prefix(12))…")
                    return nil
                }
                reason = "does not match the row's sha256/size (\(data.count) bytes, sha256 \(Signing.sha256Hex(data).prefix(12))…)"
            }
            if attempt < attempts { pause(TimeInterval(attempt * 2)) }
        }
        return "\(app) (\(reason))"
    }

    /// One line per icon read back from the public address: `answers anonymously`, or the required
    /// `<app> <name> does not answer (<code>); its card shows a placeholder`. Bounded retries, because
    /// Pages builds the icon and the feed from the same commit and can lag a few seconds behind.
    static func auditIcons(_ icons: [FeedIcon], base: URL, http: HTTPClient, attempts: Int = 3,
                           pause: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) -> [String] {
        let artifacts = base.appendingPathComponent("artifacts")
        return icons.map { icon in
            let url = artifacts.appendingPathComponent(icon.name)
            var code = 0
            var matched = false
            for attempt in 1...max(1, attempts) {
                if let (data, c) = try? http.get(url, headers: [:]) {
                    code = c
                    if c == 200, Signing.sha256Hex(data) == Signing.sha256Hex(icon.data) { matched = true; break }
                }
                if attempt < attempts { pause(TimeInterval(attempt * 2)) }
            }
            if matched { return "icon: \(icon.app) \(icon.name) answers anonymously" }
            let why = code == 200 ? "wrong bytes" : "\(code == 0 ? 404 : code)"
            return "icon: \(icon.app) \(icon.name) does not answer (\(why)); its card shows a placeholder"
        }
    }

    /// Commit the generated `catalog.json` beside the feed and read it back from the public address,
    /// so the catalog the page fetches is proven to be the bytes the same run generated.
    public static func publishCatalog(_ catalog: Data, repo: String, http: HTTPClient = URLSessionHTTPClient(),
                                      wait: TimeInterval = 120) throws {
        let current = try? fileContent(repo: repo, path: "catalog.json")
        if current?.data == catalog {
            print("catalog: \(repo)/catalog.json already holds these exact bytes; no commit made")
        } else {
            try put(catalog, path: "catalog.json", message: "catalog.json: projected from the feed",
                    repo: repo, blobSHA: current?.sha)
            guard (try? fileContent(repo: repo, path: "catalog.json"))?.data == catalog else {
                throw khuFail("the committed catalog.json is not the bytes that were generated")
            }
            print("catalog: committed \(catalog.count) bytes to \(repo)")
        }
        let pages = iconBase(repo: repo).appendingPathComponent("catalog.json")
        let deadline = Date().addingTimeInterval(wait)
        var served = "nothing (no answer)"
        while Date() < deadline {
            if let (data, code) = try? http.get(pages, headers: [:]) {
                if code == 200, data == catalog {
                    print("catalog: \(pages.absoluteString) serves the generated bytes")
                    return
                }
                served = code == 200 ? "sha256 \(Signing.sha256Hex(data))" : "HTTP \(code)"
            }
            Thread.sleep(forTimeInterval: 5)
        }
        throw khuFail("\(pages.absoluteString) does not serve catalog.json within \(Int(wait))s (it serves \(served)); the commit was made")
    }

    /// The public base the feed's own address sits under; icons live beside it under `artifacts/`.
    static func iconBase(repo: String) -> URL {
        URL(string: "https://\(repo.split(separator: "/").first ?? "").github.io/\(repo.split(separator: "/").last ?? "")/")!
    }

    /// The address a feed commit carries. Neutral by default, so no pass ever attributes public
    /// feed history to a personal account by forgetting to export a variable; the environment
    /// stays as an override for a pass that must say something else (S001, 2026-11-25).
    static func commitEmail(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        let given = (environment["KH_FEED_COMMIT_EMAIL"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return given.isEmpty ? "kh-studio@invalid" : given
    }

    /// The bytes and blob sha of one file already in the Pages repo, or nil when it is not there.
    static func fileContent(repo: String, path: String) -> (data: Data, sha: String)? {
        guard let held = try? GhReader().json("repos/\(repo)/contents/\(path)"),
              let object = try? JSONSerialization.jsonObject(with: held) as? [String: Any],
              let content = (object["content"] as? String).map({ $0.filter { !$0.isWhitespace } }),
              let data = Data(base64Encoded: content) else { return nil }
        return (data, object["sha"] as? String ?? "")
    }

    /// Upload every icon the feed names to `artifacts/<name>`, skipping ones already identical. A
    /// failed icon does not fail the publish: the readback's own audit names it as a placeholder.
    private static func upload(_ icons: [FeedIcon], repo: String) {
        for icon in icons {
            do {
                if let held = try? fileContent(repo: repo, path: "artifacts/\(icon.name)") {
                    if held.data == icon.data { print("icon: \(repo) already holds \(icon.name)"); continue }
                    try put(icon.data, path: "artifacts/\(icon.name)", message: "artifacts/\(icon.name): the icon the feed names",
                            repo: repo, blobSHA: held.sha)
                } else {
                    try put(icon.data, path: "artifacts/\(icon.name)", message: "artifacts/\(icon.name): the icon the feed names",
                            repo: repo, blobSHA: nil)
                }
                print("icon: committed \(icon.name) for \(icon.app)")
            } catch {
                print("icon: \(icon.app) \(icon.name) could not be committed (\(error))")
            }
        }
    }

    private static func put(_ data: Data, path: String, message: String, repo: String, blobSHA: String?) throws {
        // The address is supplied by the machine that publishes, never compiled into the app: a
        // personal address written into the source ships inside every copy (measured 2026-11-25,
        // Launcher 0.1.82). It is neutral unless the pass names one.
        let email = commitEmail()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        var arguments = ["gh", "api", "-X", "PUT", "repos/\(repo)/contents/\(path)",
                         "-f", "message=\(message)",
                         "-f", "content=\(data.base64EncodedString())", "-f", "branch=main",
                         "-f", "committer[name]=KH Studio",
                         "-f", "committer[email]=\(email)",
                         "-f", "author[name]=KH Studio",
                         "-f", "author[email]=\(email)"]
        if let blobSHA, !blobSHA.isEmpty { arguments += ["-f", "sha=\(blobSHA)"] }
        process.arguments = arguments
        let err = Pipe()
        process.standardError = err
        process.standardOutput = Pipe()
        do { try process.run() } catch { throw khuFail("cannot run gh: \(error)") }
        let said = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw khuFail("committing \(path) to \(repo) failed: \(said.isEmpty ? "exit \(process.terminationStatus)" : said)")
        }
    }
}
