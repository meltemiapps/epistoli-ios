#if DEBUG || DEMO_DATA
import Foundation
import Synchronization

/// Tests: whether this process holds a lock on a database, as the system checks it before it
/// suspends an app (every lock counts, SQLite's own shared one included).
///
/// A process never conflicts with its own `fcntl` locks, but `flock` on a file opened separately
/// does. Closing such a file would release the process's locks, so they stay open.
public enum FileLockProbe {
    private static let files = Mutex<[String: Int32]>([:])   // by device and inode

    private static func descriptor(_ path: String) -> Int32? {
        var info = stat()
        guard stat(path, &info) == 0 else { precondition(errno == ENOENT); return nil }
        return files.withLock { files in
            let key = "\(info.st_dev)-\(info.st_ino)"
            // The inode of a deleted file isn't used again while the file is open here.
            if let file = files[key] { return file }
            let file = open(path, O_RDWR)
            guard file >= 0 else { precondition(errno == ENOENT); return nil }   // deleted just now
            files[key] = file
            return file
        }
    }

    public static func isLocked(_ database: URL) -> Bool {
        ["", "-wal", "-shm", "-journal"].contains { suffix in
            guard let file = descriptor(database.path + suffix) else { return false }
            guard flock(file, LOCK_EX | LOCK_NB) == 0 else { return true }
            flock(file, LOCK_UN)
            return false
        }
    }
}
#endif
