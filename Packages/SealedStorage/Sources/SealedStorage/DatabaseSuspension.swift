import Foundation
import GRDB
import os
import Synchronization

/// Stops every open database from taking a lock while the system may suspend the app.
///
/// The system terminates an app that it suspends while the app holds a file lock (0xDEAD10CC).
/// `SealedDatabase` leaves no lock between transactions; this closes the remaining gap, a
/// transaction under way at that moment. One for the whole process, like GRDB's notifications.
public final class DatabaseSuspension: Sendable {
    public static let shared = DatabaseSuspension()

    private struct Weak: Sendable { weak var queue: SealedQueue? }
    private let suspended = Mutex(false)
    private let queues = Mutex<[Weak]>([])

    public var isSuspended: Bool { suspended.withLock { $0 } }

    /// GRDB tells only databases that are open already.
    static var refusal: DatabaseError { DatabaseError(resultCode: .SQLITE_ABORT, message: "Database is suspended") }

    func add(_ queue: SealedQueue) { queues.withLock { $0.removeAll { $0.queue == nil }; $0.append(Weak(queue: queue)) } }

    /// Interrupts and rolls back what is under way, and refuses every access until `resume`.
    ///
    /// Returns once no database holds a lock: undoing a large write or finishing a commit takes a
    /// moment, and the app may be suspended right after this. Not for longer than `limit`, as the
    /// system also ends an app that doesn't answer.
    public func suspend(waiting limit: TimeInterval = 3) {
        suspended.withLock { on in
            guard !on else { return }
            on = true
            NotificationCenter.default.post(name: Database.suspendNotification, object: nil)
        }
        let deadline = Date(timeIntervalSinceNow: limit)
        for queue in queues.withLock({ $0.compactMap(\.queue) }) where !queue.waitUntilIdle(before: deadline) {
            Logger(subsystem: Bundle.main.bundleIdentifier ?? "app", category: "storage").fault("A database is still busy while it is suspended")
        }
    }

    public func resume() {
        suspended.withLock { on in
            guard on else { return }
            on = false
            NotificationCenter.default.post(name: Database.resumeNotification, object: nil)
        }
    }

    /// The access was refused or rolled back because of `suspend`: nothing was written.
    public static func isSuspension(_ error: any Error) -> Bool {
        guard let code = (error as? DatabaseError)?.resultCode else { return false }
        return code == .SQLITE_INTERRUPT || code == .SQLITE_ABORT
    }

    /// Runs `body`, and again after `resume` for as long as a suspension stops it. For steps that must
    /// not be lost once something has been sent. `body` must be safe to repeat.
    public func retrying<T>(_ body: () throws -> T) async throws -> T {
        while true {
            do { return try body() } catch where Self.isSuspension(error) {
                // The process stands still while it is suspended; this goes on when it wakes.
                repeat { try await Task.sleep(for: .milliseconds(50)) } while isSuspended
            }
        }
    }
}
