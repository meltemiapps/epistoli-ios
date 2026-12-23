import CryptoKit
import Foundation
import GRDB
import Testing
import EpistoliCore
import KeyExchange
import KeyExchangeTestSupport
import SealedCrypto
import SealedStorage
@testable import Messaging

/// One device on the mocked iCloud, with its own Secure Enclave key, Keychain and database.
/// Several can use the same iCloud user, as linked devices do.
/// One test uses it at a time.
final class Device: @unchecked Sendable {
    let user: String
    let cloud: MockCloud
    let clock: TestClock
    let secrets = MemorySecretStore()
    let identities: IdentityStore
    let contacts: ContactStore
    let store: ConversationStore
    let sync: SyncStore
    let folder: URL
    let wrapper: SecureEnclaveKeyWrapper
    let database: any DatabaseWriter
    var me: Identity!
    var messenger: Messenger!
    var engine: SyncEngine!

    init(user: String, cloud: MockCloud, clock: TestClock) throws {
        self.user = user; self.cloud = cloud; self.clock = clock
        wrapper = try SecureEnclaveKeyWrapper.ephemeral()
        identities = IdentityStore(store: secrets, wrapper: wrapper)
        var migrator = DatabaseMigrator()
        ContactStore.registerMigrations(in: &migrator)
        ConversationStore.registerMigrations(in: &migrator)
        SyncStore.registerMigrations(in: &migrator)
        let temporary = FileManager.default.temporaryDirectory
        let db = try SealedDatabase.open(at: temporary.appendingPathComponent("dev-\(UUID().uuidString).sqlite"),
                                         key: DatabaseKeyProvider(store: secrets, wrapper: wrapper).key(), migrator: migrator)
        database = db
        contacts = ContactStore(db: db); store = ConversationStore(db: db); sync = SyncStore(db: db)
        folder = temporary.appendingPathComponent("dev-state-\(UUID().uuidString)", isDirectory: true)
    }

    var items: MockPrivateStore { MockPrivateStore(cloud: cloud, user: user) }

    func create(_ name: String, address: TransportAddress? = nil) throws {
        try start(as: identities.create(displayName: name, address: address ?? CloudKitTransport.address(forUser: user)!))
    }

    func start(as identity: Identity, skipping others: [Device] = []) throws {
        me = identity
        let clock = clock, folders = others.map(\.folder)
        let transport = try CloudKitTransport(database: MockCloudDatabase(cloud: cloud, user: user), me: identity.address, mailbox: identity.mailbox,
                                              folder: folder, places: try sync.places(),
                                              claimedElsewhere: { zone in folders.contains { CloudKitTransport.claimedZones(in: $0).contains(zone) } },
                                              now: { clock.now }, cleanupInterval: 0)
        messenger = Messenger(identity: identity, contacts: contacts, store: store, transport: transport,
                              previousKeys: try identities.previousKeys(), now: { clock.now })
        engine = SyncEngine(identity: identity, contacts: contacts, conversations: store, store: sync, cloud: items, now: { clock.now })
    }

    func add(_ other: Device, scanned: Bool = true) throws {
        clock.advance(1)
        _ = try contacts.offer(ContactCodec.read(ContactCodec.code(for: other.me), source: scanned ? .scannedInPerson : .receivedOtherwise),
                               from: me, now: clock.now)
    }

    func contact(_ other: Device) throws -> Contact { try #require(try contacts.all().first { $0.address == other.me.address }) }
    func chat(_ other: Device) throws -> ConversationID { try messenger.directConversation(with: contact(other)).id }
    func texts(_ id: ConversationID) throws -> [String] {
        try store.messages(in: id).compactMap { if case .text(let t) = $0.content { t } else { nil } }
    }
    @discardableResult func receive() async throws -> ReceiveReport { clock.advance(1); return try await messenger.receive() }
    @discardableResult func step() async throws -> SyncReport { clock.advance(1); return try await engine.sync() }

    func newLink(name: String = "MacBook Air") async throws -> NewDeviceLink {
        let clock = clock
        return try await NewDeviceLink(deviceName: name, kind: .computer, store: items, now: { clock.now })
    }

    func answer(_ text: String) async throws -> PhoneAnswer {
        let clock = clock
        return try await PhoneLink.start(scanned: text, store: items, used: sync, now: { clock.now })
    }

    /// Scans, and lets the new device see the answer and reveal its number.
    func scan(_ link: NewDeviceLink) async throws -> PhoneLink {
        let answer = try await answer(link.code.text)
        _ = try await link.check()
        return try #require(try await answer.check())
    }

    func approve(_ link: PhoneLink, digits: String? = nil) async throws {
        try await link.approve(confirmed: digits ?? link.digits, identity: me, contacts: contacts, conversations: store, devices: sync,
                               thisName: "iPhone", thisKind: .phone, places: await messenger.places())
    }

    func finish(_ link: NewDeviceLink) async throws {
        guard case .received(let package) = try await link.check() else { Issue.record("no package"); return }
        try start(as: package.install(as: link.device, identities: identities, contacts: contacts, conversations: store, store: sync, now: clock.now))
        await link.cancel()
    }
}

extension Device {
    /// A text with any counter, sealed for one person only, straight into the chat's zone.
    func send(_ text: String, counter: UInt64, in chat: ConversationID, to other: Device) async throws {
        clock.advance(1)
        let group = try chat.kind == .group ? GroupInfo(title: "", members: store.conversation(chat)!.members.map { GroupMember(address: $0, name: "", publicKey: Data()) }) : nil
        let payload = Payload(id: UUID(), from: me.address, conversation: chat, group: group, lamport: counter, sentAt: clock.now, content: .text(text))
        try await deliver(payload, signedBy: me, in: chat, to: other)
    }

    /// New content under the name of an old record, as somebody with the old key and iCloud could do.
    func overwrite(_ record: String, signedBy old: Identity, in chat: ConversationID, to other: Device) async throws {
        let payload = Payload(id: UUID(uuidString: record)!, from: me.address, conversation: chat, group: nil, lamport: 9,
                              sentAt: Date(timeIntervalSince1970: 1_800_000_000), content: .text("forged"))
        try other.store.delete(chat)   // so that the ID isn't known here
        try await deliver(payload, signedBy: old, in: chat, to: other)
    }

    private func deliver(_ payload: Payload, signedBy signer: Identity, in chat: ConversationID, to other: Device) async throws {
        let envelope = try Envelope(id: payload.id, from: payload.from, mode: .pgp,
                                    body: SealedCrypto.encrypt(payload.encoded(), to: [other.me.publicKey], signedBy: signer.privateKey)).encoded()
        let transport = try CloudKitTransport(database: MockCloudDatabase(cloud: cloud, user: user), me: me.address, mailbox: me.mailbox, folder: folder)
        try await transport.deliver(envelope, id: payload.id, conversation: chat, to: [other.me.address])
    }

    /// "Unlink all and change my key".
    func changeKey(announce: Bool = true) async throws {
        let old = me!
        let audience = try messenger.keyChangeAudience()
        try start(as: identities.rotateKey(of: old))
        guard announce else { return }
        try sync.queueAnnouncements(audience, signer: old.fingerprint.hex)
        await messenger.deliverAnnouncements(from: sync, previousKeys: try identities.previousKeys())
    }

    func breakConversations() throws { try database.write { try $0.execute(sql: "DROP TABLE readElsewhere") } }
}

extension ContactStore {
    /// Zeros would compress to nothing.
    func fillWithRandomKeys() throws {
        for var contact in try all() where contact.address.isProfile {
            contact.keys[0].publicKey = Data((0..<ContactRules.maxKeyBytes).map { _ in UInt8.random(in: 0...255) })
            try merge(contact, changed: 2)
        }
    }
}

struct World {
    let cloud = MockCloud()
    var clock: TestClock { cloud.clock }
    let phone: Device, friend: Device
    init() throws {
        phone = try Device(user: "_aaaa1111", cloud: cloud, clock: cloud.clock)
        friend = try Device(user: "_bbbb2222", cloud: cloud, clock: cloud.clock)
        try phone.create("Μαρία"); try friend.create("Νίκος")
        try phone.add(friend); try friend.add(phone)
    }
    func device(user: String? = nil) throws -> Device { try Device(user: user ?? phone.user, cloud: cloud, clock: cloud.clock) }
    func linked() async throws -> Device {
        let mac = try device(), link = try await mac.newLink()
        try await phone.approve(phone.scan(link))
        try await mac.finish(link)
        return mac
    }
    /// Both ways, twice, so each has seen the other's latest state.
    func settle(_ devices: Device...) async throws { for _ in 0..<2 { for d in devices { try await d.step() } } }
}

@Suite struct PairingTests {
    @Test func handsOverKeyContactsAndHistory() async throws {
        let w = try World(), chat = try w.phone.chat(w.friend)
        try await w.phone.messenger.send(text: "Καλημέρα", in: chat)
        try await w.friend.receive()
        try await w.friend.messenger.send(text: "Γεια!", in: chat)
        try await w.phone.receive()

        let mac = try w.device(), link = try await mac.newLink()
        #expect(try await link.check() == .waiting)
        let answer = try await w.phone.answer(link.code.text)
        #expect(answer.code.deviceName == "MacBook Air")
        // The new device has to see the answer before the phone can know the digits.
        #expect(try await answer.check() == nil)
        guard case .compare = try await link.check() else { Issue.record("no digits"); return }
        let phone = try #require(try await answer.check())
        // Both show the same six digits, and nothing has been handed over yet.
        #expect(try await link.check() == .compare(phone.digits))
        #expect(phone.digits.filter(\.isNumber).count == 6)
        #expect(try await mac.items.get(LinkSecrets.packageName(link.code)) == nil)

        try await w.phone.approve(phone)
        try await mac.finish(link)
        #expect(mac.me.fingerprint == w.phone.me.fingerprint && mac.me.address == w.phone.me.address && mac.me.mailbox == w.phone.me.mailbox)
        #expect(try mac.identities.load()?.privateKey.data == w.phone.me.privateKey.data)
        #expect(try mac.contact(w.friend).verification == .verified)
        #expect(try mac.texts(chat) == ["Καλημέρα", "Γεια!"])
        #expect(try mac.store.messages(in: chat).map(\.outgoing) == [true, false])
        // Both list the same two devices, and iCloud keeps nothing of the exchange.
        #expect(try mac.sync.devices() == w.phone.sync.devices() && mac.sync.devices().count == 2)
        #expect(try mac.sync.thisDevice() != w.phone.sync.thisDevice())
        #expect(try await mac.items.get(LinkSecrets.packageName(link.code)) == nil)
        #expect(try await mac.items.get(LinkSecrets.helloName(link.code)) == nil)
    }

    @Test func iCloudSeesNothingReadable() async throws {
        let w = try World(), mac = try w.device(), link = try await mac.newLink()
        try await w.phone.approve(w.phone.scan(link))
        let sealed = try #require(try await mac.items.get(LinkSecrets.packageName(link.code)))
        for secret in [w.phone.me.privateKey.data, Data("Νίκος".utf8), Data(w.friend.me.address.rawValue.utf8), Data("privateKey".utf8)] {
            #expect(sealed.range(of: secret) == nil)
        }
        // Someone who photographed the QR code and can read iCloud still lacks both private halves.
        #expect(!link.code.text.contains(w.phone.user))
    }

    @Test func wrongDigitsSendNothing() async throws {
        let w = try World(), mac = try w.device(), link = try await mac.newLink()
        let phone = try await w.phone.scan(link)
        guard case .compare(let shown) = try await link.check() else { Issue.record("no digits"); return }
        let wrong = shown == "000 000" ? "000 001" : "000 000"
        await #expect(throws: LinkError.interrupted) { try await w.phone.approve(phone, digits: wrong) }
        #expect(try await mac.items.get(LinkSecrets.packageName(link.code)) == nil)
        #expect(try w.phone.sync.devices().isEmpty)
        await #expect(throws: LinkError.interrupted) { _ = try await link.check() }
        #expect(try mac.identities.load() == nil)
    }

    /// Somebody replaces the QR code with their own, or answers it first: the digits then differ.
    @Test func aSwappedKeyChangesTheDigits() async throws {
        let w = try World(), mac = try w.device(), link = try await mac.newLink()
        let attacker = try await w.device().newLink()
        let fake = LinkCode(id: link.code.id, publicKey: attacker.code.publicKey, commitment: link.code.commitment, created: link.code.created,
                            accountTag: link.code.accountTag, device: .computer, deviceName: link.code.deviceName)
        let answer = try await w.phone.answer(fake.text)
        _ = try await link.check()
        let phone = try #require(try await answer.check())
        guard case .compare(let shown) = try await link.check() else { Issue.record("no digits"); return }
        #expect(shown != phone.digits)
        // Even if approved by mistake, the real new device refuses what wasn't sealed for it.
        try await w.phone.approve(phone)
        await #expect(throws: LinkError.damaged) { _ = try await link.check() }
    }

    @Test func aSecondAnswerStopsTheLink() async throws {
        let w = try World(), mac = try w.device(), link = try await mac.newLink()
        _ = try await w.phone.scan(link)
        guard case .compare = try await link.check() else { Issue.record("no digits"); return }
        let other = try await w.device().newLink()
        try await mac.items.put(JSONEncoder().encode(["publicKey": other.code.publicKey.base64EncodedString()])
            .replacingVersion(), name: LinkSecrets.helloName(link.code))
        await #expect(throws: LinkError.interrupted) { _ = try await link.check() }
    }

    @Test func aReplayedCodeIsRefused() async throws {
        let w = try World(), mac = try w.device(), link = try await mac.newLink()
        let text = link.code.text
        let first = try await w.phone.scan(link)
        // While in progress, on this phone and on another device of the same person.
        await #expect(throws: LinkError.alreadyUsed) { _ = try await w.phone.answer(text) }
        let other = try w.device()
        await #expect(throws: LinkError.alreadyUsed) { _ = try await other.answer(text) }
        try await w.phone.approve(first)
        try await mac.finish(link)
        // And afterwards, when iCloud holds nothing any more.
        await #expect(throws: LinkError.alreadyUsed) { _ = try await w.phone.answer(text) }
        await #expect(throws: LinkError.interrupted) { _ = try await link.check() }
        // A cancelled code can't be used again either.
        let second = try await mac.newLink()
        try await w.phone.answer(second.code.text).cancel()
        await #expect(throws: LinkError.alreadyUsed) { _ = try await w.phone.answer(second.code.text) }
    }

    @Test func expiredAndFutureCodesAreRefused() async throws {
        let w = try World(), mac = try w.device(), link = try await mac.newLink()
        w.clock.advance(-LinkCode.clockTolerance - 1)
        await #expect(throws: LinkError.expired) { _ = try await w.phone.scan(link) }
        w.clock.advance(LinkCode.clockTolerance + LinkCode.lifetime + 2)
        await #expect(throws: LinkError.expired) { _ = try await w.phone.scan(link) }
        await #expect(throws: LinkError.expired) { _ = try await link.check() }
        // Approving late is refused too.
        let late = try await mac.newLink(), phone = try await w.phone.scan(late)
        w.clock.advance(LinkCode.lifetime + 1)
        await #expect(throws: LinkError.expired) { try await w.phone.approve(phone) }
        #expect(try await mac.items.get(LinkSecrets.packageName(late.code)) == nil)
    }

    @Test func anotherAppleIDIsNamedAsTheReason() async throws {
        let w = try World(), mac = try w.device(user: "_cccc3333"), link = try await mac.newLink()
        await #expect(throws: LinkError.differentAccount) { _ = try await w.phone.scan(link) }
        #expect(try await mac.items.get(LinkSecrets.helloName(link.code)) == nil)
    }

    @Test func otherCodesAreRefused() async throws {
        let w = try World()
        let contactCode = try ContactCodec.code(for: w.friend.me)
        await #expect(throws: LinkError.notALinkCode) { _ = try await w.phone.answer(contactCode) }
        await #expect(throws: LinkError.unsupportedVersion) { _ = try await w.phone.answer("LINK:ABC.") }
        await #expect(throws: LinkError.damaged) { _ = try await w.phone.answer("LINK:!!!.") }
    }
}

private extension Data {
    /// Adds `"v": 1` to a small JSON object.
    func replacingVersion() -> Data { Data(#"{"v":1,"#.utf8) + dropFirst() }
}

/// What the six digits rest on, and links that stop halfway.
@Suite struct LinkSafetyTests {
    /// Without the number, someone between the devices could try keys until the digits match.
    @Test func theDigitsCantBeKnownBeforeTheAnswerIsFixed() async throws {
        let w = try World(), mac = try w.device(), link = try await mac.newLink()
        let name = LinkSecrets.numberName(link.code)
        #expect(try await link.check() == .waiting)
        #expect(try await mac.items.get(name) == nil)
        _ = try await w.phone.answer(link.code.text)
        #expect(try await mac.items.get(name) == nil)
        _ = try await link.check()
        let number = try #require(try await mac.items.get(name))
        #expect(LinkSecrets.commitment(to: number) == link.code.commitment)
        // From here on another answer stops the link instead of changing the digits.
        let other = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        try await mac.items.put(Data(#"{"v":1,"publicKey":"\#(other.base64EncodedString())"}"#.utf8), name: LinkSecrets.helloName(link.code))
        await #expect(throws: LinkError.interrupted) { _ = try await link.check() }
    }

    @Test func aSwappedNumberIsRefused() async throws {
        let w = try World(), mac = try w.device(), link = try await mac.newLink()
        let answer = try await w.phone.answer(link.code.text)
        _ = try await link.check()
        try await mac.items.put(Data(repeating: 7, count: 32), name: LinkSecrets.numberName(link.code))
        await #expect(throws: LinkError.damaged) { _ = try await answer.check() }
        await #expect(throws: LinkError.interrupted) { _ = try await link.check() }
    }

    @Test func aSilentNewDeviceEndsTheWait() async throws {
        let w = try World(), link = try await w.device().newLink()
        let answer = try await w.phone.answer(link.code.text)
        await #expect(throws: LinkError.noAnswer) { _ = try await answer.wait(every: .milliseconds(1), limit: 3) }
        #expect(try await w.phone.items.get(LinkSecrets.helloName(link.code)) == nil)
    }

    /// The save reaches iCloud but the phone hears of a failure, and the new device was quick.
    @Test func aKeySentWhileThePhoneShowsAnErrorIsTakenBack() async throws {
        let w = try World(), mac = try w.device(), link = try await mac.newLink()
        let phone = try await w.phone.answer(link.code.text)
        _ = try await link.check()
        let flaky = FlakyStore(inner: w.phone.items) { [mac] in
            if case .received(let package) = try await link.check() {
                try mac.start(as: package.install(as: link.device, identities: mac.identities, contacts: mac.contacts, conversations: mac.store, store: mac.sync))
            }
        }
        let scanned = try #require(try await phone.over(flaky).check())
        await #expect(throws: LinkError.notSent) { try await w.phone.approve(scanned) }
        #expect(try await w.phone.items.get(LinkSecrets.packageName(link.code)) == nil)
        #expect(try mac.identities.load() != nil)
        // The phone lists it as removed, so the new device erases itself at its next sync.
        #expect(try w.phone.sync.devices().filter { !$0.isRemoved }.count == 1)
        try await w.phone.step()
        #expect(try await mac.step().unlinked)
    }

    /// The person went back on the new device, and approved on the phone all the same.
    @Test func nothingIsSentToADeviceThatGaveUp() async throws {
        let w = try World(), mac = try w.device(), link = try await mac.newLink()
        let phone = try await w.phone.scan(link)
        await link.cancel()
        await #expect(throws: LinkError.interrupted) { try await w.phone.approve(phone) }
        #expect(try await w.phone.items.get(LinkSecrets.packageName(link.code)) == nil)
        #expect(try w.phone.sync.devices().isEmpty)
    }

    @Test func thePhoneKnowsWhenTheNewDeviceIsReady() async throws {
        let w = try World(), mac = try w.device(), link = try await mac.newLink()
        let phone = try await w.phone.scan(link)
        try await w.phone.approve(phone)
        #expect(try await !w.phone.engine.hasStarted(phone.device))
        try await mac.finish(link)
        try await mac.step()
        #expect(try await w.phone.engine.hasStarted(phone.device))
    }

    /// Messages give way to contacts; contacts that don't fit are named as the reason.
    @Test func largeAddressBooks() async throws {
        let w = try World(), chat = try w.phone.chat(w.friend)
        for n in 0..<60 { try await w.phone.messenger.send(text: "\(n) " + String(repeating: "x", count: 9000), in: chat) }
        func fill(_ count: Int) throws {
            for n in 0..<count {
                try w.phone.contacts.merge(Contact(displayName: "x\(n)", address: .newProfile(), keys: [
                    ContactKey(fingerprint: UUID().uuidString, publicKey: Data(count: 1), source: .receivedOtherwise, firstSeen: w.clock.now)]), changed: 1)
            }
            try w.phone.contacts.fillWithRandomKeys()
        }
        try fill(30)
        let mac = try await w.linked()
        let count = try mac.texts(chat).count
        #expect(try mac.contacts.all().count == 31 && count > 0 && count < 60)
        try fill(30)
        let link = try await w.device().newLink(), phone = try await w.phone.scan(link)
        await #expect(throws: LinkError.tooLarge) { try await w.phone.approve(phone) }
        #expect(try w.phone.sync.devices().count == 2)
    }

    @Test func aHalfInstalledLinkIsRecognised() async throws {
        let w = try World(), mac = try w.device(), link = try await mac.newLink()
        try await w.phone.approve(w.phone.scan(link))
        guard case .received(let package) = try await link.check() else { Issue.record("no package"); return }
        // The database fails after the key has been stored.
        try mac.breakConversations()
        #expect(throws: (any Error).self) {
            try package.install(as: link.device, identities: mac.identities, contacts: mac.contacts, conversations: mac.store, store: mac.sync)
        }
        #expect(try mac.identities.load() != nil && mac.sync.isInstalling())
        // A finished one isn't.
        let other = try await w.linked()
        #expect(try !other.sync.isInstalling())
    }
}

/// The first save of a package arrives, `then` runs, and the caller sees an error.
private struct FlakyStore: PrivateStore {
    let inner: MockPrivateStore
    let then: @Sendable () async throws -> Void
    func accountID() async throws -> String { try await inner.accountID() }
    func get(_ name: String) async throws -> Data? { try await inner.get(name) }
    func put(_ data: Data, name: String) async throws {
        try await inner.put(data, name: name)
        if name.hasSuffix("-package") { try await then(); throw MockCloud.Failure.offline }
    }
    func delete(_ name: String) async throws { try await inner.delete(name) }
}

@Suite struct InStepTests {
    @Test func messagesReachEveryDevice() async throws {
        let w = try World(), mac = try await w.linked(), chat = try w.phone.chat(w.friend)
        // Sent on the phone, readable on the Mac, and the other way round.
        try await w.phone.messenger.send(text: "από το κινητό", in: chat)
        #expect(try await mac.receive().fromOwnDevices == 1)
        clockStep(w)
        try await mac.messenger.send(text: "from the Mac", in: mac.chat(w.friend))
        #expect(try await w.phone.receive().fromOwnDevices == 1)
        #expect(try await w.friend.receive().received == 2)
        #expect(try w.phone.texts(chat) == ["από το κινητό", "from the Mac"])
        #expect(try mac.texts(chat) == w.phone.texts(chat) && w.friend.texts(chat) == w.phone.texts(chat))
        #expect(try mac.store.messages(in: chat).allSatisfy(\.outgoing))
        // The reply reaches both, and there is still one shared zone.
        try await w.friend.messenger.send(text: "και στα δύο", in: chat)
        #expect(try await w.phone.receive().received == 1)
        #expect(try await mac.receive().received == 1)
        #expect(await w.cloud.zones[w.phone.user]?.count == 1)
        // Nothing comes back a second time.
        #expect(try await mac.receive() == ReceiveReport())
    }

    private func clockStep(_ w: World) { w.clock.advance(1) }

    @Test func photosReachEveryDevice() async throws {
        let w = try World(), chat = try w.phone.chat(w.friend)
        let photo = Data((0..<50_000).map { UInt8($0 % 251) })
        try await w.phone.messenger.send(attachment: OutgoingAttachment(data: photo, name: "sea.jpg", mime: "image/jpeg", source: .photos), in: chat)
        let mac = try await w.linked()
        // The history has the message but not the file; the original then fills it in.
        let id = try mac.store.messages(in: chat)[0].id
        #expect(try mac.store.attachmentData(of: id) == nil)
        try await mac.receive()
        #expect(try mac.store.attachmentData(of: id) == photo)
        #expect(try mac.store.messages(in: chat).count == 1)
    }

    @Test func readState() async throws {
        let w = try World(), mac = try await w.linked()
        try await w.friend.messenger.send(text: "νέα;", in: w.friend.chat(w.phone))
        try await w.phone.receive(); try await mac.receive()
        let chat = try w.phone.chat(w.friend)
        #expect(try w.phone.store.conversation(chat)?.unread == 1)
        #expect(try mac.store.conversation(chat)?.unread == 1)
        try mac.store.markRead(chat)
        try await w.settle(mac, w.phone)
        #expect(try w.phone.store.conversation(chat)?.unread == 0)
    }

    /// Counters are chosen by senders, and two people can use the same one at the same time.
    @Test func aMessageWithACounterAlreadyReadIsStillUnread() async throws {
        let w = try World(), mac = try await w.linked(), chat = try w.phone.chat(w.friend)
        try await w.friend.messenger.send(text: "zero", in: w.friend.chat(w.phone))
        try await w.friend.send("one", counter: 50, in: chat, to: w.phone)
        try await w.phone.receive(); try await mac.receive()
        try w.phone.store.markRead(chat)
        try await w.settle(w.phone, mac)
        #expect(try mac.store.conversation(chat)?.unread == 0)
        for counter: UInt64 in [50, 3] { try await w.friend.send("late", counter: counter, in: chat, to: w.phone) }
        try await w.phone.receive(); try await mac.receive()
        try await w.settle(w.phone, mac)
        #expect(try w.phone.store.conversation(chat)?.unread == 2 && mac.store.conversation(chat)?.unread == 2)
    }

    @Test func readBeforeItArrives() async throws {
        let w = try World(), mac = try await w.linked(), chat = try w.phone.chat(w.friend)
        try await w.friend.messenger.send(text: "νέα;", in: w.friend.chat(w.phone))
        try await w.phone.receive()
        try w.phone.store.markRead(chat)
        try await w.settle(w.phone, mac)
        try await mac.receive()
        #expect(try mac.texts(chat) == ["νέα;"] && mac.store.conversation(chat)?.unread == 0)
    }

    /// Deleted on the phone, then a group brings them back: the Mac's copy of the deletion must
    /// not remove them again.
    /// What was too old to be handed over isn't new when it arrives from iCloud.
    @Test func olderMessagesArriveAsRead() async throws {
        let w = try World(), chat = try w.phone.chat(w.friend), start = w.clock.now
        try w.phone.store.setReadBefore(start)
        for (n, sent) in [start - 1, start + 1, nil].enumerated() {
            try w.phone.store.insert(ChatMessage(id: UUID(), conversation: chat, sender: w.friend.me.address, outgoing: false, lamport: UInt64(n + 1),
                                                 sentAt: start - 100, pgp: true, content: .text("\(n)")), sent: sent, now: w.clock.now)
        }
        #expect(try w.phone.store.conversation(chat)?.unread == 2)
    }

    /// A new device downloads everything again: one failed download mustn't cost a file.
    @Test func aLostConnectionSetsNothingAside() async throws {
        let w = try World(), chat = try w.friend.chat(w.phone)
        try await w.friend.messenger.send(attachment: OutgoingAttachment(data: Data("photo".utf8), name: "a.jpg", mime: "image/jpeg", source: .photos), in: chat)
        try await w.phone.receive()   // joins
        let mac = try await w.linked()
        await w.cloud.setRecordsFail(true)
        let failed = try await mac.receive()
        #expect(failed.rejected == 0 && failed.waiting == 1)
        await w.cloud.setRecordsFail(false)
        try await mac.receive()
        let message = try #require(try mac.store.messages(in: chat).first)
        #expect(try mac.store.attachmentData(of: message.id) == Data("photo".utf8))
    }

    /// Our own messages stay in iCloud after the contact is deleted. A new device leaves them there.
    @Test func aDeletedChatDoesntComeBack() async throws {
        let w = try World(), chat = try w.phone.chat(w.friend)
        try await w.phone.messenger.send(text: "one", in: chat)
        try w.phone.store.delete(chat)
        try w.phone.contacts.delete(w.phone.contact(w.friend).id)
        let mac = try await w.linked()
        #expect(try await mac.receive().waiting == 1)
        #expect(try mac.store.conversations().isEmpty)
    }

    @Test func someoneReintroducedByAGroupStays() async throws {
        let w = try World(), rena = try w.device(user: "_dddd4444")
        try rena.create("Rena"); try rena.add(w.phone); try w.phone.add(rena); try w.friend.add(rena); try rena.add(w.friend)
        let mac = try await w.linked()
        w.clock.advance(10)
        try w.phone.contacts.delete(w.phone.contact(rena).id, now: w.clock.now)
        try await w.settle(w.phone, mac)
        #expect(try mac.contacts.all().count == 1)
        let group = try w.friend.messenger.createGroup(title: "Τρεις", members: [w.friend.contact(w.phone), w.friend.contact(rena)])
        try await w.friend.messenger.send(text: "όλοι μαζί", in: group.id)
        try await w.phone.receive()
        try await w.settle(w.phone, mac)
        #expect(try w.phone.contacts.all().count == 2 && mac.contacts.all().count == 2)
    }

    /// However much one contact puts into our contacts, removing a device still works.
    @Test func removingADeviceFitsWhateverContactsDo() async throws {
        let w = try World(), mac = try await w.linked()
        let large = (0..<80).map { n in
            Contact(displayName: "x\(n)", address: .newProfile(), keys: [ContactKey(fingerprint: UUID().uuidString, publicKey: Data(count: ContactRules.maxKeyBytes),
                                                                                    source: .receivedOtherwise, firstSeen: w.clock.now)])
        }
        // As a contact would do it, with groups full of invented members.
        for contact in large { try w.phone.contacts.merge(contact, changed: 1) }
        // Encryption compresses zeros; make the state itself count.
        try w.phone.contacts.fillWithRandomKeys()
        #expect(try await w.phone.step().tooLarge)
        try await w.phone.engine.unlink(mac.sync.thisDevice())
        #expect(try await mac.step().unlinked)
    }

    @Test func blocksNamesAdditionsAndDeletions() async throws {
        let w = try World(), mac = try await w.linked()
        try w.phone.contacts.setBlocked(w.phone.contact(w.friend).id, true, now: w.clock.now)
        try await w.settle(w.phone, mac)
        #expect(try mac.contact(w.friend).isBlocked)
        w.clock.advance(10)
        try mac.contacts.setBlocked(mac.contact(w.friend).id, false, now: w.clock.now)
        try mac.contacts.rename(mac.contact(w.friend).id, to: "Nikos K.", now: w.clock.now)
        let rena = try w.device(user: "_dddd4444")
        try rena.create("Rena"); try mac.add(rena)
        try await w.settle(mac, w.phone)
        #expect(try !w.phone.contact(w.friend).isBlocked && w.phone.contact(w.friend).displayName == "Nikos K.")
        #expect(try w.phone.contact(rena).verification == .verified)
        w.clock.advance(10)
        try w.phone.contacts.delete(w.phone.contact(rena).id, now: w.clock.now)
        try await w.settle(w.phone, mac)
        #expect(try mac.contacts.all().map(\.displayName) == ["Nikos K."])
        // It doesn't come back from the other device's older copy, and can be added again.
        try await w.settle(mac, w.phone)
        #expect(try w.phone.contacts.all().count == 1)
        try w.phone.add(rena)
        try await w.settle(w.phone, mac)
        #expect(try mac.contacts.all().count == 2)
    }

    @Test func bothOrdersGiveTheSameResult() async throws {
        let w = try World(), mac = try await w.linked()
        w.clock.advance(5)
        // The same second on both devices.
        try w.phone.contacts.rename(w.phone.contact(w.friend).id, to: "A", now: w.clock.now)
        try mac.contacts.rename(mac.contact(w.friend).id, to: "B", now: w.clock.now)
        try await w.settle(w.phone, mac)
        #expect(try w.phone.contact(w.friend).displayName == mac.contact(w.friend).displayName)
    }

    @Test func aLoneDeviceWritesNothing() async throws {
        let w = try World()
        try await w.phone.step()
        #expect(await w.cloud.privateItems.isEmpty)
    }

    @Test func aDamagedOrMovedStateIsIgnored() async throws {
        let w = try World(), mac = try await w.linked()
        try await w.settle(w.phone, mac)
        let phoneItem = w.phone.engine.itemName(try w.phone.sync.thisDevice())
        let macItem = mac.engine.itemName(try mac.sync.thisDevice())
        let before = try mac.contacts.all()
        await w.cloud.setItem(Data("junk".utf8), name: phoneItem, user: mac.user)
        #expect(try await mac.step() == SyncReport())
        // The Mac's own state under the phone's name.
        await w.cloud.setItem(await w.cloud.item(macItem, user: mac.user), name: phoneItem, user: mac.user)
        #expect(try await mac.step() == SyncReport())
        #expect(try mac.contacts.all() == before)
    }
}

@Suite struct UnlinkTests {
    @Test func unlinkingErasesOnTheOtherSide() async throws {
        let w = try World(), mac = try await w.linked()
        try await w.settle(w.phone, mac)
        try await w.phone.engine.unlink(mac.sync.thisDevice())
        #expect(try await mac.step().unlinked)
        // It stays removed even if the Mac still writes.
        try await w.phone.step()
        #expect(try w.phone.sync.devices().filter { !$0.isRemoved }.count == 1)
    }

    @Test func changingTheKeyLocksOutTheLostDevice() async throws {
        let w = try World(), lost = try await w.linked(), chat = try w.phone.chat(w.friend)
        try await w.phone.messenger.send(text: "before", in: chat)
        try await w.friend.receive(); try await lost.receive()

        // The person loses the Mac: it is cut off and never syncs again.
        let old = w.phone.me!
        try w.phone.sync.add(w.phone.engine.removalOfOthers())
        await w.phone.engine.stop()
        let new = try w.phone.identities.rotateKey(of: old)
        #expect(new.fingerprint != old.fingerprint && new.address == old.address && new.mailbox == old.mailbox)
        try w.phone.start(as: new)
        try w.phone.sync.reset()
        try w.phone.sync.queueAnnouncements(w.phone.messenger.keyChangeAudience(), signer: old.fingerprint.hex)
        await w.phone.messenger.deliverAnnouncements(from: w.phone.sync, previousKeys: try w.phone.identities.previousKeys())
        #expect(try w.phone.sync.announcements().isEmpty)
        try await w.phone.step()
        #expect(try w.phone.sync.removals().isEmpty && w.phone.sync.devices().isEmpty)

        // The friend takes the new key, with a warning until the code is scanned again.
        #expect(try await w.friend.receive().keysChanged == 1)
        let contact = try w.friend.contact(w.phone)
        #expect(contact.currentKey.fingerprint == new.fingerprint.hex && contact.verification != .verified && contact.keyChangedAt != nil)

        // New messages in both directions: readable by both, not by the lost device, which still has
        // the old key and full access to iCloud.
        w.clock.advance(1)
        try await w.phone.messenger.send(text: "secret one", in: chat)
        try await w.friend.receive()
        try await w.friend.messenger.send(text: "secret two", in: chat)
        try await w.phone.receive()
        #expect(try w.phone.texts(chat) == ["before", "secret one", "secret two"] && w.friend.texts(chat) == w.phone.texts(chat))
        try await lost.receive()
        #expect(try lost.texts(chat) == ["before"])

        // And what it writes with the old key is refused by both.
        w.clock.advance(1)
        try await lost.messenger.send(text: "forged", in: chat)
        try await w.friend.receive(); try await w.phone.receive()
        #expect(try !w.friend.texts(chat).contains("forged") && !w.phone.texts(chat).contains("forged"))
    }

    @Test func theOldDevicesAreToldEvenIfICloudWasUnreachable() async throws {
        let w = try World(), mac = try await w.linked()
        try await w.settle(w.phone, mac)
        let notice = try #require(try w.phone.engine.removalOfOthers())
        try w.phone.sync.add(notice)
        // Not before the key has changed.
        try await w.phone.step()
        #expect(try w.phone.sync.removals() == [notice])
        #expect(try await !mac.step().unlinked)
        try w.phone.start(as: w.phone.identities.rotateKey(of: w.phone.me))
        try w.phone.sync.reset()
        await w.cloud.setOffline(true)
        await #expect(throws: (any Error).self) { try await w.phone.step() }
        #expect(try w.phone.sync.removals() == [notice])
        await w.cloud.setOffline(false)
        try await w.phone.step()
        #expect(try w.phone.sync.removals().isEmpty)
        #expect(try await mac.step().unlinked)
    }

    /// The device that was lost knows only the phone. Another device removes it, or the phone itself
    /// is removed before the lost one comes back.
    @Test func aRemovedDeviceIsToldWhoeverRemovedIt() async throws {
        let w = try World(), lost = try await w.linked(), mac = try await w.linked()
        try await w.phone.step(); try await mac.step()
        try await w.phone.engine.unlink(lost.sync.thisDevice())
        try await mac.step()
        try await mac.engine.unlink(w.phone.sync.thisDevice())
        #expect(try await w.phone.step().unlinked)
        #expect(try await lost.step().unlinked)

        let v = try World(), old = try await v.linked(), other = try await v.linked()
        try await v.phone.step()
        try other.sync.add(other.engine.removalOfOthers())
        try other.start(as: other.identities.rotateKey(of: other.me))
        try other.sync.reset()
        try await other.step()
        #expect(try await old.step().unlinked)
        #expect(try await v.phone.step().unlinked)
    }

    @Test func aSecondKeyChangeKeepsTheFirstRequest() async throws {
        let w = try World(), lost = try await w.linked()
        await w.cloud.setOffline(true)
        for _ in 0..<2 {
            try w.phone.sync.add(w.phone.engine.removalOfOthers())
            try w.phone.start(as: w.phone.identities.rotateKey(of: w.phone.me))
            try w.phone.sync.reset()
        }
        await w.cloud.setOffline(false)
        try await w.phone.step()
        #expect(try await lost.step().unlinked)
    }

    @Test func aKeyChangeCutShortIsFinishedAtLaunch() async throws {
        let w = try World()
        _ = try await w.linked()
        let old = w.phone.me!
        try w.phone.sync.add(w.phone.engine.removalOfOthers())
        try w.phone.sync.beginKeyChange(from: old.fingerprint.hex)
        // Stopped before the key was replaced: nothing has changed.
        try w.phone.sync.finishKeyChange(current: old.fingerprint.hex)
        #expect(try w.phone.sync.devices().count == 2)
        try w.phone.sync.beginKeyChange(from: old.fingerprint.hex)
        let new = try w.phone.identities.rotateKey(of: old)
        // Stopped after it: the old devices go, and the request to them stays.
        try w.phone.sync.finishKeyChange(current: new.fingerprint.hex)
        #expect(try w.phone.sync.devices().isEmpty && w.phone.sync.removals().count == 1)
    }

    /// The app was deleted on the Mac and installed again, and its key was still in the Keychain.
    @Test func aReinstalledDeviceIsTheSameDevice() async throws {
        let w = try World(), mac = try await w.linked()
        try await w.settle(w.phone, mac)
        func reinstalled() throws -> Device {
            let new = try w.device()
            _ = try KeyBackup.restore(KeyBackupContents(identity: mac.me, contacts: [], now: w.clock.now), identities: new.identities, contacts: new.contacts)
            try new.start(as: #require(try new.identities.load()))
            try new.sync.resume(as: mac.sync.thisDevice())
            return new
        }
        let again = try reinstalled()
        #expect(try await !again.step().unlinked)
        #expect(try again.sync.devices().count == 2 && again.contact(w.friend).displayName == "Νίκος")
        try await w.phone.engine.unlink(mac.sync.thisDevice())
        #expect(try await again.step().unlinked)
        // Unlinked while the app was gone.
        #expect(try await reinstalled().step().unlinked)
    }

    @Test func aHaltedEngineWritesNothing() async throws {
        let w = try World(), mac = try await w.linked()
        try await w.settle(w.phone, mac)
        try w.phone.contacts.rename(w.phone.contact(w.friend).id, to: "later", now: w.clock.now + 60)
        await w.phone.engine.stop()
        await #expect(throws: CancellationError.self) { try await w.phone.engine.push() }
        try await mac.step()
        #expect(try mac.contact(w.friend).displayName == "Νίκος")
    }

    /// The friend changes key while we are away; CloudKit then hands everything over newest first.
    @Test func messagesFromBeforeAKeyChangeAreKept() async throws {
        let w = try World(), chat = try w.friend.chat(w.phone)
        try await w.friend.messenger.send(text: "first", in: chat)
        try await w.phone.receive()
        w.clock.advance(1)
        try await w.friend.messenger.send(text: "with the old key", in: chat)
        w.clock.advance(1)
        let stolen = w.friend.me!, thief = w.friend.messenger!
        try await w.friend.changeKey()
        w.clock.advance(1)
        try await w.friend.messenger.send(text: "with the new key", in: chat)
        await w.cloud.shuffle()
        try await w.phone.receive()
        #expect(try w.phone.texts(chat) == ["first", "with the old key", "with the new key"])
        #expect(try w.phone.contact(w.friend).currentKey.fingerprint == w.friend.me.fingerprint.hex)
        // Whoever has the old key can't add anything any more, whatever date they write in it.
        w.clock.advance(1)
        try await thief.send(text: "forged", in: chat)
        let records = await w.cloud.zones[w.friend.user]?.values.first?.records
        let old = try #require(records?.keys.sorted().first)
        try await w.friend.overwrite(old, signedBy: stolen, in: chat, to: w.phone)
        try await w.phone.receive()
        #expect(try !w.phone.texts(chat).contains("forged"))
    }

    /// Invited with the old key, seen only after the new one.
    @Test func anInvitationFromBeforeAKeyChangeStillWorks() async throws {
        let w = try World(), rena = try w.device(user: "_dddd4444")
        try rena.create("Rena"); try rena.add(w.friend); try w.friend.add(rena); try rena.add(w.phone); try w.phone.add(rena)
        let direct = try w.friend.chat(w.phone)
        try await w.friend.messenger.send(text: "hi", in: direct)
        try await w.phone.receive()
        let group = try w.friend.messenger.createGroup(title: "Τρεις", members: [w.friend.contact(w.phone), w.friend.contact(rena)])
        try await w.friend.messenger.send(text: "in the group", in: group.id)
        // The phone learns the new key by scanning, before it fetches the invitation.
        w.clock.advance(1)
        try await w.friend.changeKey(announce: false)
        try w.phone.add(w.friend)
        try await w.phone.receive()
        #expect(try w.phone.texts(group.id) == ["in the group"])
    }

    @Test func messagesSealedForTheOldKeyStillOpen() async throws {
        let w = try World(), chat = try w.friend.chat(w.phone)
        // Sent before the friend hears of the change.
        try await w.friend.messenger.send(text: "crossed", in: chat)
        try w.phone.start(as: w.phone.identities.rotateKey(of: w.phone.me))
        #expect(try await w.phone.receive().received == 1)
        #expect(try w.phone.texts(chat) == ["crossed"])
    }

    @Test func aKeyChangeSignedByAnyoneElseIsRefused() async throws {
        let w = try World(), stranger = try w.device(user: "_eeee5555")
        try stranger.create("X")
        let chat = try w.phone.chat(w.friend)
        let before = try w.friend.contact(w.phone)
        // Right sender address, wrong signature.
        try await w.phone.messenger.announceKey(replacing: stranger.me.privateKey, in: chat)
        try await w.friend.receive()
        #expect(try w.friend.contact(w.phone) == before)
    }
}

@Suite struct ProfileTests {
    /// Two profiles on one phone and one Apple ID, writing to the same contact.
    private func twoProfiles() async throws -> (World, work: Device, friend: Device) {
        let w = try World()
        let work = try w.device()
        try work.create("M. K.", address: .newProfile())
        try work.start(as: work.me, skipping: [w.phone])
        try w.phone.start(as: w.phone.me, skipping: [work])
        try work.add(w.friend); try w.friend.add(work)
        return (w, work, w.friend)
    }

    @Test func eachProfileHasItsOwnChats() async throws {
        let (w, work, friend) = try await twoProfiles()
        let home = try w.phone.chat(friend), office = try work.chat(friend)
        #expect(home != office)
        try await w.phone.messenger.send(text: "from home", in: home)
        try await work.messenger.send(text: "from work", in: office)
        #expect(try await friend.receive().received == 2)
        try await friend.messenger.send(text: "to home", in: home)
        try await friend.messenger.send(text: "to work", in: office)
        #expect(try await w.phone.receive().received == 1)
        #expect(try await work.receive().received == 1)
        #expect(try w.phone.texts(home) == ["from home", "to home"] && work.texts(office) == ["from work", "to work"])
        #expect(try w.phone.store.conversations().count == 1 && work.store.conversations().count == 1)
    }

    @Test func theFriendCanWriteFirst() async throws {
        let (w, work, friend) = try await twoProfiles()
        let office = try friend.chat(work)
        try await friend.messenger.send(text: "γεια", in: office)
        try await w.phone.receive()
        #expect(try await work.receive().received == 1)
        #expect(try work.texts(office) == ["γεια"] && w.phone.store.conversations().isEmpty)
    }

    /// Everything that reaches a contact from one profile, in plaintext and on the wire, holds
    /// nothing that belongs to the other.
    @Test func nothingWeSendLinksTwoProfiles() async throws {
        let (w, work, friend) = try await twoProfiles()
        try await w.phone.messenger.send(text: "a", in: w.phone.chat(friend))
        try await work.messenger.send(text: "b", in: work.chat(friend))
        try await friend.receive()

        func marks(_ d: Device) throws -> [String] {
            [d.me.address.rawValue, String(d.me.address.value), d.me.mailbox.hex, d.me.fingerprint.hex, d.me.displayName]
        }
        let (home, office) = (try marks(w.phone), try marks(work))
        #expect(Set(home).isDisjoint(with: office))
        // The contact code of a further profile names neither the iCloud user nor the other profile.
        let code = try ContactCodec.read(ContactCodec.code(for: work.me), source: .scannedInPerson)
        for mark in home {
            #expect(!code.address.rawValue.contains(mark) && !code.displayName.contains(mark) && code.publicKey.range(of: Data(mark.utf8)) == nil)
        }
        // Zone names: different prefixes, and no part in common.
        let zones = try #require(await w.cloud.zones[w.phone.user]).keys.sorted()
        #expect(zones.count == 2 && zones[0].hasPrefix("c-") && zones[1].hasPrefix("p-"))
        #expect(zones[0].suffix(32) != zones[1].suffix(32))
        // What the friend decrypts from the second profile.
        for (zone, record) in await w.cloud.changes(user: friend.user, since: 0, wanted: { $0.name.hasPrefix("p-") }).0 {
            for mark in home { #expect(!zone.name.contains(mark) && !record.name.contains(mark)) }
            guard let data = record.bytes["envelope"], let envelope = try? Envelope.decode(data) else { continue }
            let plain = try SealedCrypto.decrypt(envelope.body, with: friend.me.privateKey, verifyingSender: work.me.publicKey)
            for mark in home { #expect(plain.range(of: Data(mark.utf8)) == nil && data.range(of: Data(mark.utf8)) == nil) }
        }
        // The key's user ID holds no name or address.
        #expect(try SealedCrypto.publicKey(of: work.me.privateKey).data.range(of: Data(w.phone.user.utf8)) == nil)
    }

    @Test func aOneTimeLinkWorksOnce() async throws {
        let (w, work, friend) = try await twoProfiles()
        try await friend.messenger.send(text: "for work", in: friend.chat(work))
        let links = await w.cloud.zones[friend.user]?.values.flatMap { $0.oneTime.keys } ?? []
        #expect(links.count == 1)
        try await work.receive()
        await #expect(throws: (any Error).self) { try await w.cloud.accept(#require(links.first), user: "_ffff9999") }
    }

    @Test func backupsAreSeparate() async throws {
        let (w, work, _) = try await twoProfiles()
        let store = ProfileKeyBackupStore(store: work.items, id: MailboxID.random().hex)
        #expect(try await ProfileKeyBackupStore.all(in: work.items).isEmpty)
        let sealed = try KeyBackup.seal(KeyBackupContents(identity: work.me, contacts: work.contacts.all(), now: w.clock.now), passphrase: "harbor velvet candle ripple")
        try await store.save(sealed); try await store.save(sealed)
        let found = try await ProfileKeyBackupStore.all(in: work.items)
        #expect(found.map(\.name) == [store.name])
        #expect(try await KeyBackup.open(#require(found[0].fetch()), passphrase: "harbor velvet candle ripple").address == work.me.address.rawValue)
        try await store.delete()
        #expect(try await ProfileKeyBackupStore.all(in: work.items).isEmpty)
    }
}

@Suite struct HostileMessageTests {
    /// 1.0.0 stopped at a counter above Int64.max; one contact could have done that to everyone.
    static let huge: [UInt64] = [.max, 1 << 63, 4_611_686_018_427_387_905, 1 << 40]

    @Test(arguments: huge)
    func hugeCountersCountAsTheNext(lamport: UInt64) async throws {
        let w = try World(), chat = try w.friend.chat(w.phone)
        try await w.friend.messenger.send(text: "hello", in: chat)
        try await w.phone.receive()
        let payload = Payload(id: UUID(), from: w.friend.me.address, conversation: chat, group: nil, lamport: lamport, sentAt: w.clock.now, content: .text("boom"))
        let envelope = try Envelope(id: payload.id, from: payload.from, mode: .pgp,
                                    body: SealedCrypto.encrypt(payload.encoded(), to: [w.phone.me.publicKey], signedBy: w.friend.me.privateKey)).encoded()
        let transport = try CloudKitTransport(database: MockCloudDatabase(cloud: w.cloud, user: w.friend.user), me: w.friend.me.address,
                                              mailbox: w.friend.me.mailbox, folder: w.friend.folder)
        try await transport.deliver(envelope, id: payload.id, conversation: chat, to: [w.phone.me.address])
        #expect(try await w.phone.receive().received == 1)
        #expect(try w.phone.texts(chat) == ["hello", "boom"] && w.phone.store.conversation(chat)?.lamport == 2)
        // The chat still works both ways.
        try await w.phone.messenger.send(text: "still here", in: chat)
        #expect(try await w.friend.receive().received == 1)
    }

    /// One member of a group pushes our counter up twice, before the others see it. They must still
    /// take what we send.
    @Test func nobodyCanSilenceUsInAGroup() async throws {
        let w = try World(), rena = try w.device(user: "_dddd4444")
        try rena.create("Rena"); try rena.add(w.friend); try w.friend.add(rena); try rena.add(w.phone); try w.phone.add(rena)
        let group = try w.friend.messenger.createGroup(title: "Τρεις", members: [w.friend.contact(w.phone), w.friend.contact(rena)]).id
        try await w.friend.messenger.send(text: "start", in: group)
        try await w.phone.receive(); try await rena.receive()
        for step: UInt64 in [1, 2] {
            // Readable by the phone alone: the others can't open it, so their counters stay behind.
            try await w.friend.send("jump", counter: step << 32, in: group, to: w.phone)
            try await w.phone.receive()
        }
        #expect((try #require(try w.phone.store.conversation(group))).lamport > 1 << 32)
        try await w.phone.messenger.send(text: "still heard", in: group)
        try await rena.receive()
        #expect(try rena.texts(group) == ["start", "still heard"])
    }

    /// A contact makes a zone named like our chat with somebody else, and invites us to it.
    @Test func aZoneNamedLikeAnotherChatIsNeverUsed() async throws {
        let w = try World(), mallory = try w.device(user: "_eeee5555")
        try mallory.create("M"); try mallory.add(w.phone); try w.phone.add(mallory)
        let target = try #require(ConversationID.direct(w.phone.me.address, w.friend.me.address))
        // A chat of theirs with us, so that the invitation is a genuine one, in a zone with the wrong name.
        let theirs = try mallory.chat(w.phone), name = CloudKitTransport.zoneName(for: target)
        let db = MockCloudDatabase(cloud: w.cloud, user: mallory.user)
        try await db.createZone(name)
        let (url, _) = try await db.share(zone: name, with: [w.phone.user], links: 0)
        let invitation = Invitation(from: mallory.me.address, conversation: theirs, link: url.absoluteString)
        try await db.savePublic(CloudRecord(type: "Invite", name: UUID().uuidString.lowercased(), strings: ["recipient": w.phone.me.mailbox.hex],
                                            bytes: ["envelope": SealedCrypto.encrypt(invitation.encoded(), to: [w.phone.me.publicKey], signedBy: mallory.me.privateKey)]))
        for conversation in [theirs, target] {
            let payload = Payload(id: UUID(), from: mallory.me.address, conversation: conversation, group: nil, lamport: 1, sentAt: w.clock.now, content: .text("x"))
            let envelope = try Envelope(id: payload.id, from: payload.from, mode: .pgp,
                                        body: SealedCrypto.encrypt(payload.encoded(), to: [w.phone.me.publicKey], signedBy: mallory.me.privateKey)).encoded()
            try await db.save(CloudRecord(type: "Envelope", name: payload.id.uuidString.lowercased(), bytes: ["envelope": envelope]), in: ZoneRef(name: name, owner: nil))
        }
        #expect(try await w.phone.receive().joined == 1)
        try await w.phone.messenger.send(text: "for Nikos", in: w.phone.chat(w.friend))
        #expect(try await w.friend.receive().received == 1)
        #expect(await w.cloud.zones[mallory.user]?[name]?.records.count == 2)
        // Our own chat with them isn't sent there either.
        try await w.phone.messenger.send(text: "for M", in: theirs)
        #expect(await w.cloud.zones[mallory.user]?[name]?.records.count == 2)
    }

    /// The history a phone hands over holds messages, not zones: those come along separately.
    @Test func aLinkedDeviceWritesWhereThePhoneDoes() async throws {
        let w = try World(), chat = try w.phone.chat(w.friend)
        try await w.phone.messenger.send(text: "before linking", in: chat)
        try await w.friend.receive()
        let mac = try await w.linked()
        try await mac.messenger.send(text: "from the Mac, first thing", in: chat)
        #expect(await w.cloud.zones[w.phone.user]?.count == 1)
        #expect(try await w.friend.receive().received == 1)
    }

    @Test func anOversizedKeyIsRefused() throws {
        let w = try World()
        let offer = OfferedKey(displayName: "x", address: .newProfile(), fingerprint: "ab", publicKey: Data(count: ContactRules.maxKeyBytes + 1), source: .receivedOtherwise)
        #expect(throws: KeyOfferError.keyTooLarge) { try w.phone.contacts.offer(offer, from: w.phone.me) }
        // The history stops growing too.
        let address = TransportAddress.newProfile()
        for n in 0..<20 {
            try w.phone.contacts.offer(OfferedKey(displayName: "y", address: address, fingerprint: "f\(n)", publicKey: Data([UInt8(n)]), source: .receivedOtherwise), from: w.phone.me)
        }
        let contact = try #require(try w.phone.contacts.all().first { $0.address == address })
        #expect(contact.keys.count == ContactRules.maxKeys && contact.currentKey.fingerprint == "f19")
    }

    @Test func aFileIsNeverReplaced() throws {
        let w = try World(), chat = try w.phone.chat(w.friend), blob = UUID()
        func message(_ data: Data) -> ChatMessage {
            ChatMessage(id: UUID(), conversation: chat, sender: w.friend.me.address, outgoing: false, lamport: 1, sentAt: w.clock.now, pgp: true,
                        content: .attachment(AttachmentInfo(blob: blob, name: "a.jpg", mime: "image/jpeg", size: data.count, source: .photos,
                                                            blobSHA256: String(repeating: "0", count: 64))))
        }
        let first = message(Data("one".utf8)), second = message(Data("two".utf8))
        try w.phone.store.insert(first, attachment: Data("one".utf8), now: w.clock.now)
        try w.phone.store.insert(second, attachment: Data("two".utf8), now: w.clock.now)
        #expect(try w.phone.store.attachmentData(of: first.id) == Data("one".utf8))
        #expect(try w.phone.store.attachmentData(of: second.id) == Data("two".utf8))
    }
}
