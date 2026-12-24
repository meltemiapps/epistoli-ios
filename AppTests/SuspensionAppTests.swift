import Foundation
import XCTest
import EpistoliCore
import KeyExchange
import Messaging
import SealedStorage
@testable import Epistoli

/// The app itself on its way to the background and back, on iPhone, iPad and Mac. Regression for
/// 1.1.0 (1), ended by macOS in the background with 0xDEAD10CC. XCTest, not Swift Testing:
/// suspending concerns every database of the process, and these run while no other test does.
@MainActor
final class SuspensionAppTests: XCTestCase {
    /// Stands in for the system: counts what is under way, and can run out of time.
    @MainActor private final class FakeSystem: WorkAssertions {
        var grants = true
        /// Called when the last request ends: from here on the system may suspend the app.
        var idle: @MainActor () -> Void = {}
        private(set) var open: [Int: @MainActor () -> Void] = [:]
        private var next = 0
        func begin(_ name: String, expired: @escaping @MainActor () -> Void) -> (@MainActor () -> Void)? {
            guard grants else { return nil }
            next += 1
            let id = next
            open[id] = expired
            return { self.open[id] = nil; if self.open.isEmpty { self.idle() } }
        }
        /// Nothing new is given either, as in `SystemAssertions`, until the app is back.
        func runOutOfTime() { grants = false; for expired in open.values { expired() } }
        /// With nothing under way, the system suspends the app.
        var maySuspend: Bool { open.isEmpty }
    }

    private var folder = URL(fileURLWithPath: "/")
    private var environments: [AppEnvironment] = []
    private let id = "tests.suspend." + UUID().uuidString

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        DatabaseSuspension.shared.resume()
        for env in environments { try? env.database.close() }
        try? FileManager.default.removeItem(at: folder)
    }

    /// As `AppEnvironment.make`, but with the keys in memory: locks are what matters here, and the
    /// Mac's Keychain and Secure Enclave need a signed app, which CI doesn't have.
    private func environment(in own: URL) throws -> AppEnvironment {
        let secrets = MemorySecretStore(), wrapper = try SecureEnclaveKeyWrapper.ephemeral()
        let file = own.appendingPathComponent("store.sqlite"), cloud = folder.appendingPathComponent("cloud", isDirectory: true)
        let database = try SealedDatabase.open(at: file, key: DatabaseKeyProvider(store: secrets, wrapper: wrapper).key(), migrator: AppEnvironment.migrator)
        return AppEnvironment(identities: IdentityStore(store: secrets, wrapper: wrapper),
                              contacts: ContactStore(db: database), conversations: ConversationStore(db: database),
                              sync: SyncStore(db: database),
                              items: FolderPrivateStore(folder: cloud.appendingPathComponent("private", isDirectory: true)),
                              profile: .first, otherStates: { [] },
                              transportKind: .loopback, loopbackRoot: cloud, cloud: nil,
                              cloudState: own.appendingPathComponent("CloudKit"),
                              backups: FolderKeyBackupStore(folder: cloud.appendingPathComponent("backup", isDirectory: true)),
                              ledger: KeyBackupLedger(store: secrets),
                              database: database, databaseURL: file,
                              secrets: KeychainStore(service: id), wrapperTag: id,
                              installMarker: InstallMarker(databaseURL: file),
                              databaseExisted: false)
    }

    private func model(_ name: String, _ lifetime: AppLifetime) async throws -> (AppModel, URL) {
        let own = folder.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
        let env = try environment(in: own)
        environments.append(env)
        let defaults = UserDefaults(suiteName: id)!
        let model = AppModel(environment: { env }, defaults: defaults)
        model.lifetime = lifetime
        try await model.createIdentity(name: name)
        return (model, env.databaseURL)
    }

    private func pair(_ lifetime: AppLifetime) async throws -> (AppModel, AppModel, ConversationID, [URL]) {
        let (a, first) = try await model("a", lifetime), (b, second) = try await model("b", lifetime)
        _ = try a.accept(ContactCodec.read(b.myCode(), source: .scannedInPerson))
        _ = try b.accept(ContactCodec.read(a.myCode(), source: .scannedInPerson))
        return (a, b, try a.openChat(with: a.contacts[0]), [first, second])
    }

    /// Not a moment later: no lock at the instant the last request for time ends.
    private func checkLocks(when system: FakeSystem, _ lifetime: AppLifetime, _ files: [URL]) {
        system.idle = { if lifetime.isBackground { for file in files { XCTAssertFalse(FileLockProbe.isLocked(file)) } } }
    }

    private func wait(_ what: String, until condition: () -> Bool) async {
        for _ in 0..<1000 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), what)
    }

    private func texts(_ model: AppModel, _ chat: ConversationID) -> [String] {
        model.messages(in: chat).compactMap { if case .text(let text) = $0.content { text } else { nil } }
    }

    /// Sending and fetching under way when the app leaves the screen: they finish first, then no
    /// lock is left, and everything is there.
    func testWorkFinishesBeforeTheAppMayBeSuspended() async throws {
        let system = FakeSystem(), lifetime = AppLifetime(assertions: system, grace: .milliseconds(50))
        let (a, b, chat, files) = try await pair(lifetime)
        checkLocks(when: system, lifetime, files)
        for round in 0..<6 {
            let photo = OutgoingAttachment(data: Data(repeating: 9, count: 3_000_000), name: "p.jpg", mime: "image/jpeg", source: .photos)
            let sending = Task { await a.send(attachment: photo, in: chat); await a.send(text: "round \(round)", in: chat) }
            let fetching = Task { await b.receiveNow() }
            try await Task.sleep(for: .milliseconds(4 * round))
            lifetime.enteredBackground()
            XCTAssertFalse(system.maySuspend, "time was asked for at once")
            await wait("the work ends") { system.maySuspend }
            // The system could suspend the app here.
            XCTAssertTrue(DatabaseSuspension.shared.isSuspended)
            for file in files { XCTAssertFalse(FileLockProbe.isLocked(file)) }
            lifetime.returnedToScreen()
            XCTAssertFalse(DatabaseSuspension.shared.isSuspended)
            await sending.value; await fetching.value
            XCTAssertNil(a.sendError)
        }
        await b.receiveNow()
        XCTAssertEqual(texts(a, chat), (0..<6).map { "round \($0)" })
        XCTAssertEqual(texts(b, chat), texts(a, chat))
        XCTAssertEqual(b.messages(in: chat).count, 12)
    }

    /// The system's time runs out in the middle of sending.
    func testRunningOutOfTimeLosesNothing() async throws {
        let system = FakeSystem(), lifetime = AppLifetime(assertions: system, grace: .milliseconds(50))
        let (a, b, chat, files) = try await pair(lifetime)
        checkLocks(when: system, lifetime, files)
        for round in 0..<12 {
            // Large ones too: the time runs out while 20 MB are being written.
            let photo = OutgoingAttachment(data: Data(repeating: 9, count: 20_000_000), name: "p.jpg", mime: "image/jpeg", source: .photos)
            let sending = Task { if round % 3 == 0 { await a.send(attachment: photo, in: chat) }; await a.send(text: "round \(round)", in: chat) }
            await wait("sending starts") { !system.maySuspend }
            try await Task.sleep(for: .milliseconds(round % 3 == 0 ? 40 * round : round))
            lifetime.enteredBackground()
            system.runOutOfTime()
            XCTAssertTrue(DatabaseSuspension.shared.isSuspended)
            XCTAssertTrue(system.maySuspend)
            try await Task.sleep(for: .milliseconds(100))
            for file in files { XCTAssertFalse(FileLockProbe.isLocked(file)) }
            system.grants = true
            lifetime.returnedToScreen()
            await sending.value
            XCTAssertNil(a.sendError)
        }
        await b.receiveNow()
        XCTAssertEqual(texts(a, chat), (0..<12).map { "round \($0)" })
        XCTAssertEqual(texts(b, chat), texts(a, chat))
    }

    /// A push or background refresh opens the databases for as long as it needs them, and what it
    /// fetched is on screen afterwards.
    func testFetchingInTheBackground() async throws {
        let system = FakeSystem(), lifetime = AppLifetime(assertions: system, grace: .milliseconds(20))
        let (a, b, chat, files) = try await pair(lifetime)
        await a.send(text: "first", in: chat); await b.receiveNow()
        XCTAssertEqual(texts(b, chat), ["first"])   // on screen
        lifetime.enteredBackground()
        await wait("idle") { system.maySuspend }
        XCTAssertTrue(DatabaseSuspension.shared.isSuspended)
        // What is already shown stays, though the database can't be read.
        b.reload()
        XCTAssertEqual(texts(b, chat), ["first"]); XCTAssertEqual(b.conversations.count, 1); XCTAssertEqual(b.contacts.count, 1)

        await a.send(text: "second", in: chat); await b.receiveNow()
        XCTAssertTrue(DatabaseSuspension.shared.isSuspended, "suspended again once done")
        for file in files { XCTAssertFalse(FileLockProbe.isLocked(file)) }

        // No time is given: nothing is written, and nothing is lost.
        system.grants = false
        await b.receiveNow()
        XCTAssertTrue(DatabaseSuspension.shared.isSuspended)
        system.grants = true
        lifetime.returnedToScreen()
        b.reload()
        XCTAssertEqual(texts(b, chat), ["first", "second"])
    }
}
