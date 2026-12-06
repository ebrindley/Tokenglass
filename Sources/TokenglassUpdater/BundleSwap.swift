import Foundation

/// Puts a new app bundle where an old one is, and puts the old one back if
/// anything goes wrong. The old bundle is kept under a backup name beside the
/// destination until `check` has accepted the new one. A destination that is a
/// symbolic link (dangling or not) counts as present and is never replaced or
/// deleted, and a destination Tokenglass did not create is never removed.
public enum BundleSwap {
    public struct Failure: Error, LocalizedError, Equatable {
        public var reason: String
        /// True when the previous bundle is back at its path (or there was none).
        public var restored: Bool
        public var backup: URL?

        public var errorDescription: String? {
            if restored { return "\(reason) The previous version is still in place." }
            if let backup { return "\(reason) The previous version could not be put back; it is at \(backup.path)." }
            return "\(reason) The previous version could not be put back."
        }
    }

    /// True when anything, a dangling link included, is at `url`.
    public static func isPresent(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    public static func isLink(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFLNK
    }

    /// Replaces `destination` with `staged` (a bundle on the same volume).
    /// `check` runs on the bundle at `destination` after the swap; if it throws,
    /// or the swap itself fails, the original is restored and `Failure` is thrown.
    public static func replace(_ destination: URL, with staged: URL, check: (URL) throws -> Void = { _ in }) throws {
        let fm = FileManager.default
        if isLink(destination) {
            throw Failure(reason: "\(destination.lastPathComponent) is a link, and Tokenglass does not replace links.", restored: true, backup: nil)
        }
        guard isPresent(destination) else {
            // Nothing is there. A failed move leaves the destination as it was.
            do { try fm.moveItem(at: staged, to: destination) }
            catch { throw Failure(reason: error.localizedDescription, restored: true, backup: nil) }
            do { try check(destination) }
            catch {
                // The bundle at the destination is the one just moved there.
                try? fm.removeItem(at: destination)
                throw Failure(reason: error.localizedDescription, restored: !isPresent(destination), backup: nil)
            }
            return
        }
        let backupName = ".\(destination.deletingPathExtension().lastPathComponent).backup-\(UUID().uuidString).app"
        let backup = destination.deletingLastPathComponent().appending(path: backupName, directoryHint: .isDirectory)
        var swapped = false
        do {
            _ = try fm.replaceItemAt(destination, withItemAt: staged, backupItemName: backupName, options: [.withoutDeletingBackupItem])
            swapped = true
            try check(destination)
        } catch {
            let restored = restore(destination, from: backup, swapped: swapped)
            throw Failure(reason: error.localizedDescription, restored: restored, backup: restored ? nil : backup)
        }
        try? fm.removeItem(at: backup)
    }

    /// Puts the original back and confirms it is there. When the swap did not
    /// happen, the destination is only touched if it is missing.
    private static func restore(_ destination: URL, from backup: URL, swapped: Bool) -> Bool {
        let fm = FileManager.default
        do {
            if swapped {
                // The bundle at the destination is the new one this swap put there.
                if isPresent(destination) { try fm.removeItem(at: destination) }
                try fm.moveItem(at: backup, to: destination)
            } else if !isPresent(destination), isPresent(backup) {
                try fm.moveItem(at: backup, to: destination)
            } else if isPresent(backup) {
                try? fm.removeItem(at: backup)
            }
        } catch { return false }
        return isPresent(destination) && !isPresent(backup)
    }
}
