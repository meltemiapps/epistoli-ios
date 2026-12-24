import Foundation
import GRDB
import XCTest
import EpistoliCore
import KeyExchange
import SealedStorage
@testable import Messaging

/// The app goes to the background in the middle of sending and fetching. XCTest, not Swift Testing:
/// suspending concerns every database of the process, and these run while no other test does.
final class SuspensionTests: XCTestCase {
    /// Loopback, with something happening right after an envelope is delivered or the inbox is read.
    private struct Hooked: Transport {
        let base: LoopbackTransport
        var delivered: @Sendable () -> Void = {}
        var read: @Sendable () -> Void = {}
        func prepare(_ c: ConversationID, recipients: [TransportAddress], mailboxes: [TransportAddress: MailboxID],
                     seal: @Sendable (TransportAddress, Invitation) throws -> Data) async throws {
            try await base.prepare(c, recipients: recipients, mailboxes: mailboxes, seal: seal)
        }
        func deliver(_ e: Data, id: UUID, conversation: ConversationID, to: [TransportAddress]) async throws {
            try await base.deliver(e, id: id, conversation: conversation, to: to); delivered()
        }
        func putBlob(_ d: Data, id: UUID, conversation: ConversationID) async throws { try await base.putBlob(d, id: id, conversation: conversation) }
        func blob(_ id: UUID, route: String?) async throws -> Data? { try await base.blob(id, route: route) }
        func inbox() async throws -> [InboxItem] { let items = try await base.inbox(); read(); return items }
        func remove(_ i: InboxItem) async throws { try await base.remove(i) }
        func reject(_ i: InboxItem) async throws { try await base.reject(i) }
        func retryRejected() async throws { try await base.retryRejected() }
        func join(_ i: Invitation, mayWrite: Bool) async throws {}
    }

    private struct Phone {
        let identity: Identity, contacts: ContactStore, store: ConversationStore, url: URL, transport: LoopbackTransport

        init(_ name: String, root: URL) throws {
            let wrapper = try SecureEnclaveKeyWrapper.ephemeral()
            identity = try IdentityStore(store: MemorySecretStore(), wrapper: wrapper).create(displayName: name)
            var migrator = DatabaseMigrator()
            ContactStore.registerMigrations(in: &migrator)
            ConversationStore.registerMigrations(in: &migrator)
            url = root.appendingPathComponent(name + ".sqlite")
            let db = try SealedDatabase.open(at: url, key: try DatabaseKeyProvider(store: MemorySecretStore(), wrapper: wrapper).key(), migrator: migrator)
            contacts = ContactStore(db: db); store = ConversationStore(db: db)
            transport = LoopbackTransport(root: root, owner: identity.address)
        }

        func messenger(_ t: (any Transport)? = nil) -> Messenger {
            Messenger(identity: identity, contacts: contacts, store: store, transport: t ?? transport)
        }
        func add(_ other: Phone) throws -> Contact {
            try contacts.offer(try ContactCodec.read(try ContactCodec.code(for: other.identity), source: .scannedInPerson), from: identity).contact
        }
        func texts(_ id: ConversationID) throws -> [String] { try store.messages(in: id).compactMap { if case .text(let t) = $0.content { t } else { nil } } }
    }

    private var root = URL(fileURLWithPath: "/")
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("suspend-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() { DatabaseSuspension.shared.resume(); try? FileManager.default.removeItem(at: root) }

    /// Suspended after the message has gone out but before it is stored here.
    func testAMessageBeingSentIsStoredAfterResuming() async throws {
        let a = try Phone("a", root: root), b = try Phone("b", root: root)
        let chat = try a.messenger().directConversation(with: a.add(b)).id
        _ = try b.add(a)
        let sending = Task { [m = a.messenger(Hooked(base: a.transport, delivered: { DatabaseSuspension.shared.suspend() }))] in
            try await m.send(text: "on its way", in: chat)
        }
        let gone = expectation(description: "delivered")
        Task { while !DatabaseSuspension.shared.isSuspended { try? await Task.sleep(for: .milliseconds(5)) }; gone.fulfill() }
        await fulfillment(of: [gone], timeout: 10)
        for _ in 0..<20 { XCTAssertFalse(FileLockProbe.isLocked(a.url)); try await Task.sleep(for: .milliseconds(10)) }
        DatabaseSuspension.shared.resume()
        _ = try await sending.value
        XCTAssertEqual(try a.texts(chat), ["on its way"])
        let received = try await b.messenger().receive().received
        XCTAssertEqual(received, 1)
        XCTAssertEqual(try b.texts(chat), ["on its way"])
    }

    /// Suspended before anything went out: the message is sent after resuming, once.
    func testAMessageWrittenWhileSuspendedGoesOutAfterResuming() async throws {
        let a = try Phone("a", root: root), b = try Phone("b", root: root)
        let chat = try a.messenger().directConversation(with: a.add(b)).id
        _ = try b.add(a)
        DatabaseSuspension.shared.suspend()
        let photo = OutgoingAttachment(data: Data(repeating: 3, count: 200_000), name: "p.jpg", mime: "image/jpeg", source: .photos)
        let sending = Task { [m = a.messenger()] in try await m.send(attachment: photo, in: chat) }
        try await Task.sleep(for: .milliseconds(300))
        let before = try await b.transport.inbox().count
        XCTAssertEqual(before, 0)
        DatabaseSuspension.shared.resume()
        let sent = try await sending.value
        let received = try await b.messenger().receive().received
        XCTAssertEqual(received, 1)
        XCTAssertEqual(try b.store.attachmentData(of: sent.id), photo.data)
    }

    /// Suspended with fetched messages in hand: none is lost, set aside or stored twice.
    func testMessagesBeingReceivedAreStoredAfterResuming() async throws {
        let a = try Phone("a", root: root), b = try Phone("b", root: root)
        let chat = try a.messenger().directConversation(with: a.add(b)).id
        _ = try b.add(a)
        let texts = (0..<30).map { "message \($0)" }
        for text in texts { try await a.messenger().send(text: text, in: chat) }
        let first = try await b.messenger(Hooked(base: b.transport, read: { DatabaseSuspension.shared.suspend() })).receive()
        XCTAssertEqual(first.received, 0); XCTAssertEqual(first.waiting, 30); XCTAssertEqual(first.rejected, 0)
        XCTAssertFalse(FileLockProbe.isLocked(b.url))
        DatabaseSuspension.shared.resume()

        // And at any moment during a pass.
        let flicker = Task.detached {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(7)); DatabaseSuspension.shared.suspend()
                try? await Task.sleep(for: .milliseconds(3)); DatabaseSuspension.shared.resume()
            }
        }
        var received = 0, rejected = 0
        for _ in 0..<200 where received < 30 { if let r = try? await b.messenger().receive() { received += r.received; rejected += r.rejected } }
        flicker.cancel(); await flicker.value
        DatabaseSuspension.shared.resume()
        _ = try await b.messenger().receive()
        XCTAssertEqual(rejected, 0)
        XCTAssertEqual(try b.texts(chat), texts)
    }

    /// Taking over another device's changes, suspended again and again: a deleted contact's chat goes
    /// too, a new chat keeps its settings, and a pass cut short still says that contacts changed.
    func testChangesFromALinkedDeviceAreWholeAfterInterruptions() async throws {
        let (phone, mac, friend, clock) = try await linked()
        var reported = 0
        let flicker = Task.detached {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(Int.random(in: 1...25))); DatabaseSuspension.shared.suspend()
                try? await Task.sleep(for: .milliseconds(2)); DatabaseSuspension.shared.resume()
            }
        }
        func onMac(until done: () throws -> Bool) async throws {
            for _ in 0..<400 {
                clock.advance(1)
                if let report = try? await mac.engine.sync() { reported += report.contactsChanged ? 1 : 0; if (try? done()) == true { return } }
            }
            XCTFail("never in step")
        }
        func onPhone(_ body: () throws -> Void) async throws { try await DatabaseSuspension.shared.retrying { try body() } }
        func pushed() async { for _ in 0..<400 { clock.advance(1); if (try? await phone.engine.sync()) != nil { return } } }
        for round in 1...5 {
            try await onPhone { try phone.add(friend) }
            var chat: ConversationID?
            try await onPhone { chat = try phone.chat(friend) }
            let id = chat!
            try await onPhone { try phone.store.adopt(id, pgp: false, lamport: 40) }
            await pushed()
            try await onMac { try mac.store.conversation(id)?.lamport == 40 }
            XCTAssertEqual(reported, round)
            clock.advance(5)
            try await onPhone { if let known = try phone.contacts.all().first { try phone.contacts.delete(known.id, now: clock.now) } }
            try await onPhone { try phone.store.delete(id) }
            await pushed()
            try await onMac { try mac.contacts.all().isEmpty }
            var left = true
            try await DatabaseSuspension.shared.retrying { left = try mac.store.conversation(id) != nil }
            XCTAssertFalse(left, "the chat went with the contact")
        }
        flicker.cancel(); await flicker.value
    }

    private func linked() async throws -> (phone: Device, mac: Device, friend: Device, clock: TestClock) {
        let cloud = MockCloud(), clock = TestClock()
        let phone = try Device(user: "_a1", cloud: cloud, clock: clock), mac = try Device(user: "_a1", cloud: cloud, clock: clock)
        let friend = try Device(user: "_b2", cloud: cloud, clock: clock)
        try phone.create("Eleni"); try friend.create("Nikos")
        let link = try await mac.newLink()
        let scanned = try await phone.scan(link)
        _ = try await link.check()
        try await phone.approve(scanned)
        try await mac.finish(link)
        try await mac.step(); try await phone.step(); try await mac.step()
        return (phone, mac, friend, clock)
    }

    /// iCloud, with the app going to the background right after an item is read.
    private struct SuspendingStore: PrivateStore {
        let base: MockPrivateStore
        func put(_ data: Data, name: String) async throws { try await base.put(data, name: name) }
        func get(_ name: String) async throws -> Data? {
            let found = try await base.get(name)
            if found != nil { DatabaseSuspension.shared.suspend() }
            return found
        }
        func delete(_ name: String) async throws { try await base.delete(name) }
        func accountID() async throws -> String { try await base.accountID() }
    }

    /// Another device's changes, read just before the suspension, aren't taken for seen.
    func testALinkedDevicesChangesAreReadAgain() async throws {
        let (phone, mac, friend, clock) = try await linked()
        try phone.add(friend)
        try await phone.step()
        let engine = SyncEngine(identity: mac.me, contacts: mac.contacts, conversations: mac.store, store: mac.sync,
                                cloud: SuspendingStore(base: mac.items), now: { clock.now })
        do { try await engine.sync(); XCTFail("the database was suspended") } catch { XCTAssertTrue(Messenger.isTemporary(error), "\(error)") }
        DatabaseSuspension.shared.resume()
        XCTAssertEqual(try mac.contacts.all().count, 0)
        try await mac.step()
        XCTAssertEqual(try mac.contacts.all().map(\.address), [friend.me.address])
    }
}
