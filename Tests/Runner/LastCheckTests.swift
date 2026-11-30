import Foundation

/// The helper's own last report is what a window opened after a restart draws: a failed check says
/// why, and a check that read a feed counts as checked (owner, 2026-11-30).
func lastCheckTests() {
    let dir = tmpDir("last-check")

    AgentReport.record(kind: "unreachable", reason: "the saved feed returned 404", stateDir: dir, now: Date())
    let failed = AgentReport.read(stateDir: dir)
    expect(failed?.succeeded == false && failed?.failureText?.contains("404") == true,
           "JR1 a failed check keeps its reason for a window opened later")

    AgentReport.record(kind: "unreachable", reason: nil, stateDir: dir, now: Date())
    expect(AgentReport.read(stateDir: dir)?.failureText == "the saved feed could not be reached",
           "JR2 a failure with no reason still says what happened")

    AgentReport.record(kind: "public-feed", reason: nil, stateDir: dir, now: Date())
    expect(AgentReport.read(stateDir: dir)?.succeeded == true && AgentReport.read(stateDir: dir)?.failureText == nil,
           "JR3 reading a public feed counts as checked, not failed")

    AgentReport.record(kind: "ok", reason: nil, stateDir: dir, now: Date())
    expect(AgentReport.read(stateDir: dir)?.succeeded == true, "JR4 a report the publisher accepted counts as checked")
}