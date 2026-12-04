import Foundation

/// The client engine was renamed in 0.1.36. An older version directory still holds the old-named
/// bundle; a rollback into it must run from its plain binary instead of a path that does not exist,
/// and an install/self-update of that version must create the renamed bundle around it.
func helperRenameTests() {
    let base = tmpDir("helper-rename")
    let layout = StubLayout(base: base)

    func makeVersion(_ version: String, oldBundle: Bool, newBundle: Bool) -> URL {
        let binary = try! layout.binary(for: version)
        try! fm.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! "#!/bin/sh\nexit 0\n".write(to: binary, atomically: true, encoding: .utf8)
        chmod(binary.path, 0o755)
        func bundle(_ name: String) {
            let exe = base.appendingPathComponent("versions/\(version)/\(name).app/Contents/MacOS/\(name)")
            try! fm.createDirectory(at: exe.deletingLastPathComponent(), withIntermediateDirectories: true)
            try! "#!/bin/sh\nexit 0\n".write(to: exe, atomically: true, encoding: .utf8)
            chmod(exe.path, 0o755)
        }
        if oldBundle { bundle("Update Studio KH Helper") }
        if newBundle { bundle("Studio Launcher KH Agent") }
        return binary
    }

    // HR1: a pre-rename version runs from the bundle it was installed with; a renamed one runs from the new one.
    let oldBinary = makeVersion("0.1.35", oldBundle: true, newBundle: false)
    let oldRun = layout.runnable(for: oldBinary).path
    expect(oldRun.hasSuffix("Update Studio KH Helper.app/Contents/MacOS/Update Studio KH Helper"),
           "HR1 a pre-rename version runs from the bundle it was installed with (\(oldRun))")
    let newBinary = makeVersion("0.1.36", oldBundle: false, newBundle: true)
    let newRun = layout.runnable(for: newBinary).path
    expect(newRun.hasSuffix("Studio Launcher KH Agent.app/Contents/MacOS/Studio Launcher KH Agent"),
           "HR1 a renamed version runs from Studio Launcher KH Agent.app")

    // HR2: rolling back into the pre-rename version still starts from a path that exists. The Mac
    // starts on 0.1.35 (as installed before the rename), then updates to 0.1.36 and rolls back.
    let switcher = StubSwitcher(layout: layout)
    // Absolute target, as StubSwitcher.point writes every link.
    try! fm.createSymbolicLink(atPath: layout.currentLink.path, withDestinationPath: oldBinary.path)
    _ = try? switcher.install(version: "0.1.36")
    let back = try? switcher.switchBack()
    let restored = layout.currentBinary().map { layout.runnable(for: $0).path }
    expect(back == "0.1.35" && restored == layout.runnable(for: oldBinary).path,
           "HR2 a rollback into a pre-rename version starts from that version's own bundle (\(back ?? "nil"), \(restored ?? "nil"))")

    // HR3: installing that version again creates the renamed bundle around it and runs from it.
    _ = try? switcher.install(version: "0.1.35")
    let renamed = try! layout.helperBundle(for: "0.1.35").appendingPathComponent("Contents/MacOS/Studio Launcher KH Agent")
    expect(fm.isExecutableFile(atPath: renamed.path) && layout.runnable(for: oldBinary).path == renamed.path,
           "HR3 a version installed after the rename gets the renamed bundle and runs from it")

    // HR4: the old bundle is kept, never deleted.
    expect(fm.fileExists(atPath: base.appendingPathComponent("versions/0.1.35/Update Studio KH Helper.app").path),
           "HR4 the pre-rename bundle is left in place")

    // HR5: the name this Mac used until 2026-11-30 still runs from its own bundle, so an upgrade
    // keeps the product name until that version is replaced.
    let successor = makeVersion("0.1.90", oldBundle: false, newBundle: false)
    func helper(_ name: String) {
        let exe = base.appendingPathComponent("versions/0.1.90/\(name).app/Contents/MacOS/\(name)")
        try! fm.createDirectory(at: exe.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! "#!/bin/sh\nexit 0\n".write(to: exe, atomically: true, encoding: .utf8)
        chmod(exe.path, 0o755)
    }
    helper("Studio Launcher KH Helper")
    let successorRun = layout.runnable(for: successor).path
    expect(successorRun.hasSuffix("Studio Launcher KH Helper.app/Contents/MacOS/Studio Launcher KH Helper"),
           "HR5 the 2026-11-30 predecessor bundle still runs from its own executable (\(successorRun))")

    // RP1: a LaunchAgent naming the old helper executable is repointed at the new one, not left on a
    // path the rename removed for ever.
    let agents = base.appendingPathComponent("agents")
    try! fm.createDirectory(at: agents, withIntermediateDirectories: true)
    let installed = base.appendingPathComponent("K/Studio Launcher KH Agent.app")
    try! fm.createDirectory(at: installed.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
    try! "#!/bin/sh\nexit 0\n".write(to: installed.appendingPathComponent("Contents/MacOS/Studio Launcher KH Agent"), atomically: true, encoding: .utf8)
    let job: [String: Any] = ["Label": "com.khupdater.agent",
                              "ProgramArguments": [base.appendingPathComponent("K/Studio Launcher KH Helper.app/Contents/MacOS/Studio Launcher KH Helper").path, "--base", "/x"]]
    let jobURL = agents.appendingPathComponent("com.khupdater.agent.plist")
    try! PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0).write(to: jobURL)
    Recipe.repairLaunchAgents(installedPath: installed.path, fileManager: fm, agentsDirectory: agents)
    let repaired = ((try? PropertyListSerialization.propertyList(from: Data(contentsOf: jobURL), format: nil)) as? [String: Any])
    let firstArg = (repaired?["ProgramArguments"] as? [String])?.first
    expect(firstArg == installed.appendingPathComponent("Contents/MacOS/Studio Launcher KH Agent").path,
           "RP1 a job naming the old helper executable is repointed at the new one (\(firstArg ?? "nil"))")

    // HS1: the bundle the agent runs from is signed as a bundle. A bundle whose executable is signed
    // only as a bare binary is refused by macOS ("code has no resources but signature indicates they
    // must be present"), which showed the owner a "damaged app" dialog on 2026-11-30.
    let signed = base.appendingPathComponent("Signed Helper.app")
    _ = try? HelperBundle.ensure(HelperBundle.Spec(name: "Studio Launcher KH Agent",
                                                   bundleID: "com.khupdater.agent",
                                                   executableName: HelperBundle.helperExecutable),
                                 source: URL(fileURLWithPath: CommandLine.arguments[0]), out: signed)
    let verdict = (try? SystemShell().run("/usr/bin/codesign",
                                          arguments: ["--verify", "--deep", "--strict", signed.path],
                                          timeout: 60))
    expect(verdict?.exitCode == 0,
           "HS1 a helper bundle verifies deep and strict (\(verdict?.stderr ?? "no answer"))")

    // HS2: adding an icon to an already-signed helper bundle re-seals the bundle so deep+strict
    // verification still passes (0.1.91 left an unsealed Resources/AppIcon.icns).
    let iconFile = base.appendingPathComponent("TestIcon.icns")
    try! Data("icns-fixture".utf8).write(to: iconFile)
    _ = try? HelperBundle.ensure(HelperBundle.Spec(name: "Studio Launcher KH Agent",
                                                   bundleID: "com.khupdater.agent",
                                                   executableName: HelperBundle.helperExecutable,
                                                   icon: iconFile),
                                 source: URL(fileURLWithPath: CommandLine.arguments[0]), out: signed)
    let afterIcon = (try? SystemShell().run("/usr/bin/codesign",
                                            arguments: ["--verify", "--deep", "--strict", signed.path],
                                            timeout: 60))
    expect(afterIcon?.exitCode == 0 && fm.fileExists(atPath: signed.appendingPathComponent("Contents/Resources/AppIcon.icns").path),
           "HS2 adding an icon re-seals the helper bundle (\(afterIcon?.stderr ?? "no answer"))")

    // HS3: tampering a sealed helper bundle triggers re-signing on the next ensure and verifies deep+strict.
    let extraResource = signed.appendingPathComponent("Contents/Resources/tamper.txt")
    try! Data("unsealed".utf8).write(to: extraResource)
    let broken = (try? SystemShell().run("/usr/bin/codesign",
                                         arguments: ["--verify", "--deep", "--strict", signed.path],
                                         timeout: 60))
    expect(broken?.exitCode != 0, "HS3 control: an unsealed resource breaks deep+strict verification")
    _ = try? HelperBundle.ensure(HelperBundle.Spec(name: "Studio Launcher KH Agent",
                                                   bundleID: "com.khupdater.agent",
                                                   executableName: HelperBundle.helperExecutable,
                                                   icon: iconFile),
                                 source: URL(fileURLWithPath: CommandLine.arguments[0]), out: signed)
    let healed = (try? SystemShell().run("/usr/bin/codesign",
                                         arguments: ["--verify", "--deep", "--strict", signed.path],
                                         timeout: 60))
    expect(healed?.exitCode == 0,
           "HS3 ensure heals a bundle whose signature no longer verifies (\(healed?.stderr ?? "no answer"))")
}
