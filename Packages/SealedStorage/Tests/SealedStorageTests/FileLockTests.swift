import Foundation
import GRDB
import XCTest
@testable import SealedStorage

/// 1.1.0 (1) was ended by macOS in the background with 0xDEAD10CC. XCTest, not Swift Testing:
/// suspending concerns every database of the process, and these run while no other test does.
final class FileLockTests: XCTestCase {
    private let key = Data(repeating: 7, count: 32)
    private var url = URL(fileURLWithPath: "/")
    private var migrator: DatabaseMigrator {
        var m = DatabaseMigrator()
        m.registerMigration("v1") { try $0.execute(sql: "CREATE TABLE note (id INTEGER PRIMARY KEY, body BLOB NOT NULL)") }
        return m
    }

    override func setUp() { url = FileManager.default.temporaryDirectory.appendingPathComponent("lock-\(UUID().uuidString).sqlite") }
    override func tearDown() { DatabaseSuspension.shared.resume() }

    private func count(_ db: SealedQueue) throws -> Int { try db.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM note") } ?? 0 }

    /// The database as 1.0.0 and 1.1.0 (1) opened it.
    private func openAsBefore() throws -> DatabasePool {
        var config = Configuration()
        let raw = "x'" + key.map { String(format: "%02X", $0) }.joined() + "'"
        config.prepareDatabase { try $0.usePassphrase(raw) }
        let pool = try DatabasePool(path: url.path, configuration: config)
        try migrator.migrate(pool)
        return pool
    }

    func testAnOpenDatabaseHoldsNoLock() throws {
        let db = try SealedDatabase.open(at: url, key: key, migrator: migrator)
        try db.write { try $0.execute(sql: "INSERT INTO note (body) VALUES ('a')") }
        XCTAssertEqual(try count(db), 1)
        XCTAssertFalse(FileLockProbe.isLocked(url))
        // The probe itself sees a lock when there is one.
        try db.write { try $0.execute(sql: "INSERT INTO note (body) VALUES ('b')"); XCTAssertTrue(FileLockProbe.isLocked(url)) }
    }

    /// What the fix is about: the old way holds a lock even when idle, and even when suspended.
    func testTheOldWayHeldALock() throws {
        let pool = try openAsBefore()
        XCTAssertTrue(FileLockProbe.isLocked(url))
        try pool.close()
    }

    /// Left by 1.1.0 (1) with changes still only in the log, as after a crash.
    func testALogLeftByAnEarlierVersionIsMergedAndNothingIsLost() throws {
        let pool = try openAsBefore()
        for i in 0..<200 { try pool.write { try $0.execute(sql: "INSERT INTO note (body) VALUES (?)", arguments: ["note \(i)"]) } }
        let copy = url.deletingLastPathComponent().appendingPathComponent("copy-\(UUID().uuidString).sqlite")
        for suffix in ["", "-wal"] { try FileManager.default.copyItem(atPath: url.path + suffix, toPath: copy.path + suffix) }
        XCTAssertGreaterThan(try FileManager.default.attributesOfItem(atPath: copy.path + "-wal")[.size] as? Int ?? 0, 0)
        try pool.close()
        for _ in 0..<2 {
            let db = try SealedDatabase.open(at: copy, key: key, migrator: migrator)
            XCTAssertEqual(try count(db), 200)
            XCTAssertEqual(try db.read { try String.fetchOne($0, sql: "PRAGMA journal_mode") }, "delete")
            XCTAssertEqual(try db.read { try String.fetchOne($0, sql: "PRAGMA integrity_check") }, "ok")
            XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path + "-wal"))
            XCTAssertFalse(FileLockProbe.isLocked(copy))
            try db.close()
        }
    }

    /// A profile erased while a pass is under way: later accesses fail, and don't crash.
    func testUseAfterClosing() throws {
        let db = try SealedDatabase.open(at: url, key: key, migrator: migrator)
        let failures = Counter()
        DispatchQueue.concurrentPerform(iterations: 9) { i in
            if i == 4 { usleep(20_000); try? db.close(); try? db.close(); return }
            for n in 0..<3000 {
                do { if n % 2 == 0 { _ = try count(db) } else { try db.write { _ = $0.totalChangesCount } } } catch { failures.add() }
            }
        }
        XCTAssertGreaterThan(failures.value, 0)
        XCTAssertThrowsError(try count(db)) { XCTAssertEqual(($0 as? DatabaseError)?.resultCode, .SQLITE_MISUSE) }
        XCTAssertFalse(FileLockProbe.isLocked(url))
    }

    /// GRDB tells only databases that are open already.
    func testOpeningWhileSuspendedIsRefused() throws {
        DatabaseSuspension.shared.suspend()
        XCTAssertThrowsError(try SealedDatabase.open(at: url, key: key, migrator: migrator)) { XCTAssertTrue(DatabaseSuspension.isSuspension($0), "\($0)") }
        XCTAssertFalse(FileLockProbe.isLocked(url))
        DatabaseSuspension.shared.resume()
        XCTAssertEqual(try count(SealedDatabase.open(at: url, key: key, migrator: migrator)), 0)
    }

    /// The largest attachment. The screen waits for a write under way, so it must not take long.
    func testTheLargestAttachment() throws {
        let db = try SealedDatabase.open(at: url, key: key, migrator: migrator), body = Data(repeating: 5, count: 25_000_000)
        let start = Date()
        try db.write { try $0.execute(sql: "INSERT INTO note (body) VALUES (?)", arguments: [body]) }
        let took = Date().timeIntervalSince(start)
        print("25 MB written in \(took) s")
        XCTAssertLessThan(took, 3)
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func add() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    /// Suspends again and again while another thread writes, each time checking that no lock is
    /// held, and that every write that was reported done is there and no other.
    func testSuspendingWithWritesInFlight() async throws {
        let db = try SealedDatabase.open(at: url, key: key, migrator: migrator), url = url
        let body = Data(repeating: 1, count: 400_000)
        let writer = Task.detached { () -> Int in
            var done = 0
            while !Task.isCancelled {
                try? await DatabaseSuspension.shared.retrying {
                    try db.write { for _ in 0..<5 { try $0.execute(sql: "INSERT INTO note (body) VALUES (?)", arguments: [body]) } }
                }
                if !Task.isCancelled { done += 1 }
                if done >= 60 { break }
            }
            return done
        }
        var interrupted = 0
        for round in 0..<40 {
            try await Task.sleep(for: .milliseconds(5 + round % 7 * 6))
            if FileLockProbe.isLocked(url) { interrupted += 1 }
            DatabaseSuspension.shared.suspend()
            for _ in 0..<5 { XCTAssertFalse(FileLockProbe.isLocked(url)); try await Task.sleep(for: .milliseconds(4)) }
            DatabaseSuspension.shared.resume()
        }
        let done = try await writer.value
        XCTAssertEqual(done, 60)
        XCTAssertGreaterThan(interrupted, 0, "no write was under way at any suspension")
        XCTAssertEqual(try count(db), 300, "each transaction is there once and whole")
    }
}
