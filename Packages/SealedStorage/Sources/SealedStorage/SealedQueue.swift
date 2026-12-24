import Foundation
import GRDB

/// An open encrypted database: one access at a time, from any thread.
///
/// GRDB's `DatabaseQueue` crashes when it is used after `close`. That happens here: when a profile is
/// erased, a pass over its mailbox may still be under way. This throws instead.
public final class SealedQueue: @unchecked Sendable {   // `lock` guards `isClosed`, and closing against use
    private let queue: DatabaseQueue
    private let lock = NSRecursiveLock()   // recursive, so that GRDB reports an access inside another
    private var isClosed = false

    init(_ queue: DatabaseQueue) { self.queue = queue }

    public func read<T>(_ value: (Database) throws -> T) throws -> T { try whileOpen { try $0.read(value) } }

    @discardableResult
    public func write<T>(_ updates: (Database) throws -> T) throws -> T { try whileOpen { try $0.write(updates) } }

    /// Does nothing the second time.
    public func close() throws {
        try lock.withLock {
            guard !isClosed else { return }
            try queue.close()
            isClosed = true
        }
    }

    /// Returns once the access under way has ended and left no lock, or `false` at `deadline`.
    func waitUntilIdle(before deadline: Date) -> Bool {
        guard lock.lock(before: deadline) else { return false }
        lock.unlock()
        return true
    }

    func whileOpen<T>(_ body: (DatabaseQueue) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed else { throw DatabaseError(resultCode: .SQLITE_MISUSE, message: "The database is closed") }
        return try body(queue)
    }
}
