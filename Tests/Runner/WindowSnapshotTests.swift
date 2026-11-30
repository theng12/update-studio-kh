import Foundation

/// A window opened before this process's first check draws this Mac's apps from disk, every row
/// marked not compared yet, and the check's rows replace them (owner, 2026-11-30).
func windowSnapshotTests() {
    let dir = tmpDir("window-snapshot")
    expect(WindowSnapshot.load(stateDir: dir).isEmpty, "WS1 with no snapshot the first paint has no rows")

    var app = HelperApp(app: "gateway", installed: "0.2.309", available: nil, statusOnly: false,
                        automatic: false, status: HelperApp.upToDate)
    app.name = "Gateway Studio KH"; app.bundlePath = "/Applications/Gateway Studio KH.app"
    let own = HelperApp(app: "updater", installed: "0.1.91", available: nil, statusOnly: false,
                        automatic: false, status: HelperApp.shipsWithLauncher)
    WindowSnapshot.save([app, own], stateDir: dir)

    let rows = WindowSnapshot.load(stateDir: dir)
    expect(rows.count == 1 && rows.first?.app == "gateway",
           "WS2 the snapshot keeps this Mac's apps and not the Launcher's own row")
    expect(rows.first?.status == WindowSnapshot.notCompared && rows.first?.available == nil,
           "WS3 every first-paint row says not compared yet and offers no update")
    expect(rows.first?.installed == "0.2.309" && rows.first?.name == "Gateway Studio KH"
           && rows.first?.bundlePath == "/Applications/Gateway Studio KH.app",
           "WS4 the row keeps what it can draw: version, name and bundle")
}
