import Foundation
import CryptoKit
#if canImport(Darwin)
import Darwin
#endif

/// Starts this same binary again, with the same arguments, in the same process: same pid, same
/// launchd job, no supervision gap, and a fresh heap, port set and HTTP stack. Called only between
/// runs, so no download, install or update hold is ever in flight when it happens.
private func recycleInPlace() -> Never {
    let argv0 = CommandLine.arguments.first ?? ""
    // launchd and the stub both use an absolute path; a person running it from a shell does not.
    var path = argv0
    if !argv0.hasPrefix("/"), let resolved = realpath(argv0, nil) {
        path = String(cString: resolved)
        free(resolved)
    }
    guard path.hasPrefix("/") else {
        FileHandle.standardError.write(Data("cannot restart in place at \(argv0)\n".utf8))
        exit(70)
    }
    execv(path, CommandLine.unsafeArgv)
    FileHandle.standardError.write(Data("could not restart in place at \(path): \(String(cString: strerror(errno)))\n".utf8))
    exit(70)
}

/// The launchd job's own log path; another plist or an isolated test home simply has no file here.
private func rotateAgentLog() {
    LogFile.rotateIfNeeded(FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/khupdater-agent.log"))
}

/// The shim's own state: 0 idle, 1 updating, 2 relaunching (vendor/khsparkle/khsparkle.h). Kept in
/// this process so the agent loop never installs the Launcher while Sparkle is replacing it.
private final class SparkleProgress: @unchecked Sendable {
    static let shared = SparkleProgress()
    private let lock = NSLock()
    private let resumed = NSCondition()
    private var state: Int32 = 0
    private var log: (@Sendable (String) -> Void)?
    func observe(_ log: @escaping @Sendable (String) -> Void) {
        lock.lock(); self.log = log; lock.unlock()
    }
    var busy: Bool { lock.lock(); defer { lock.unlock() }; return state != 0 }
    func changed(_ state: Int32) {
        lock.lock(); self.state = state; let log = self.log; lock.unlock()
        resumed.broadcast()
        log?(state == 1 ? "sparkle: updating" : state == 2 ? "sparkle: relaunching" : "sparkle: resumed")
    }
    func waitForIdle(limit: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(max(0, limit))
        resumed.lock(); defer { resumed.unlock() }
        while true {
            let held = state != 0
            if !held || Date() >= deadline { return held }
            resumed.wait(until: deadline)
        }
    }
}

private func sparkleStateChanged(_ state: Int32) { SparkleProgress.shared.changed(state) }

@main
struct KHUMain {
    static func main() {
        // launchd writes our stdout into a file, which Swift then block-buffers: a run's lines sat
        // invisible in a 4 KB buffer until the process restarted, and the log looked dead while
        // installs were happening. Line-buffered stdout makes every "agent run:" land at once.
        setvbuf(stdout, nil, _IOLBF, 0)
        // The release's own screenshots, rendered offscreen from this build with demo state; a normal
        // run never sets KHU_SNAPSHOT_DIR, so this returns at once (RELEASE-POLICY §5d).
        if let snapshotExit = Snapshot.runIfAsked() { exit(snapshotExit) }
        rotateAgentLog()
        // An app launched by LaunchServices inherits 256 descriptors, and an install that runs
        // ditto, codesign and launchctl then dies with -24 "Too many open files". Raise our own
        // limit at start instead of relying on the launchd job's plist, which only covers the job.
        var limit = rlimit(rlim_cur: 0, rlim_max: 0)
        if getrlimit(RLIMIT_NOFILE, &limit) == 0, limit.rlim_cur < 4096 {
            limit.rlim_cur = min(4096, limit.rlim_max)
            _ = setrlimit(RLIMIT_NOFILE, &limit)
        }
        // Test seam: one exchange and exit, so a test can kill a child exactly inside the swap
        // window. Nothing in the app sets this variable.
        if let spec = ProcessInfo.processInfo.environment["KHU_EXCHANGE_FIXTURE"] {
            let parts = spec.split(separator: "|", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { exit(64) }
            exit(Recipe.exchange(parts[0], parts[1]) ? 0 : 3)
        }
        let args = Array(CommandLine.arguments.dropFirst())
        func usage() -> Never {
            FileHandle.standardError.write(Data("""
            khu <subcommand> ...
              keygen <dir>
              page --out <file> [--state <demo-state.json>]   (this build's Launcher page, with a state applied)
              publish --feed <dir> --key <keyfile> --app <id> --version <v> --artifact <path> --changelog <repo or CHANGELOG.md> [--note "<one extra line>"] [--kind <k>] [--type business|entertainment|extension|media|plugin|system|utility] [--name <shown name>] [--tagline <t>] [--description <d>] [--feature "Title|text"]... [--accent #hex] [--main-mac-only] [--allow-same] [--meta-only] [--keep <versions kept, 2 or more>] [--hold-url <loopback hold endpoint>] [--hold-since <first version serving it>] [--security] [--new-app]
              feed --repos <apps.txt> [--registry <words.json>] --key <keyfile> (--out <release.json> | --publish --repo <owner/name>) [--refresh-notes <app>...] [--freeze <app>...] [--pin <app>=<version>:<reason>...]   (one row per app repo's latest published release, app=owner/repo per line; words from the tag's app-meta.json, else the registry; a row's asset comes from its registry entry, so one repo can publish two rows; --refresh-notes re-reads the release body of the named apps only, and only for a row whose notes are exactly the tool's placeholder; --freeze holds that app's row at the values the feed already serves, this run only; --pin builds that app's row from that exact published release, this run only, and states why; `khu feed --help` lists them all)
              retire --feed <dir> --key <keyfile> --app <id>   (removes the entry; its artifacts stay)
              network --feed <dir> --key <keyfile> --config <network.json>   (publish signed host/fallback settings)
              mirror --feed <dir> --key <keyfile> --out <file> --base <releases-url> --names <tsv> --apps <ids> [--current-only]   (a signed feed naming a release page's own assets; --current-only omits every previous entry)
              enrol --state <dir> --machine <id>
              enrol-window --state <dir> --minutes <n>   (0 closes; 1...240 opens)
              remove --state <dir> --machine <id>
              serve --feed <dir> --state <dir> [--key <keyfile>] --bind <ip> --port <p> [--feed-only]
              agent --config <file> [--once] [--install <app-id>]   (local install request runs once)
              sparkle-check [--timeout <seconds>]   (headless Sparkle 2 self-update check inside Studio Launcher KH.app)
              rename-machine --state <dir> --from <device-id> --to <label>
              ssd-update --volume <path>   (update or repair installed apps from an SSD)
              ssd-index --volume <path> [--feed <dir>] [--changelog <id>=<repo or CHANGELOG.md>]...   (writes <path>/apps.json)
              connect --kit <dir> --machine <id> --code <pairing code>
              helper-bundle --out <app> --name <shown> --id <bundle id> --exec <binary> --executable <name> --version <v> [--icon <icns>] [--dock]
            """.utf8))
            exit(64)
        }
        /// The value of the flag at `index`, or `usage()`. A flag with nothing after it is a usage
        /// error: reading past the end of the line is a crash, not a diagnosis.
        func value(_ flag: String, _ index: inout Int) -> String {
            index += 1
            guard index < args.count else {
                FileHandle.standardError.write(Data("error: \(flag) needs a value\n".utf8))
                usage()
            }
            return args[index]
        }
        func fail(_ message: String) -> Never {
            FileHandle.standardError.write(Data("error: \(message)\n".utf8))
            exit(1)
        }
        // `khu feed --help` answers the question without the whole tool's list, and exits 0: a help
        // request is not an error.
        func feedUsage() -> Never {
            print("""
            khu feed --repos <apps.txt> [--registry <words.json>] --key <keyfile> (--out <release.json> | --publish --repo <owner/name>)
                     [--refresh-notes <app>...] [--freeze <app>...] [--pin <app>=<version>:<reason>...]

              --repos <file>       app=owner/repo per line; `#` starts a comment
              --registry <file>    words for an app whose tag carries no app-meta.json
              --key <file>         signing key; the envelope is verified before it is written
              --out <file>         write the signed feed here
              --publish --repo <owner/name>
                                   read the public feed, check the difference, then publish
              --icons-only         with --publish: publish the icons the rows name and give a row with
                                   none one from its bundle, without reading a repo or moving a version
              --previous <file>    compare against this envelope instead of the public feed
              --refresh-notes <app>...
                                   re-read the release body for that app only, and only when its
                                   notes are exactly the tool's placeholder
              --freeze <app>...    hold that app's row at the values the feed already serves, this run
              --pin <app>=<version>:<reason>
                                   build that app's row from that exact published release, this run;
                                   the reason is required and is printed, so a held row is explained
            """)
            exit(0)
        }
        // Opened as Studio Launcher KH.app: show the helper's window, or set the helper up first.
        // LaunchServices may pass a `-psn_...` argument on relaunch; treat it as an ordinary open.
        if (args.isEmpty || (args.count == 1 && args[0].hasPrefix("-psn_"))), Bundle.main.bundlePath.hasSuffix(".app") { FrontDoor.run() }
        if args.first == "notify", args.count == 3, Bundle.main.bundlePath.hasSuffix(".app") { Notifier.post(title: args[1], body: args[2]) }
        if args.isEmpty { usage() }
        switch args[0] {
        case "sparkle-check":
            SparkleCheck.run(args: args)
        case "ssd-update":
            guard [3, 5].contains(args.count), args[1] == "--volume", args[2].hasPrefix("/") else { usage() }
            if args.count == 5, args[3] != "--index-sha256" { usage() }
            SSDCommand.run(volume: URL(fileURLWithPath: args[2]), indexSHA256: args.count == 5 ? args[4] : nil)
        case "keygen":
            guard args.count >= 2 else { usage() }
            let dir = URL(fileURLWithPath: args[1])
            let keyFile = dir.appendingPathComponent("private.key")
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                // The file is created exclusively (`O_CREAT|O_EXCL`, then published by `link`), and
                // the key is printed only when it was created: the public key on screen is always
                // the public half of the private key that is stored, even if two keygens run at once.
                let key = Signing.generateKeyPair()
                try Signing.savePrivateKey(key.privateKey, to: keyFile)
                print("public key: \(key.publicKeyBase64)")
                print("private key: \(keyFile.path)")
            } catch { fail("\(error)") }
        case "page":
            // The Launcher page exactly as this build carries it, with an optional demo state
            // applied, so the release's screenshots come from the served artifact's own HTML
            // (RELEASE-POLICY §5d) and no second copy of the page exists to drift.
            var out: String?, state: String?
            var i = 1
            while i < args.count {
                switch args[i] {
                case "--out": i += 1; if i < args.count { out = args[i] }
                case "--state":
                    i += 1
                    if i < args.count,
                       let text = try? String(contentsOfFile: args[i], encoding: .utf8) {
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty { state = trimmed }
                    }
                default: break
                }
                i += 1
            }
            guard let out, !out.isEmpty else { usage() }
            var html = LauncherPage.html
            if let state {
                html = html.replacingOccurrences(of: "</body>", with: "<script>render(\(state))</script></body>")
            }
            do { try html.write(toFile: out, atomically: true, encoding: .utf8); print(out) }
            catch { fail("the page could not be written: \(error)") }
        case "helper-bundle":
            var out: String?, shown: String?, bundleID: String?, source: String?
            var executableName: String?, bundleVersion: String?, icon: String?
            var dockIcon = false
            var i = 1
            while i < args.count {
                switch args[i] {
                case "--out": out = value("--out", &i)
                case "--name": shown = value("--name", &i)
                case "--id": bundleID = value("--id", &i)
                case "--exec": source = value("--exec", &i)
                case "--executable": executableName = value("--executable", &i)
                case "--version": bundleVersion = value("--version", &i)
                case "--icon": icon = value("--icon", &i)
                case "--dock": dockIcon = true
                default: usage()
                }
                i += 1
            }
            guard let out, let shown, let bundleID, let source, let executableName else { usage() }
            do {
                let executable = try HelperBundle.ensure(
                    .init(name: shown, bundleID: bundleID, executableName: executableName, version: bundleVersion,
                          icon: icon.map { URL(fileURLWithPath: $0) }, dockIcon: dockIcon),
                    source: URL(fileURLWithPath: source), out: URL(fileURLWithPath: out))
                print(executable.path)
            } catch { fail("\(error)") }
        case "publish":
            var feed: String?, key: String?, app: String?, version: String?, artifact: String?, kind: String?, type: String?, changelog: String?, extra: String?, shown: String?, hold: String?, holdSince: String?, allowSame = false, rowURL: String?
            var keep: Int?
            var words = AppWords(), wordsGiven = false, mainOnly: Bool? = nil, security = false
            var newApp = false, metaOnly = false, reposFile: String? = nil
            var i = 1
            while i < args.count {
                switch args[i] {
                case "--feed": feed = value("--feed", &i)
                case "--key": key = value("--key", &i)
                case "--app": app = value("--app", &i)
                case "--new-app": newApp = true
                case "--repos": reposFile = value("--repos", &i)
                case "--version": version = value("--version", &i)
                case "--artifact": artifact = value("--artifact", &i)
                case "--kind": kind = value("--kind", &i)
                case "--type": type = value("--type", &i)
                case "--changelog": changelog = value("--changelog", &i)
                case "--note": extra = value("--note", &i)
                case "--notes": fail("--notes is gone: the notes come from --changelog, plus one optional --note line")
                case "--allow-same": allowSame = true
                case "--url": rowURL = value("--url", &i)
                case "--meta-only": metaOnly = true
                case "--name": shown = value("--name", &i)
                case "--main-mac-only": mainOnly = true
                case "--hold-url": hold = value("--hold-url", &i)
                case "--hold-since": holdSince = value("--hold-since", &i)
                case "--keep":
                    let text = value("--keep", &i)
                    guard let number = Int(text), number >= FeedPublisher.KeepCount.defaultsTo else {
                        fail("--keep must be a whole number of versions, at least \(FeedPublisher.KeepCount.defaultsTo)")
                    }
                    keep = number
                case "--tagline": words.tagline = value("--tagline", &i); wordsGiven = true
                case "--description": words.description = value("--description", &i); wordsGiven = true
                case "--accent": words.accent = value("--accent", &i); wordsGiven = true
                case "--feature":
                    let parts = value("--feature", &i).split(separator: "|", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                    words.features = (words.features ?? []) + [AppFeature(title: parts[0], text: parts.count > 1 ? parts[1] : nil)]; wordsGiven = true
                default: usage()
                }
                i += 1
            }
            guard let f = feed, let k = key, let a = app else { usage() }
            // A metadata-only update fixes a row that is already published: its words or label,
            // never its version or bytes. It is refused if nothing is named, and it cannot carry
            // the artifact-side flags.
            if metaOnly {
                guard wordsGiven || type != nil else {
                    fail("--meta-only needs at least one of --tagline, --description, --feature, --accent or --type")
                }
                guard version == nil, artifact == nil, changelog == nil, kind == nil, hold == nil, holdSince == nil, shown == nil else {
                    fail("--meta-only changes only the row's words and type; drop --version/--artifact/--changelog/--kind/--hold-url/--hold-since/--name")
                }
                do {
                    let feedDir = URL(fileURLWithPath: f)
                    guard FeedPublisher.isKnownApp(a, in: feedDir, allowNew: false) else {
                        fail("\(a) is not an app this feed names")
                    }
                    try FeedPublisher.setMetadata(feedDir: feedDir, keyFile: URL(fileURLWithPath: k),
                                                  app: a, words: wordsGiven ? words : nil, type: type)
                    print("updated \(a) metadata")
                } catch { fail("\(error)") }
                return
            }
            guard let v = version, let art = artifact else { usage() }
            guard let changelog else { fail("publish needs --changelog <repo or CHANGELOG.md>: the notes come from its top entry") }
            if let type, !FeedPublisher.appTypes.contains(type) {
                fail("--type must be business, entertainment, extension, media, plugin, system or utility, not \(type)")
            }
            if let holdSince, !VersionCompare.isValid(holdSince) { fail("--hold-since must be a dotted numeric version, not \(holdSince)") }
            if let hold, UpdateHold.trusted(hold) == nil {
                fail("--hold-url must be this Mac's loopback hold endpoint (http://127.0.0.1:<port>/api/maintenance/hold or /drain), not \(hold)")
            }
            do {
                let notes = try ReleaseNotes.forRelease(changelog: URL(fileURLWithPath: changelog), version: v, extra: extra)
                let feedDir = URL(fileURLWithPath: f)
                // A mistyped id would become a second app beside the real one ("printer" beside
                // "printer-studio") and reach every Mac as an unknown app. The feed's own ids and
                // this fleet's ids are known; a genuinely new app says so with --new-app.
                guard FeedPublisher.isKnownApp(a, in: feedDir, allowNew: newApp) else {
                    fail("\(a) is not an app this fleet publishes (\(FeedPublisher.fleetApps.sorted().joined(separator: ", ")), or one the feed already names); if it is genuinely new, publish it once with --new-app")
                }
                // The keep count is a setting beside the feed: a --keep given now is saved for the
                // publishes that follow, exactly like a setting saved by hand.
                if let keep { try FeedPublisher.KeepCount.set(keep, in: feedDir) }
                // A published row must be one a client can back: the repo public, and a release with
                // a downloadable asset for this version. Measured 2026-11-23, a row with no address
                // reached the production host and its receipt still said "published".
                if let reposFile {
                    var map: [String: String] = [:]
                    for raw in try String(contentsOf: URL(fileURLWithPath: reposFile), encoding: .utf8).split(separator: "\n") {
                        let line = raw.prefix { $0 != "#" }.trimmingCharacters(in: .whitespaces)
                        let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                        if parts.count == 2, !parts[0].isEmpty { map[parts[0]] = parts[1] }
                    }
                    guard let repo = map[a] else {
                        fail("refused: \(a) has no repo in \(reposFile), so its row cannot be backed by a downloadable release; nothing was published")
                    }
                    try FeedPublisher.verifyBacked(repo: repo, app: a, version: v, gh: GhReader())
                }
                // `--url` names the row's address itself, which the production path never does: that
                // is a different entry point, so the difference is visible at the call, not inside an
                // optional argument. `khu feed` is the address's real producer.
                if let rowURL {
                    try FeedPublisher.publishAddressed(feedDir: feedDir, keyFile: URL(fileURLWithPath: k), app: a,
                                                       version: v, artifact: URL(fileURLWithPath: art),
                                                       kind: kind, allowSame: allowSame,
                                                       notes: notes, displayName: shown, words: wordsGiven ? words : nil, mainMacOnly: mainOnly,
                                                       holdURL: hold, holdSince: holdSince, security: security, type: type, keep: keep,
                                                       requireComplete: true, url: rowURL)
                } else {
                    try FeedPublisher.publish(feedDir: feedDir, keyFile: URL(fileURLWithPath: k), app: a,
                                              version: v, artifact: URL(fileURLWithPath: art), kind: kind, allowSame: allowSame,
                                              notes: notes, displayName: shown, words: wordsGiven ? words : nil, mainMacOnly: mainOnly,
                                              holdURL: hold, holdSince: holdSince, security: security, type: type, keep: keep,
                                              requireComplete: true)
                }
                print("published \(a) \(v)")
            } catch { fail("\(error)") }
        case "feed":
            // The feed is generated from the app repos on every publish — no stored feed, no
            // mirror, no compatibility row. `app=owner/repo` per line; `#` starts a comment. Words
            // come from the release tag's own app-meta.json, else the Launcher repo's registry.
            var reposFile: String?, registryFile: String?, keyArg: String?, out: String?, publishRepo: String?, previousFile: String?
            var publishFlag = false
            var iconsOnly = false
            var refreshNotes: Set<String> = []
            var frozen: Set<String> = []
            var pins: [FeedPin] = []
            var i = 1
            while i < args.count {
                switch args[i] {
                case "--repos": reposFile = value("--repos", &i)
                case "--registry": registryFile = value("--registry", &i)
                case "--previous": previousFile = value("--previous", &i)
                case "--key": keyArg = value("--key", &i)
                case "--out": out = value("--out", &i)
                case "--publish": publishFlag = true
                case "--icons-only": iconsOnly = true
                case "--repo": publishRepo = value("--repo", &i)
                case "--freeze": frozen.insert(value("--freeze", &i))
                case "--pin":
                    let raw = value("--pin", &i)
                    guard let pin = FeedPin.parse(raw) else {
                        fail("--pin is <app>=<version>:<reason>, not \(raw) — every part is required, and the reason is why the row is held")
                    }
                    pins.append(pin)
                case "--help", "-h": feedUsage()
                case "--refresh-notes":
                    var named: [String] = []
                    while i + 1 < args.count, !args[i + 1].hasPrefix("--") { named.append(args[i + 1]); i += 1 }
                    guard !named.isEmpty else { fail("--refresh-notes needs at least one app id") }
                    refreshNotes = Set(named)
                default: usage()
                }
                i += 1
            }
            guard let reposFile, let keyArg else { usage() }
            if publishFlag != (publishRepo != nil) { fail("--publish needs --repo <owner/name>; neither means --out") }
            if publishFlag == (out != nil) { fail("name exactly one of --out <file> and --publish --repo <owner/name>") }
            if iconsOnly && !publishFlag { fail("--icons-only publishes the bytes the feed names, so it needs --publish --repo <owner/name>") }
            var apps: [String: String] = [:]
            do {
                for raw in try String(contentsOf: URL(fileURLWithPath: reposFile), encoding: .utf8).split(separator: "\n") {
                    let line = raw.prefix { $0 != "#" }.trimmingCharacters(in: .whitespaces)
                    if line.isEmpty { continue }
                    let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                    guard parts.count == 2, !parts[0].isEmpty, parts[1].split(separator: "/").count == 2 else {
                        fail("\(reposFile): each line is app=owner/repo, not \(line)")
                    }
                    apps[parts[0]] = parts[1]
                }
            } catch { fail("cannot read \(reposFile): \(error)") }
            guard !apps.isEmpty else { fail("\(reposFile) names no app") }
            do {
                let runFeed: () throws -> Void = {
                    let registry = try registryFile.map { try FeedRegistry.load(from: URL(fileURLWithPath: $0)) }
                    // The feed the world reads now: a publish may change its own row, never lose a field,
                    // and the row of an unchanged version keeps what the publisher host added to it.
                    var previousPublic: Feed?
                    if let previousFile {
                        let data = try Data(contentsOf: URL(fileURLWithPath: previousFile))
                        let release = try JSON.decode(Release.self, from: data)
                        guard let feedData = release.feedData else { fail("\(previousFile) carries no feed bytes") }
                        previousPublic = try JSON.decode(Feed.self, from: feedData)
                    } else if let publishRepo {
                        let pages = URL(string: "https://\(publishRepo.split(separator: "/").first ?? "").github.io/\(publishRepo.split(separator: "/").last ?? "")/release.json")!
                        do {
                            let (data, code) = try URLSessionHTTPClient().get(pages, headers: [:])
                            guard code == 200 else { fail("refused: the public feed \(pages.absoluteString) answered \(code); nothing was published") }
                            let release = try JSON.decode(Release.self, from: data)
                            guard let feedData = release.feedData else { fail("refused: \(pages.absoluteString) carries no feed bytes; nothing was published") }
                            previousPublic = try JSON.decode(Feed.self, from: feedData)
                        } catch { fail("refused: cannot read the public feed to compare against (\(error)); nothing was published") }
                    }
                    // `--icons-only` is the narrow pass: publish the bytes the feed already names, and give
                    // each row that has none an icon from its bundle, without reading any repo or moving a
                    // version. Every other publish regenerates the rows from the repos first.
                    let made: FeedGeneration? = iconsOnly ? nil : try FeedGenerator.generate(
                        apps: apps, registry: registry, previous: previousPublic,
                        gh: GhReader(), refreshNotes: refreshNotes, frozen: frozen, pins: pins)
                    guard let baseFeed = made?.feed ?? previousPublic else {
                        fail("--icons-only needs the public feed to hold the rows; nothing was published")
                    }
                    let store = IconStore(directory: IconStore.launcherCache, fromBundle: FeedIconDerivation.bundleFacts)
                    let attached = publishFlag ? FeedGenerator.attachIcons(baseFeed, store: store)
                        : (feed: baseFeed, icons: [FeedIcon](), lines: [String]())
                    var feed = attached.feed
                    for line in attached.lines { print(line) }
                    if let made {
                    for line in made.pinned { print(line) }
                    for line in made.tags { print("tag: \(line)") }
                    for (app, row) in feed.apps.sorted(by: { $0.key < $1.key }) {
                        print("row: \(app) \(row.version) \(row.file); words \(made.sources[app] ?? "unknown")")
                    }
                    // Field by field, every run: a row whose words did not change prints nothing under
                    // `words:` below, so this is the only line that shows the tag → registry → served
                    // chain working — or silently falling back, which is how the cast bug survived.
                    for line in made.wordSources { print(line) }
                    // One line per frozen app, every run: a held row that says nothing is the same defect
                    // as a skipped app that says nothing.
                    for line in made.frozen { print(line) }
                    for note in made.stale { print("note: \(note)") }
                    for change in made.wordChanges { print("words: \(change)") }
                    for note in made.notes { print("note: \(note)") }
                    if !refreshNotes.isEmpty {
                        let done = made.notes.filter { $0.hasPrefix("notes refreshed:") }.count
                        print("notes: \(done) of \(refreshNotes.count) named row(s) refreshed")
                    }
                    if !made.unpublished.isEmpty {
                        print("no row (repo has no published release): \(made.unpublished.joined(separator: ", "))")
                    }
                    // One line per dropped row, naming the app and why. A single summary line hid the
                    // apps inside it, and a silent withdrawal is the defect this replaces.
                    for drop in made.unpublished { print("no row: \(drop)") }
                    }
                    // Stamp `published_at` here, at the moment the feed is committed, after every row's
                    // asset has been read: a pass that began before a release landed still stamps after
                    // that release's own `published_at` (issue 20261202-1). Not at pass start.
                    FeedGenerator.stampForCommit(&feed)
                    let envelope = try FeedGenerator.signed(feed, keyFile: URL(fileURLWithPath: keyArg))
                    if let out {
                        try AtomicFile.write(envelope, to: URL(fileURLWithPath: out))
                        print("feed: \(feed.apps.count) app(s) written to \(out)")
                    } else if let publishRepo {
                        // The guard that would have caught 2026-11-23: compare the feed about to be
                        // published with the one the world reads now, before a byte is written.
                        // Built from the home directory at run time: a literal owner path in the source
                        // lands in the shipped binary, and the pre-publish scan stops on it.
                        let checker = ProcessInfo.processInfo.environment["KH_PUBLISH_INTEGRITY_CHECK"]
                            ?? (NSHomeDirectory() + "/Developer/_orchestra/tools/publish-integrity-check.sh")
                        guard FileManager.default.isExecutableFile(atPath: checker) else {
                            fail("refused: the integrity check is missing at \(checker); nothing was published")
                        }
                        guard let previous = previousPublic else { fail("refused: there is no public feed to compare against; nothing was published") }
                        var published: [String] = []
                        for (app, row) in feed.apps.sorted(by: { $0.key < $1.key }) {
                            let before = (try? JSON.encode(previous.apps[app])) ?? Data()
                            if before != (try? JSON.encode(row)) { published.append(app) }
                        }
                        let removed = previous.apps.keys.filter { feed.apps[$0] == nil }.sorted()
                        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("khu-feed-check-\(UUID().uuidString)")
                        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                        defer { _ = try? FileManager.default.removeItem(at: dir) }
                        let beforeFile = dir.appendingPathComponent("before.json"), afterFile = dir.appendingPathComponent("after.json")
                        try AtomicFile.writeJSON(previous, to: beforeFile)
                        try AtomicFile.write(envelope, to: afterFile)
                        var checkArgs = [checker, beforeFile.path, afterFile.path]
                        // The generated feed carries no `previous` block; dropping the old one whole is a
                        // reshape the checker permits only when it is named. Every other difference
                        // still fails, so this is passed only when the block is really going.
                        if previous.previous != nil, feed.previous == nil { checkArgs.append("--allow-previous-dropped") }
                        for app in published { checkArgs += ["--published", app] }
                        for app in removed { checkArgs += ["--allow-removed", app] }
                        let run = Process()
                        run.executableURL = URL(fileURLWithPath: "/bin/bash")
                        run.arguments = checkArgs
                        let pipe = Pipe()
                        run.standardOutput = pipe; run.standardError = pipe
                        try run.run()
                        let said = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                        run.waitUntilExit()
                        guard run.terminationStatus == 0 else {
                            fail("refused: the feed changed something its own publish does not explain; nothing was published.\n\(said)")
                        }
                        print("integrity: \(published.count) row(s) changed, \(removed.count) removed by name; check passed")
                        try FeedPages.publish(envelope, icons: attached.icons, repo: publishRepo)
                        print("feed: \(feed.apps.count) app(s) published, published_at \(feed.published_at)")
                        // The catalog is the same run's projection of the same rows. It refuses rather
                        // than write a partial file; a refusal is named and leaves the served catalog
                        // untouched, so a row missing a value can never become a blank card.
                        do {
                            let catalog = try FeedCatalog.build(feed, base: FeedPages.iconBase(repo: publishRepo))
                            try FeedPages.publishCatalog(catalog, repo: publishRepo)
                        } catch { print("catalog: \(error); catalog.json left as it was") }
                    }
                }
                if publishRepo != nil {
                    // Two guards on the publish path, with distinguishable refusal sentences:
                    // 1) One publisher at a time (issue 20261125-5) — names the other pid and start time,
                    //    and wraps generation, the integrity check and the commit so a second pass refuses
                    //    before it reads a repo or hashes an asset.
                    // 2) Clean registry — names the uncommitted registry keys so a working-tree edit staged
                    //    for the next release cannot leak into this publish.
                    try FeedPublishLock.withLock {
                        if let registryFile {
                            try FeedRegistryGuard.requireCommitted(at: URL(fileURLWithPath: registryFile))
                        }
                        try runFeed()
                    }
                } else {
                    try runFeed()
                }
            } catch { fail("\(error)") }
        case "unpublish", "retire":
            // Retire is the same removal under the name its purpose has: the entry leaves the
            // signed feed, the published artifacts stay on disk, and a mis-keyed duplicate
            // ("printer" beside "printer-studio") is cleared here.
            var feed: String?, key: String?, app: String?
            var i = 1
            while i < args.count {
                switch args[i] {
                case "--feed": feed = value("--feed", &i)
                case "--key": key = value("--key", &i)
                case "--app": app = value("--app", &i)
                default: usage()
                }
                i += 1
            }
            guard let feed, let key, let app else { usage() }
            do {
                try FeedPublisher.unpublish(feedDir: URL(fileURLWithPath: feed), keyFile: URL(fileURLWithPath: key), app: app)
                print(args[0] == "retire"
                      ? "retired \(app): its entry is gone from the feed and its published artifacts stay on disk"
                      : "removed \(app) from the feed")
            } catch { fail("\(error)") }
        case "network":
            var feed: String?, key: String?, file: String?
            var i = 1
            while i < args.count {
                switch args[i] {
                case "--feed": feed = value("--feed", &i)
                case "--key": key = value("--key", &i)
                case "--config": file = value("--config", &i)
                default: usage()
                }
                i += 1
            }
            guard let feed, let key, let file else { usage() }
            do {
                let network = try JSON.decode(FeedNetwork.self, from: Data(contentsOf: URL(fileURLWithPath: file)))
                try FeedPublisher.configureNetwork(feedDir: URL(fileURLWithPath: feed), keyFile: URL(fileURLWithPath: key), network: network)
                print("signed feed host and download-address settings published")
            } catch { fail("\(error)") }
        case "mirror":
            var feed: String?, key: String?, out: String?, base: String?, names: String?, apps: String?
            var currentOnly = false
            var i = 1
            while i < args.count {
                switch args[i] {
                case "--current-only": currentOnly = true
                case "--feed": feed = value("--feed", &i)
                case "--key": key = value("--key", &i)
                case "--out": out = value("--out", &i)
                case "--base": base = value("--base", &i)
                case "--names": names = value("--names", &i)
                case "--apps": apps = value("--apps", &i)
                default: usage()
                }
                i += 1
            }
            guard let feed, let key, let out, let base, let names, let apps else { usage() }
            let ids = apps.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            do {
                var omitted: [String] = []
                var behind: [String] = []
                let written = try FeedMirror.export(feedDir: URL(fileURLWithPath: feed), keyFile: URL(fileURLWithPath: key),
                                                    out: URL(fileURLWithPath: out), base: base,
                                                    names: URL(fileURLWithPath: names), apps: ids,
                                                    currentOnly: currentOnly, previousOmitted: { omitted.append($0) },
                                                    behind: { behind.append($0) })
                for line in written { print("\(line.app) \(line.version): \(line.url) — \(line.bytes) bytes") }
                for app in behind.sorted() {
                    print("behind: \(app) — the page has no row for the feed's version, so its newest page row is mirrored.")
                }
                for app in omitted.sorted() {
                    print("previous omitted for \(app): the page does not carry that version's assets.")
                }
                print("signed mirror feed written to \(out) (\(written.count) installers)")
            } catch { fail("\(error)") }
        case "enrol":
            var state: String?, machine: String?
            var i = 1
            while i < args.count {
                switch args[i] {
                case "--state": state = value("--state", &i)
                case "--machine": machine = value("--machine", &i)
                default: usage()
                }
                i += 1
            }
            guard let s = state, let m = machine else { usage() }
            do { print(try Enrolment.enrol(stateDir: URL(fileURLWithPath: s), machine: m)) }
            catch { fail("\(error)") }
        case "enrol-window":
            var state: String?, minutes: String?
            var i = 1
            while i < args.count {
                switch args[i] {
                case "--state": state = value("--state", &i)
                case "--minutes": minutes = value("--minutes", &i)
                default: usage()
                }
                i += 1
            }
            guard let s = state, let m = minutes else { usage() }
            guard let n = Int(m), n == 0 || (1...EnrolPolicy.maxMinutes).contains(n) else {
                FileHandle.standardError.write(Data("error: --minutes must be 0 to close the enrolment window, or 1 to \(EnrolPolicy.maxMinutes) to open one, not \(m)\n".utf8))
                exit(2)
            }
            do {
                let dir = URL(fileURLWithPath: s)
                if n == 0 {
                    try EnrolmentWindow.close(stateDir: dir)
                    print("network enrolment is closed")
                } else {
                    let window = try EnrolmentWindow.open(stateDir: dir, minutes: n)
                    print("network enrolment is open for \(n) minutes, until \(window.until)")
                }
            } catch { fail("\(error)") }
        case "rename-machine":
            guard args.count == 7, args[1] == "--state", args[3] == "--from", args[5] == "--to" else { usage() }
            do {
                try Enrolment.rename(stateDir: URL(fileURLWithPath: args[2]), machine: args[4], to: args[6])
                print("renamed \(args[4]) to \(args[6]); its token is unchanged")
            } catch { fail("\(error)") }
        case "ssd-index":
            var volume: String?, feedDir: String?, changelogs: [String: URL] = [:]
            var i = 1
            while i < args.count {
                switch args[i] {
                case "--volume": volume = value("--volume", &i)
                case "--feed": feedDir = value("--feed", &i)
                case "--changelog":
                    let parts = value("--changelog", &i).split(separator: "=", maxSplits: 1).map(String.init)
                    guard parts.count == 2 else { usage() }
                    changelogs[parts[0]] = URL(fileURLWithPath: parts[1])
                default: usage()
                }
                i += 1
            }
            guard let volume else { usage() }
            do {
                let feed = feedDir.flatMap { FeedPublisher.loadFeed(from: URL(fileURLWithPath: $0)) }
                let index = try SSDIndexer.index(volume: URL(fileURLWithPath: volume), feed: feed, changelogs: changelogs)
                for app in index.apps {
                    let lines = app.notes?.split(separator: "\n").count ?? 0
                    print("\(app.id) \(app.version) \(app.updatesItself ? "updates itself" : (app.file ?? "-")) · \(lines == 0 ? "NO NOTES" : "\(lines) note lines")")
                }
            } catch { fail("\(error)") }
        case "launcher-bundle":
            // Packaging: Studio Launcher KH.app around this binary, with the setup kit inside.
            guard args.count == 7, args[1] == "--out", args[3] == "--version", args[5] == "--kit" else { usage() }
            do {
                let out = URL(fileURLWithPath: args[2])
                try LauncherBundle.write(bundle: out, executable: URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath(), version: args[4])
                try FileManager.default.copyItem(at: URL(fileURLWithPath: args[6]), to: out.appendingPathComponent("Contents/Resources/khu-agent"))
                print("wrote \(out.path)")
            } catch { fail("\(error)") }
        case "connect":
            var kit: String?, machine: String?, code: String?
            var i = 1
            while i < args.count {
                switch args[i] {
                case "--kit": kit = value("--kit", &i)
                case "--machine": machine = value("--machine", &i)
                case "--code": code = value("--code", &i)
                default: usage()
                }
                i += 1
            }
            guard let kit, let machine, let code else { usage() }
            do { print(try Connect.run(kit: URL(fileURLWithPath: kit), home: FileManager.default.homeDirectoryForCurrentUser, machine: machine, code: code)) }
            catch { fail("\(error)") }
        case "remove":
            var state: String?, machine: String?
            var i = 1
            while i < args.count {
                switch args[i] {
                case "--state": state = value("--state", &i)
                case "--machine": machine = value("--machine", &i)
                default: usage()
                }
                i += 1
            }
            guard let s = state, let m = machine else { usage() }
            do {
                let removal = try Enrolment.remove(stateDir: URL(fileURLWithPath: s), machine: m)
                print("removed \(removal.machine): its token and \(removal.droppedOrders.count) waiting order(s) are gone; it is kept in the removed list, and enrols again through an open window or `khu enrol`")
            } catch { fail("\(error)") }
        case "serve":
            var feed: String?, state: String?, key: String?, binds: [String] = [], port: Int = 8790, feedOnly = false
            var i = 1
            while i < args.count {
                switch args[i] {
                case "--feed": feed = value("--feed", &i)
                case "--state": state = value("--state", &i)
                case "--key": key = value("--key", &i)
                case "--feed-only": feedOnly = true
                case "--bind": binds.append(value("--bind", &i))  // repeatable: loopback for the owner, the Tailscale IP for the Macs
                case "--port":
                    let text = value("--port", &i)
                    guard let number = Int(text), (1...65535).contains(number) else {
                        FileHandle.standardError.write(Data("error: --port must be a number from 1 to 65535, not \(text)\n".utf8))
                        exit(2)
                    }
                    port = number
                default: usage()
                }
                i += 1
            }
            guard let f = feed, let s = state else { usage() }
            // A copy left behind by an install must not serve as if it were this Mac's version.
            if let stale = StaleServe.refusal(stateDir: URL(fileURLWithPath: s)) { fail(stale) }
            if feedOnly && key != nil { fail("a feed-only host never receives a signing key") }
            // Orders are signed with this key, and the Macs refuse an unsigned or unverifiable one,
            // so a publisher without it can publish but never command.
            let commandKey: Curve25519.Signing.PrivateKey?
            do { commandKey = try key.map { try Signing.loadPrivateKey(from: URL(fileURLWithPath: $0)) } }
            catch { fail("\(error)") }
            if commandKey == nil && !feedOnly {
                FileHandle.standardError.write(Data("warning: no --key given, so this publisher cannot sign orders and the Macs will refuse them\n".utf8))
            }
            if !feedOnly {
                do { try Enrolment.ensurePairingCode(stateDir: URL(fileURLWithPath: s)) }
                catch { FileHandle.standardError.write(Data("warning: no pairing code could be made, so new Macs cannot pair: \(error)\n".utf8)) }
            }
            // Every address is bound before any is served, so a bad --bind fails the start.
            // "auto" and names become this Mac's address now, not the one written in a plist months ago.
            let wanted = binds.isEmpty ? ["127.0.0.1"] : binds
            let addresses: [String]
            do { addresses = try wanted.map { try BindAddress.resolve($0) } } catch { fail("\(error)") }
            var servers: [(FeedServer, Int32)] = []
            for address in addresses {
                let srv = FeedServer(feedDir: URL(fileURLWithPath: f), stateDir: URL(fileURLWithPath: s),
                                     bind: address, port: port, commandKey: commandKey,
                                     publisherBind: addresses.first(where: { FeedServer.isTailnet($0) }), feedOnly: feedOnly)
                do { servers.append((srv, try srv.listen())) } catch { fail("\(error)") }
                print("serving on \(address):\(port)")
            }
            for (srv, fd) in servers {
                Thread { do { try srv.serve(on: fd) } catch { FileHandle.standardError.write(Data("error: \(error)\n".utf8)); exit(1) } }.start()
            }
            while true { Thread.sleep(forTimeInterval: 3600) }
        case "agent":
            var config: String?, once = false, installs: Set<String> = []
            var i = 1
            while i < args.count {
                switch args[i] {
                case "--config": config = value("--config", &i)
                case "--once": once = true
                case "--install": installs.insert(value("--install", &i))
                default: usage()
                }
                i += 1
            }
            guard let c = config else { usage() }
            let cfg: AgentConfig
            do {
                var loaded = try JSONDecoder().decode(AgentConfig.self, from: Data(contentsOf: URL(fileURLWithPath: c)))
                loaded.once = once || loaded.once || !installs.isEmpty
                cfg = loaded
            } catch { fail("cannot read the agent config \(c): \(error)") }
            // The stub rolls a fresh version back unless it hears from this very child within 2 minutes.
            // The beat runs on its own thread, so a long download or install never silences it.
            let mine = Agent.selfVersion(config: cfg)
            if let base = cfg.stubBase {
                let file = StubLayout(base: URL(fileURLWithPath: base)).heartbeatFile
                Thread {
                    while true {
                        do { try writeHeartbeat(to: file, at: Date(), version: mine, pid: getpid()) }
                        catch { FileHandle.standardError.write(Data("heartbeat not written: \(error)\n".utf8)) }
                        Thread.sleep(forTimeInterval: 30)
                    }
                }.start()
            }
            // A fresh hold credential on every agent start; apps read the 0600 file per request.
            _ = UpdateHold.rotateToken()
            // A version that has just settled means the tree can keep two: this one and the one it
            // replaced. Older ones move to the Desktop trash — never away, never while they run.
            if let base = cfg.stubBase {
                let pruned = try? StubLayout(base: URL(fileURLWithPath: base)).pruneVersions()
                if let pruned, !pruned.moved.isEmpty || !pruned.skipped.isEmpty || pruned.note != nil {
                    print("note: versions: \(pruned.summary)")
                }
            }
            // This run plus the previous two, in the app's own data folder (Launcher shows the path).
            let agentLog = AgentLog(name: "agent", in: URL(fileURLWithPath: cfg.stateDir))
            // Answers "did the transfer count reset across exec?" with a line rather than inference;
            // on 1301 each of 1,605 restarts logged the same count and nothing said why.
            agentLog.record("agent start: transfers=\(TransferMeter.completed) restarted-without-success=\(AgentRecycle.recycledSinceSuccess(stateDir: cfg.stateDir))")
            let menu = !cfg.once && HelperMenu.available ? HelperMenu(config: cfg, version: mine) : nil
            var sparkleScheduler: SparkleCheckScheduler? = nil
            // The Launcher's own update hold: fixed loopback port, its own 0600 token. A taken port
            // is said and never stops the app.
            if let menu {
                do {
                    let hold = LauncherHold(token: try LauncherHold.token(in: URL(fileURLWithPath: cfg.stateDir)),
                                            busy: { [weak menu] in
                                                guard let menu else { return [] }
                                                menu.lock.lock(); defer { menu.lock.unlock() }
                                                return (menu.installingApp.map { [$0] } ?? []) + menu.active.sorted()
                                            },
                                            log: { line in agentLog.record(line) })
                    try hold.start()
                    menu.holdServer = hold
                } catch {
                    FileHandle.standardError.write(Data("launcher hold: \(error)\n".utf8))
                }
                // Sparkle 2 self-update, started only now that the hold is listening: the shim posts
                // to it before any check. When the agent itself runs inside a Sparkle-carrying bundle,
                // keep the in-process SPUUpdater path; in production Helper.app (which intentionally
                // carries no Sparkle.framework so Sparkle targets Studio Launcher KH.app directly),
                // delegate headless `sparkle-check` runs to the verified packaged Studio Launcher KH.app
                // between Agent.runOnce runs on a bounded cadence.
                if NSClassFromString("SPUUpdater") != nil {
                    if let hold = menu.holdServer, hold.waitUntilBound() {
                        SparkleProgress.shared.observe { line in agentLog.record(line) }
                        kh_sparkle_set_state_callback(sparkleStateChanged)
                        let started = kh_sparkle_start()
                        if started != 0 {
                            hold.release()
                            let why = String(cString: kh_sparkle_last_error())
                            FileHandle.standardError.write(Data("sparkle: self-update not started (\(why)); this app still updates through the feed\n".utf8))
                        }
                    } else {
                        FileHandle.standardError.write(Data("sparkle: the Launcher's update hold did not bind; no update check was started, this app still updates through the feed\n".utf8))
                    }
                } else if let hold = menu.holdServer, hold.waitUntilBound() {
                    sparkleScheduler = SparkleCheckScheduler(log: { line in agentLog.record(line) })
                    agentLog.record("sparkle: helper delegates self-update checks to packaged Studio Launcher KH.app")
                } else {
                    FileHandle.standardError.write(Data("sparkle: the Launcher's update hold did not bind; no update check was started, this app still updates through the feed\n".utf8))
                }
                // A launchd definition that is merely present is not proof: check the job itself and
                // put it back from the kit the app ships when it is gone (measured 2026-11-23).
                // One line when this process is asked to stop, beside the agent's start line: a Mac
                // that stops taking updates is then visible in its own record (20261123-60).
                signal(SIGTERM, SIG_IGN)
                let stop = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
                stop.setEventHandler {
                    SparkleInstallMarker.set(nil)
                    agentLog.record("agent stop: asked to stop")
                    exit(0)
                }
                stop.resume()
                menu.stopSource = stop
                if let kit = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/khu-agent") as URL?,
                   FileManager.default.fileExists(atPath: kit.path),
                   let line = AgentJob.ensure(kit: kit, shell: SystemShell()) {
                    FileHandle.standardError.write(Data("\(line)\n".utf8))
                }
            }
            let initialRequests = installs
            let startedAt = Date()
            func loop() {
                var requested = initialRequests
                var refusedAgain = false
                repeat {
                    // Sparkle and the feed are both installers of this same app. The shim takes the
                    // hold before its first action; no agent work starts until it resumes, so queued
                    // work waits rather than being quit or cancelled.
                    if SparkleProgress.shared.busy || (sparkleScheduler?.running ?? false) || (menu?.holdServer?.paused() ?? false) {
                        if let hold = menu?.holdServer { _ = hold.waitForResume(limit: 30) }
                        if SparkleProgress.shared.busy { _ = SparkleProgress.shared.waitForIdle(limit: 30) }
                        if let sparkleScheduler, sparkleScheduler.running { _ = sparkleScheduler.waitUntilIdle(limit: 30) }
                        continue
                    }
                    var ranOK = false
                    do {
                        let current = try cfg.reloadingConnection(from: URL(fileURLWithPath: c))
                        let r = try Agent.runOnce(config: current, requested: requested,
                                                  installing: { app in SparkleInstallMarker.set(app); menu?.installing(app) },
                                                  ssd: menu?.ssdSources ?? [], connectionFile: URL(fileURLWithPath: c), configFile: URL(fileURLWithPath: c))
                        ranOK = AgentRecycle.successfulRun(statusPosted: r.statusPosted, publicFeed: r.publicFeed, feedError: r.feedError)
                        // A run that could not report says why on its own line: `updates=0` alone is
                        // what made a fifteen-runs-a-minute loop invisible until the process count
                        // showed it (measured 2026-11-23).
                        let whyNotPosted = r.statusPosted ? ""
                            : " — not reported: \(r.publicFeed ? "a public feed is never reported to, by design" : (r.feedError ?? "no report reached the publisher"))"
                        agentLog.record("agent run: posted=\(r.statusPosted) commands=\(r.commandsRun) updates=\(r.updates)\(whyNotPosted)", at: .quiet)
                        for note in r.notes { agentLog.record("note: \(note)") }
                        if agentLog.verbosity == .verbose {
                            for app in r.apps { agentLog.record("app \(app.app): \(app.installed ?? "not installed") → \(app.available ?? "—") \(app.status)", at: .verbose) }
                        }
                        menu?.finished(r, error: nil)
                        // What this check actually did, beside the memory: "running" and "reaching
                        // the publisher" are different facts, and only the second one counts.
                        AgentReport.record(kind: r.publicFeed ? "public-feed" : (r.statusPosted ? "ok" : "unreachable"),
                                           reason: r.publicFeed ? nil : (r.statusPosted ? nil : (r.feedError ?? "no report reached the publisher")),
                                           stateDir: URL(fileURLWithPath: cfg.stateDir), now: Date())
                        if r.restartRequested { print("updater switched to a new version; exiting so the stub starts it"); exit(0) }
                    } catch {
                        FileHandle.standardError.write(Data("agent error: \(error)\n".utf8))
                        menu?.finished(nil, error: "\(error)")
                        // A failed check is recorded, never silence: the row and the fleet can say
                        // when this Mac last reached the publisher and why it has not since.
                        AgentReport.record(kind: Agent.blockedByTransportSecurity(error) ? "refused" : "error",
                                           reason: "\(error)", stateDir: URL(fileURLWithPath: cfg.stateDir), now: Date())
                    }
                    // A run that reached the publisher is what makes the restart worth its cost, and
                    // it is also what lifts the ban on a second restart (AgentRecycle.due).
                    if ranOK { AgentRecycle.recordSuccess(stateDir: cfg.stateDir) }
                    if cfg.once { break }
                    AgentRecycle.recordRun(stateDir: cfg.stateDir)
                    // Between runs, never inside one: nothing is downloading, installing or holding.
                    // A requested install is one-shot setup, so those runs never recycle.
                    let cap = ProcessInfo.processInfo.environment["KHU_RECYCLE_TRANSFERS"].flatMap(Int.init)
                        ?? AgentRecycle.afterTransfers
                    let runCap = ProcessInfo.processInfo.environment["KHU_RECYCLE_RUNS"].flatMap(Int.init)
                        ?? AgentRecycle.afterRuns
                    if initialRequests.isEmpty
                        && !SparkleProgress.shared.busy
                        && !(sparkleScheduler?.running ?? false)
                        && !(menu?.holdServer?.paused() ?? false) {
                        let restartPending = AgentRecycle.recycledSinceSuccess(stateDir: cfg.stateDir)
                        if let why = AgentRecycle.due(transfers: TransferMeter.completed,
                                                      age: Date().timeIntervalSince(startedAt),
                                                      successfulRun: ranOK,
                                                      recycledSinceSuccess: restartPending,
                                                      runs: AgentRecycle.runs(stateDir: cfg.stateDir),
                                                      afterTransfers: cap,
                                                      afterRuns: runCap) {
                            // Written straight to the pipe: a buffered `print` would be lost by the exec.
                            FileHandle.standardError.write(
                                Data("note: starting this helper again in place because \(why). Same process and job; no work was interrupted.\n".utf8))
                            AgentRecycle.recordRecycle(stateDir: cfg.stateDir, transfers: TransferMeter.completed)
                            recycleInPlace()
                        } else if !ranOK && restartPending && !refusedAgain {
                            // One line per incarnation: the alternative is a wall of them, which is
                            // what made 1,605 restarts look like progress.
                            refusedAgain = true
                            FileHandle.standardError.write(
                                Data("note: not restarting this helper again: the last restart had no successful run before it. It keeps running and retrying.\n".utf8))
                        }
                    }
                    rotateAgentLog()
                    // Between runs, never inside one: kick off at most one headless `sparkle-check`
                    // on the verified packaged Studio Launcher KH.app when idle, unheld, and due.
                    if let sparkleScheduler, requested.isEmpty {
                        _ = sparkleScheduler.triggerIfDue(
                            paused: menu?.holdServer?.paused() ?? false,
                            installInProgress: SparkleInstallMarker.isActive(),
                            hasPendingInstalls: menu?.hasPendingWork ?? false
                        )
                    }
                    let seconds = Double(max(1, cfg.intervalMinutes) * 60)
                    if let menu { requested = menu.waitForNextRun(seconds: seconds) } else { Thread.sleep(forTimeInterval: seconds) }
                } while true
            }
            // With a menu the main thread belongs to AppKit and the runs go on their own thread.
            if let menu { Thread { loop() }.start(); menu.start() } else { loop() }
        default:
            usage()
        }
    }
}
