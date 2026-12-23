import Darwin
import Foundation

/// Lightweight filesystem fingerprint of application paths.
///
/// Records `stat` identity and timestamps so the caller can detect when an
/// application bundle is modified, created, removed, or replaced.
public struct ApplicationCatalogSnapshot: Sendable {
    private struct Stamp: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let mtimeSeconds: Int
        let mtimeNanoseconds: Int
        let ctimeSeconds: Int
        let ctimeNanoseconds: Int

        init?(path: String) {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            self.device = info.st_dev
            self.inode = info.st_ino
            self.mtimeSeconds = Int(info.st_mtimespec.tv_sec)
            self.mtimeNanoseconds = Int(info.st_mtimespec.tv_nsec)
            self.ctimeSeconds = Int(info.st_ctimespec.tv_sec)
            self.ctimeNanoseconds = Int(info.st_ctimespec.tv_nsec)
        }
    }

    public let capturedAt = ContinuousClock.now
    private var stamps: [String: Stamp?] = [:]

    public init() {}

    /// Records the current filesystem state for `path`. Missing paths are
    /// stored as `nil` so later appearance is detected.
    public mutating func record(_ path: String) {
        stamps.updateValue(Stamp(path: path), forKey: path)
    }

    /// Returns `true` when every recorded path still matches its captured state.
    public func matchesDisk() -> Bool {
        for (path, stamp) in stamps {
            if Stamp(path: path) != stamp {
                return false
            }
        }
        return true
    }
}
