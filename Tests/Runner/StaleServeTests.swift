import Foundation

/// `serve` refuses to run a `bin/khu` that is a different build from the version `base/current`
/// names, and says both paths and both hashes (owner rule 2, 2026-11-22).
func staleServeTests() {
    func layout(_ name: String) -> (URL, URL, URL) {
        let root = tmpDir("stale-serve-\(name)")
        let state = root.appendingPathComponent("state", isDirectory: true)
        try! fm.createDirectory(at: state, withIntermediateDirectories: true)
        let bin = root.appendingPathComponent("bin/khu")
        try! fm.createDirectory(at: bin.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! "the served build\n".write(to: bin, atomically: true, encoding: .utf8)
        let version = root.appendingPathComponent("base/versions/0.1.91/khu")
        try! fm.createDirectory(at: version.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! "the current build\n".write(to: version, atomically: true, encoding: .utf8)
        try! fm.createDirectory(at: root.appendingPathComponent("base"), withIntermediateDirectories: true)
        return (root, state, version)
    }

    // SS1: same bytes, nothing to say.
    let (root1, state1, version1) = layout("same")
    try! FileManager.default.removeItem(at: root1.appendingPathComponent("bin/khu"))
    try! FileManager.default.copyItem(at: version1, to: root1.appendingPathComponent("bin/khu"))
    try! fm.createSymbolicLink(atPath: root1.appendingPathComponent("base/current").path,
                               withDestinationPath: version1.path)
    expect(StaleServe.refusal(stateDir: state1) == nil, "SS1 matching copies are not refused")

    // SS2: a stale copy is refused, naming both paths and both hashes.
    let (root2, state2, version2) = layout("stale")
    try! fm.createSymbolicLink(atPath: root2.appendingPathComponent("base/current").path,
                               withDestinationPath: version2.path)
    let refusal = StaleServe.refusal(stateDir: state2)
    let binSHA = try! Signing.sha256Hex(fileAt: root2.appendingPathComponent("bin/khu")).hex
    let currentSHA = try! Signing.sha256Hex(fileAt: version2).hex
    expect(refusal?.contains(root2.appendingPathComponent("bin/khu").path) == true
           && refusal?.contains(version2.path) == true,
           "SS2 the refusal names both paths")
    expect(refusal?.contains(binSHA) == true && refusal?.contains(currentSHA) == true,
           "SS2 the refusal names both hashes")

    // SS3: no copy beside the state, nothing compared — a test or a bare CLI run is not refused.
    let bare = tmpDir("stale-serve-bare")
    try! fm.createDirectory(at: bare.appendingPathComponent("state"), withIntermediateDirectories: true)
    expect(StaleServe.refusal(stateDir: bare.appendingPathComponent("state")) == nil,
           "SS3 no bin/khu beside the state is not refused")

    // SS4: a relative link target is resolved against the install root, not the process's folder.
    let (root4, state4, version4) = layout("relative")
    try! fm.createSymbolicLink(atPath: root4.appendingPathComponent("base/current").path,
                               withDestinationPath: "versions/0.1.91/khu")
    expect(StaleServe.refusal(stateDir: state4)?.contains(version4.path) == true,
           "SS4 a relative current link is resolved and compared")
}