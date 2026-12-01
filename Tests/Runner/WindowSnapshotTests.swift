import Foundation

/// A window opened before this process's first check draws this Mac's apps from disk, every row
/// marked not compared yet, and the check's rows replace them (owner, 2026-11-30). The badge is the
/// disk, not the last run: an app removed since the snapshot was written is not installed now.
func windowSnapshotTests() {
    let dir = tmpDir("window-snapshot")
    expect(WindowSnapshot.load(stateDir: dir).isEmpty, "WS1 with no snapshot the first paint has no rows")

    // A bundle that really exists on disk, so the first paint keeps its installed badge.
    let present = tmpDir("window-snapshot-bundle").appendingPathComponent("Gateway Studio KH.app")
    try? FileManager.default.createDirectory(at: present, withIntermediateDirectories: true)
    var app = HelperApp(app: "gateway", installed: "0.2.309", available: nil, statusOnly: false,
                        automatic: false, status: HelperApp.upToDate)
    app.name = "Gateway Studio KH"; app.bundlePath = present.path
    // A row whose bundle was removed since the snapshot: the first paint must not show it installed.
    var removed = HelperApp(app: "file-studio", installed: "0.6.8", available: nil, statusOnly: false,
                            automatic: false, status: HelperApp.upToDate)
    removed.name = "File Studio KH"; removed.bundlePath = present.path + "-gone.app"
    let own = HelperApp(app: "updater", installed: "0.1.91", available: nil, statusOnly: false,
                        automatic: false, status: HelperApp.shipsWithLauncher)
    WindowSnapshot.save([app, removed, own], stateDir: dir)

    let rows = WindowSnapshot.load(stateDir: dir)
    expect(rows.count == 2 && rows.first?.app == "gateway" && rows.last?.app == "file-studio",
           "WS2 the snapshot keeps this Mac's apps and not the Launcher's own row")
    expect(rows.allSatisfy { $0.status == WindowSnapshot.notCompared && $0.available == nil },
           "WS3 every first-paint row says not compared yet and offers no update")
    expect(rows.first?.installed == "0.2.309" && rows.first?.name == "Gateway Studio KH"
           && rows.first?.bundlePath == present.path,
           "WS4 a row whose bundle is on disk keeps its version, name and bundle")
    expect(rows.last?.installed == nil && rows.last?.bundlePath == nil,
           "WS5 a row whose bundle was removed is not installed at the first paint")
}
