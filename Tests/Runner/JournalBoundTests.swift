import Foundation

/// A journal whose bundle is at neither the expected new nor the previous version cannot be made
/// healthy by retrying, so recovery counts its passes; the third retires the journal and refuses by
/// name instead of the next run repeating the same failure for ever.
func journalBoundTests() {
    let dir = tmpDir("journal-bound")
    let stateDir = dir.appendingPathComponent("state", isDirectory: true)
    try! fm.createDirectory(at: stateDir, withIntermediateDirectories: true)
    let app = makeApp(dir.appendingPathComponent("App.app"), version: "0.1.40", id: "com.khupdater.launcher")
    let ctl = LiveControl.launcher(app.path, shell: RecordingShell(mount: dir),
                                   agentsDirectory: dir.appendingPathComponent("agents"))
    var journal = InstallJournal(phase: "moving", installed: app.path,
                                 staged: dir.appendingPathComponent("staged.app").path,
                                 rollback: dir.appendingPathComponent("rollback.app").path,
                                 previousVersion: "0.1.39", wasRunning: false)
    journal.version = "0.1.41"
    let url = Recipe.journalURL(stateDir: stateDir.path, app: "launcher")
    try! AtomicFile.writeJSON(journal, to: url)

    func refusal() -> String {
        do {
            _ = try Recipe.recover(installedPath: app.path, stateDir: stateDir.path, app: "launcher", control: ctl)
            return "no error"
        } catch { return "\(error)" }
    }

    let first = refusal()
    expect(first.contains("attempt 1 of 3") && fm.fileExists(atPath: url.path),
           "JB1 the first pass keeps the journal and counts the attempt (\(first))")
    let second = refusal()
    expect(second.contains("attempt 2 of 3") && fm.fileExists(atPath: url.path),
           "JB2 the second pass counts again (\(second))")
    let third = refusal()
    expect(third.contains("recovery stopped after 3 attempts") && third.contains("0.1.40"),
           "JB3 the third pass refuses by name, saying what is installed (\(third))")
    expect(!fm.fileExists(atPath: url.path),
           "JB4 the journal is retired, so the next run does not repeat it")
    expect(!Recipe.isUnresolved(stateDir: stateDir.path, app: "launcher"),
           "JB5 the app is no longer reported unresolved")
}