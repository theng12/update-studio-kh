import Foundation

/// A `serve` must run the version this Mac is actually on. The copy at `bin/khu` is what a job can
/// launch, and promoting a version rewrites `base/current` but not that copy, so a stale `bin/khu`
/// served a server with none of the newer version's fixes, silently (owner rule 2, 2026-11-22).
public enum StaleServe {
    /// The refusal to print, or nil when there is nothing to compare or the two agree.
    public static func refusal(stateDir: URL, fileManager fm: FileManager = .default) -> String? {
        let root = stateDir.deletingLastPathComponent()
        let bin = root.appendingPathComponent("bin/khu")
        let currentLink = root.appendingPathComponent("base/current")
        guard fm.fileExists(atPath: bin.path) else { return nil }
        let current: URL
        if let target = try? fm.destinationOfSymbolicLink(atPath: currentLink.path) {
            current = target.hasPrefix("/") ? URL(fileURLWithPath: target)
                                            : URL(fileURLWithPath: target, relativeTo: currentLink.deletingLastPathComponent()).standardizedFileURL
        } else if fm.fileExists(atPath: currentLink.path) {
            current = currentLink
        } else {
            return nil
        }
        guard fm.fileExists(atPath: current.path),
              let binSHA = try? Signing.sha256Hex(fileAt: bin).hex,
              let currentSHA = try? Signing.sha256Hex(fileAt: current).hex,
              binSHA != currentSHA else { return nil }
        return "serve refused: bin/khu is a different build from the version this Mac is on — "
            + "\(bin.path) sha256 \(binSHA), but \(currentLink.path) → \(current.path) sha256 \(currentSHA). "
            + "Replace bin/khu with the current version, then start serve again."
    }
}