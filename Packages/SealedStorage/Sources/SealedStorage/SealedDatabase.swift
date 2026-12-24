import Foundation
import GRDB
import os

/// Opens SQLCipher-encrypted databases.
public enum SealedDatabase {
    /// Opens (or creates) the database at `url`, encrypted with a raw 32-byte key, and runs `migrator`.
    /// Throws `SealedStorageError.databaseLocked` if the key is wrong or the file is not ours.
    ///
    /// The database keeps a rollback journal, not a write-ahead log. With a log, SQLite holds a
    /// shared lock on the file for as long as it is open. The system lets an app be suspended with
    /// such a lock only if it recognises the file as SQLite, which it can't here: the header is
    /// encrypted too. Up to 1.1.0 (1) it was a log, and macOS ended the app in the background
    /// (0xDEAD10CC). With a rollback journal there is a lock only during a transaction.
    public static func open(at url: URL, key: Data, migrator: DatabaseMigrator = DatabaseMigrator()) throws -> SealedQueue {
        precondition(key.count == 32, "SQLCipher raw key must be 32 bytes")
        var config = Configuration()
        config.observesSuspensionNotifications = true   // DatabaseSuspension
        let rawKey = "x'" + key.map { String(format: "%02X", $0) }.joined() + "'"
        config.prepareDatabase { db in
            // A blob literal passed to sqlite3_key is used as the raw key (no PBKDF2).
            try db.usePassphrase(rawKey)
            try db.execute(sql: "PRAGMA cipher_memory_security = ON")
        }
        let sealed: SealedQueue
        do {
            sealed = SealedQueue(try DatabaseQueue(path: url.path, configuration: config))
            DatabaseSuspension.shared.add(sealed)
            if DatabaseSuspension.shared.isSuspended { throw DatabaseSuspension.refusal }
            // Force a read so a wrong key fails here, not later.
            _ = try sealed.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM sqlite_master") }
        } catch let error as DatabaseError where error.resultCode == .SQLITE_NOTADB {
            throw SealedStorageError.databaseLocked
        }
        try sealed.whileOpen { queue in
            try queue.inDatabase(keepNoLog)
            try migrator.migrate(queue)
        }
        return sealed
    }

    private static func keepNoLog(_ db: Database) throws {
        // Merges a log left by an earlier version into the file first. SQLite does it in a way that
        // survives being stopped halfway. If something else has the file open it stays as it was,
        // and the next launch tries again.
        guard try String.fetchOne(db, sql: "PRAGMA journal_mode") != "delete" else { return }
        let mode = try? String.fetchOne(db, sql: "PRAGMA journal_mode = DELETE")
        if mode != "delete" {
            Logger(subsystem: Bundle.main.bundleIdentifier ?? "app", category: "storage").fault("The database still has a log")
        }
    }

    /// The SQLCipher version linked into the app.
    public static func cipherVersion() throws -> String? {
        let queue = try DatabaseQueue()
        return try queue.read { try String.fetchOne($0, sql: "PRAGMA cipher_version") }
    }
}
