import Foundation

/// The rows the window drew after this Mac's last check, kept on disk so a window opened before this
/// process's first check draws this Mac's apps at once instead of "Checking…". Every row is marked
/// not compared yet until the check's own rows replace them (owner, 2026-11-30).
public enum WindowSnapshot {
    public static let notCompared = "Not compared yet"

    struct Row: Codable, Equatable {
        var id: String
        var name: String
        var installed: String?
        var bundlePath: String?
        var automatic: Bool
        var statusOnly: Bool
    }

    public static func url(stateDir: URL) -> URL { stateDir.appendingPathComponent("window-rows.json") }

    /// Written after a finished check, from the rows that were really drawn. Never written for the
    /// Launcher's own row: it is the app the window belongs to.
    public static func save(_ apps: [HelperApp], stateDir: URL) {
        let rows = apps.filter { $0.app != "updater" }.map {
            Row(id: $0.app, name: $0.name, installed: $0.installed, bundlePath: $0.bundlePath,
                automatic: $0.automatic, statusOnly: $0.statusOnly)
        }
        try? AtomicFile.writeJSON(rows, to: url(stateDir: stateDir))
    }

    /// The first paint's rows: what this Mac had last time, and nothing the check has not confirmed.
    public static func load(stateDir: URL) -> [HelperApp] {
        guard let rows = try? AtomicFile.readJSON([Row].self, from: url(stateDir: stateDir)) else { return [] }
        return rows.map { row in
            var app = HelperApp(app: row.id, installed: row.installed, available: nil,
                                statusOnly: row.statusOnly, automatic: row.automatic, status: notCompared)
            app.name = row.name
            app.bundlePath = row.bundlePath
            return app
        }
    }
}