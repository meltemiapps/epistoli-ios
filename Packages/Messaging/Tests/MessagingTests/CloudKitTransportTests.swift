import CloudKit
import KeyExchangeTestSupport
import Foundation
import GRDB
import Testing
import EpistoliCore
import KeyExchange
import SealedCrypto
import SealedStorage
@testable import Messaging

/// One phone on the mocked iCloud: its own iCloud user, identity, database and transport state.
private final class CloudPhone {
    let user: String
    let identity: Identity
    let contacts: ContactStore
    let store: ConversationStore
    let folder: URL
    let cloud: MockCloud
    var transport: CloudKitTransport
    var messenger: Messenger

    init(_ name: String, user: String, cloud: MockCloud) throws {
        self.user = user
        self.cloud = cloud
        let identities = IdentityStore(store: MemorySecretStore(), wrapper: try SecureEnclaveKeyWrapper.ephemeral())
        identity = try identities.create(displayName: name, address: CloudKitTransport.address(forUser: user)!)
        var migrator = DatabaseMigrator()
        ContactStore.registerMigrations(in: &migrator)
        ConversationStore.registerMigrations(in: &migrator)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ck-\(UUID().uuidString).sqlite")
        let db = try SealedDatabase.open(at: url, key: try DatabaseKeyProvider(store: MemorySecretStore(), wrapper: SecureEnclaveKeyWrapper.ephemeral()).key(),
                                         migrator: migrator)
        contacts = ContactStore(db: db)
        store = ConversationStore(db: db)
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ck-state-\(UUID().uuidString)", isDirectory: true)
        transport = try Self.transport(cloud: cloud, user: user, identity: identity, folder: folder)
        let clock = cloud.clock
        messenger = Messenger(identity: identity, contacts: contacts, store: store, transport: transport, now: { clock.now })
    }

    private static func transport(cloud: MockCloud, user: String, identity: Identity, folder: URL) throws -> CloudKitTransport {
        let clock = cloud.clock
        return try CloudKitTransport(database: MockCloudDatabase(cloud: cloud, user: user), me: identity.address, mailbox: identity.mailbox,
                                     folder: folder, now: { clock.now }, cleanupInterval: 0)
    }

    /// The app relaunched: a new transport reading the same local state.
    func relaunch() throws {
        transport = try Self.transport(cloud: cloud, user: user, identity: identity, folder: folder)
        let clock = cloud.clock
        messenger = Messenger(identity: identity, contacts: contacts, store: store, transport: transport, now: { clock.now })
    }

    var database: MockCloudDatabase { MockCloudDatabase(cloud: cloud, user: user) }

    @discardableResult
    func add(_ other: CloudPhone, scanned: Bool = true) throws -> Contact {
        let offer = try ContactCodec.read(try ContactCodec.code(for: other.identity), source: scanned ? .scannedInPerson : .receivedOtherwise)
        return try contacts.offer(offer, from: identity).contact
    }

    func contact(_ other: CloudPhone) throws -> Contact {
        try #require(try contacts.all().first { $0.address == other.identity.address })
    }

    func chat(with other: CloudPhone) throws -> ConversationID {
        try messenger.directConversation(with: contact(other)).id
    }

    func texts(in id: ConversationID) throws -> [String] {
        try store.messages(in: id).compactMap { if case .text(let t) = $0.content { t } else { nil } }
    }
}

private func family(_ names: [(String, String)]) throws -> (MockCloud, [CloudPhone]) {
    let cloud = MockCloud()
    let phones = try names.map { try CloudPhone($0.0, user: $0.1, cloud: cloud) }
    return (cloud, phones)
}

private func pair() throws -> (MockCloud, CloudPhone, CloudPhone) {
    let (cloud, phones) = try family([("Μαρία", "_aaaa1111"), ("Νίκος", "_bbbb2222")])
    try phones[0].add(phones[1]); try phones[1].add(phones[0])
    return (cloud, phones[0], phones[1])
}

private func contains(_ haystack: Data, _ needle: String) -> Bool { haystack.range(of: Data(needle.utf8)) != nil }

@Suite struct CloudKitTransportTests {
    @Test func addressesAndNames() {
        let address = CloudKitTransport.address(forUser: "_0123abcd")
        #expect(address?.rawValue == "icloud:_0123abcd")
        #expect(CloudKitTransport.address(forUser: "../x") == nil)
        let chat = ConversationID.direct(address!, CloudKitTransport.address(forUser: "_ffff")!)!
        let zone = CloudKitTransport.zoneName(for: chat)
        #expect(zone.hasPrefix("c-") && zone.count == 34 && !zone.contains("0123abcd"))
    }

    @Test func firstMessageSharesTheChatAndArrives() async throws {
        let (cloud, maria, nikos) = try pair()
        let chat = try maria.chat(with: nikos)
        try await maria.messenger.send(text: "Καλησπέρα!", in: chat)

        // One zone, owned by Maria, shared with Nikos only; one invitation in the public database.
        let zones = await cloud.zones
        #expect(zones[maria.user]?.count == 1)
        #expect(zones[maria.user]?.values.first?.participants == [nikos.user])
        #expect(await cloud.publicRecords.count == 1)

        let report = try await nikos.messenger.receive()
        #expect(report.joined == 1 && report.received == 1)
        #expect(try nikos.texts(in: chat) == ["Καλησπέρα!"])
    }

    @Test func repliesGoToTheSameZoneAndBothSidesSeeOneChat() async throws {
        let (cloud, maria, nikos) = try pair()
        let chat = try maria.chat(with: nikos)
        try await maria.messenger.send(text: "Hi", in: chat)
        try await nikos.messenger.receive()
        try await nikos.messenger.send(text: "Hello back", in: chat)
        // Nikos wrote into Maria's zone: still one zone, no second share or invitation.
        #expect(await cloud.zones[nikos.user] == nil)
        #expect(await cloud.publicRecords.count == 1)
        #expect(try await maria.messenger.receive().received == 1)
        #expect(try maria.texts(in: chat) == ["Hi", "Hello back"])
        // Our own records in the zone are never handed to us as incoming.
        #expect(try await maria.messenger.receive() == ReceiveReport())
        #expect(try await nikos.messenger.receive() == ReceiveReport())
    }

    @Test func attachmentsBothWays() async throws {
        let (_, maria, nikos) = try pair()
        let chat = try maria.chat(with: nikos)
        let photo = Data((0..<200_000).map { UInt8($0 % 253) })
        try await maria.messenger.send(attachment: OutgoingAttachment(data: photo, name: "beach.jpg", mime: "image/jpeg", source: .photos), in: chat)
        #expect(try await nikos.messenger.receive().received == 1)
        let pdf = Data("%PDF recipe".utf8)
        try await nikos.messenger.send(attachment: OutgoingAttachment(data: pdf, name: "recipe.pdf", mime: "application/pdf", source: .files), in: chat)
        #expect(try await maria.messenger.receive().received == 1)

        guard case .attachment = try nikos.store.messages(in: chat)[0].content,
              case .attachment = try maria.store.messages(in: chat)[1].content else { Issue.record("no attachments"); return }
        #expect(try nikos.store.attachmentData(of: nikos.store.messages(in: chat)[0].id) == photo)
        #expect(try maria.store.attachmentData(of: maria.store.messages(in: chat)[1].id) == pdf)
    }

    @Test func appleSeesOnlyCiphertextWithPGPOn() async throws {
        let (cloud, maria, nikos) = try pair()
        let chat = try maria.chat(with: nikos)
        try await maria.messenger.send(text: "the spare key is under the blue pot", in: chat)
        try await maria.messenger.send(attachment: OutgoingAttachment(data: Data("JPEG-BYTES".utf8), name: "beach.jpg", mime: "image/jpeg", source: .photos), in: chat)
        let stored = await cloud.allStoredData()
        // Envelopes are JSON with a Base64 body: check the decoded bodies too.
        let bodies = stored.compactMap { try? Envelope.decode($0).body }
        for data in stored + bodies {
            for secret in ["the spare key", "beach.jpg", "JPEG-BYTES", "Μαρία", "Νίκος", "icloud.com/share", chat.rawValue] {
                #expect(!contains(data, secret), "\(secret) is readable in iCloud")
            }
        }
        // The invitation is filed under Nikos's mailbox ID from his code, not his address.
        let invite = try #require(await cloud.publicRecords.first)
        #expect(invite.strings == ["recipient": nikos.identity.mailbox.hex])
    }

    @Test func groupSharedWithEveryMember() async throws {
        let (cloud, phones) = try family([("Maria", "_m1"), ("Nikos", "_n2"), ("Eleni", "_e3")])
        let (maria, nikos, eleni) = (phones[0], phones[1], phones[2])
        try maria.add(nikos); try maria.add(eleni); try nikos.add(maria); try eleni.add(maria)
        let group = try maria.messenger.createGroup(title: "Family", members: [try maria.contact(nikos), try maria.contact(eleni)]).id
        try await maria.messenger.send(text: "Dinner at 8", in: group)
        #expect(await cloud.zones[maria.user]?.values.first?.participants == [nikos.user, eleni.user])
        #expect(try await nikos.messenger.receive().received == 1)
        #expect(try await eleni.messenger.receive().received == 1)
        // Nikos and Eleni never met: the group introduced them, and Nikos writes in Maria's zone.
        try await nikos.messenger.send(text: "I'll bring bread", in: group)
        try await eleni.messenger.receive()
        #expect(try eleni.texts(in: group) == ["Dinner at 8", "I'll bring bread"])
    }

    @Test func invitationsFromStrangersWaitAndForgedOnesAreRefused() async throws {
        let (cloud, phones) = try family([("Maria", "_m1"), ("Nikos", "_n2"), ("Eleni", "_e3")])
        let (maria, nikos, eleni) = (phones[0], phones[1], phones[2])
        try maria.add(nikos)                      // Nikos hasn't added Maria yet
        let chat = try maria.chat(with: nikos)
        try await maria.messenger.send(text: "Hi", in: chat)
        var report = try await nikos.messenger.receive()
        #expect(report.waiting == 1 && report.joined == 0)

        // Eleni (a contact of Nikos) forges an invitation to a chat between Maria and Nikos,
        // pointing at a share she controls. A direct chat must be between the sender and us.
        try nikos.add(eleni); try eleni.add(nikos)
        let forged = Invitation(from: eleni.identity.address, conversation: chat, link: "https://www.icloud.com/share/evil")
        let body = try SealedCrypto.encrypt(forged.encoded(), to: [try PGPPublicKey(data: try eleni.contact(nikos).currentKey.publicKey)],
                                            signedBy: eleni.identity.privateKey)
        let mailbox = try #require(try eleni.contact(nikos).mailbox)
        try await eleni.database.savePublic(CloudRecord(type: "Invite", name: UUID().uuidString.lowercased(),
                                                        strings: ["recipient": mailbox.hex], bytes: ["envelope": body]))
        report = try await nikos.messenger.receive()
        #expect(report.rejected == 1 && report.joined == 0)

        // Once Nikos adds Maria, her invitation is accepted and the message arrives.
        try nikos.add(maria)
        report = try await nikos.messenger.receive()
        #expect(report.joined == 1 && report.received == 1)
        #expect(try nikos.texts(in: chat) == ["Hi"])
    }

    @Test func outsidersCannotJoinEvenWithTheLink() async throws {
        let (cloud, maria, nikos) = try pair()
        let eleni = try CloudPhone("Eleni", user: "_e3", cloud: cloud)
        let chat = try maria.chat(with: nikos)
        try await maria.messenger.send(text: "Private", in: chat)
        let url = try #require(await cloud.zones[maria.user]?.values.first?.url)
        // The share has no public access: someone who isn't a participant can't accept it.
        await #expect(throws: MockCloud.Failure.notPermitted) {
            try await eleni.transport.join(Invitation(from: maria.identity.address, conversation: chat, link: url.absoluteString), mayWrite: true)
        }
        // Links that aren't iCloud share links are refused before CloudKit sees them.
        await #expect(throws: TransportError.invalidLink) {
            try await nikos.transport.join(Invitation(from: maria.identity.address, conversation: chat, link: "http://example.com/x"), mayWrite: true)
        }
    }

    @Test func relaunchDoesNotRedeliverOrLoseMessages() async throws {
        let (_, maria, nikos) = try pair()
        let chat = try maria.chat(with: nikos)
        try await maria.messenger.send(text: "One", in: chat)
        try await nikos.messenger.receive()
        try nikos.relaunch()
        try await maria.messenger.send(text: "Two", in: chat)
        let report = try await nikos.messenger.receive()
        #expect(report.received == 1 && report.joined == 0)
        #expect(try nikos.texts(in: chat) == ["One", "Two"])
    }

    // MARK: Invites in the public database

    /// Every Invite holds exactly the recipient's mailbox ID and an OpenPGP message encrypted to
    /// them, even in a chat with PGP off: no text, name, address, user, fingerprint, chat or link.
    @Test func inviteHoldsNoPlaintextOrIdentifier() async throws {
        let (cloud, phones) = try family([("Μαρία", "_aaaa1111"), ("Νίκος", "_bbbb2222"), ("Ελένη", "_cccc3333")])
        let (maria, nikos, eleni) = (phones[0], phones[1], phones[2])
        try maria.add(nikos); try maria.add(eleni); try nikos.add(maria); try eleni.add(maria)
        // A direct chat with PGP on, and a group with PGP turned off before its first message.
        try await maria.messenger.send(text: "Dinner on Sunday?", in: try maria.chat(with: nikos))
        let group = try maria.messenger.createGroup(title: "Οικογένεια", members: [try maria.contact(nikos), try maria.contact(eleni)]).id
        try await maria.messenger.setPGP(false, in: group)
        try await maria.messenger.send(text: "TLS only", in: group)

        let invites = await cloud.publicRecords
        #expect(invites.count == 3)
        let forbidden = [maria, nikos, eleni].flatMap { p in
            [p.identity.address.rawValue, p.user, String(p.user.dropFirst()), p.identity.displayName, p.identity.fingerprint.hex,
             p.identity.fingerprint.hex.suffix(16).description]
        } + ["Dinner on Sunday", "TLS only", "Οικογένεια", "icloud.com", "share", group.rawValue, "conversation", "\"from\""]
        // (Only strings of 4+ bytes: shorter ones turn up by chance in random ciphertext.)
        for invite in invites {
            #expect(invite.type == "Invite" && UUID(uuidString: invite.name) != nil)
            #expect(Set(invite.strings.keys) == ["recipient"] && Set(invite.bytes.keys) == ["envelope"] && invite.assets.isEmpty)
            #expect([nikos, eleni].map(\.identity.mailbox.hex).contains(invite.strings["recipient"]!))
            let sealed = try #require(invite.bytes["envelope"])
            // An OpenPGP message: starts with a public-key encrypted session key packet (tag 1).
            #expect(sealed.first == 0xC1)
            #expect((try? Envelope.decode(sealed)) == nil)
            for text in forbidden {
                #expect(!contains(sealed, text), "\(text) is readable in an Invite")
                #expect(!contains(Data(invite.name.utf8), text))
            }
        }
        // Still only openable by the right person, and signed by Maria.
        #expect(try await eleni.messenger.receive().joined == 1)
        #expect(try eleni.texts(in: group) == ["TLS only"])
    }

    @Test func listingInvitesWithoutAMailboxIDReturnsNothing() async throws {
        let (cloud, maria, nikos) = try pair()
        try await maria.messenger.send(text: "Hi", in: try maria.chat(with: nikos))
        #expect(await cloud.publicRecords.count == 1)
        let stranger = MockCloudDatabase(cloud: cloud, user: "_ffff9999")
        // No recordName index: the public database can't be listed, signed in or not.
        await #expect(throws: MockCloud.Failure.notQueryable) { try await cloud.listPublic(type: "Invite", user: stranger.user) }
        // Only `recipient` is queryable, and only by its exact value.
        await #expect(throws: MockCloud.Failure.notQueryable) {
            try await stranger.queryPublic(type: "Invite", field: "envelope", equals: "")
        }
        for guess in ["", nikos.identity.address.rawValue, nikos.user, nikos.identity.displayName, nikos.identity.fingerprint.hex,
                      MailboxID.random().hex, String(nikos.identity.mailbox.hex.prefix(31))] {
            #expect(try await stranger.queryPublic(type: "Invite", field: "recipient", equals: guess).isEmpty)
        }
        // No World access: someone not signed in can't even query with the right ID.
        await #expect(throws: MockCloud.Failure.notPermitted) {
            try await cloud.queryPublic(type: "Invite", field: "recipient", value: nikos.identity.mailbox.hex, user: nil)
        }
        // The stranger's own (empty) mailbox shows nothing, and their transport finds nothing.
        let strangerPhone = try CloudPhone("Stranger", user: "_ffff9999", cloud: cloud)
        #expect(try await strangerPhone.messenger.receive() == ReceiveReport())
    }

    @Test func senderDeletesTheInviteOnceItIsAccepted() async throws {
        let (cloud, maria, nikos) = try pair()
        let chat = try maria.chat(with: nikos)
        try await maria.messenger.send(text: "Hi", in: chat)
        try await maria.messenger.receive()
        #expect(await cloud.publicRecords.count == 1)            // not accepted yet: kept
        #expect(try await nikos.messenger.receive().joined == 1)
        // Only the creator may delete: Nikos can't, Maria does on her next fetch.
        let name = try #require(await cloud.publicRecords.first?.name)
        await #expect(throws: MockCloud.Failure.notPermitted) { try await nikos.database.deletePublic([name]) }
        try await maria.messenger.receive()
        #expect(await cloud.publicRecords.isEmpty)
        try await maria.messenger.send(text: "Still here", in: chat)
        #expect(try await nikos.messenger.receive().received == 1)
    }

    @Test func expiredInvitesAreIgnoredAndDeleted() async throws {
        let (cloud, maria, nikos) = try pair()
        let chat = try maria.chat(with: nikos)
        try await maria.messenger.send(text: "Hi", in: chat)
        cloud.clock.advance(days: 7.1)
        // Older than 7 days: Nikos ignores it, and Maria deletes it on her next fetch.
        #expect(try await nikos.messenger.receive() == ReceiveReport())
        #expect(try nikos.texts(in: chat).isEmpty)
        try await maria.messenger.receive()
        #expect(await cloud.publicRecords.isEmpty)

        // One from someone we haven't added waits in the spool, and is dropped after 7 days too.
        let (cloud2, phones) = try family([("Maria", "_m1"), ("Nikos", "_n2")])
        let (maria2, nikos2) = (phones[0], phones[1])
        try maria2.add(nikos2)
        try await maria2.messenger.send(text: "Hi", in: try maria2.chat(with: nikos2))
        #expect(try await nikos2.messenger.receive().waiting == 1)
        cloud2.clock.advance(days: 8)
        try nikos2.add(maria2)
        #expect(try await nikos2.messenger.receive() == ReceiveReport())
    }

    @Test func aContactWithoutAMailboxIDCantBeInvited() async throws {
        let (cloud, phones) = try family([("Maria", "_m1"), ("Nikos", "_n2")])
        let (maria, nikos) = (phones[0], phones[1])
        // Nikos known only by key, as a group introduction would add him: no mailbox ID.
        try maria.contacts.offer(OfferedKey(displayName: "Nikos", address: nikos.identity.address, fingerprint: nikos.identity.fingerprint.hex,
                                            publicKey: nikos.identity.publicKey.data, source: .receivedOtherwise), from: maria.identity)
        #expect(try maria.contact(nikos).mailbox == nil)
        await #expect(throws: TransportError.noMailbox(nikos.identity.address.rawValue)) {
            try await maria.messenger.send(text: "Hi", in: try maria.chat(with: nikos))
        }
        // Nothing was created or published.
        let zones = await cloud.zones, published = await cloud.publicRecords
        #expect(zones.isEmpty && published.isEmpty)
        // Adding him by code brings the mailbox ID, and the chat works.
        try maria.add(nikos); try nikos.add(maria)
        #expect(try maria.contact(nikos).mailbox == nikos.identity.mailbox)
        try await maria.messenger.send(text: "Hi", in: try maria.chat(with: nikos))
        #expect(try await nikos.messenger.receive().received == 1)
    }

    @Test func alertsSayOnlyNewMessage() async throws {
        let (cloud, maria, _) = try pair()
        try await maria.transport.subscribeToAlerts()
        #expect(await cloud.subscriptions[maria.user] == "New message")
    }
}

@Suite struct CloudKitBlockingAndBackupTests {
    @Test func invitationsFromABlockedContactAreDropped() async throws {
        let (cloud, maria, nikos) = try pair()
        try nikos.contacts.setBlocked(try nikos.contact(maria).id, true)
        let chat = try maria.chat(with: nikos)
        try await maria.messenger.send(text: "Καλησπέρα!", in: chat)
        let report = try await nikos.messenger.receive()
        #expect(report.blocked == 1 && report.joined == 0 && report.received == 0)
        #expect(try nikos.store.conversation(chat) == nil)
        // Nikos never joined: Maria's share has no accepted participant.
        #expect(await cloud.zones[maria.user]?.values.first?.accepted.isEmpty ?? true)
    }

    @Test func backupRecordHoldsOnlyTheSealedBytes() throws {
        let identities = IdentityStore(store: MemorySecretStore(), wrapper: try SecureEnclaveKeyWrapper.ephemeral())
        let maria = try identities.create(displayName: "Μαρία", address: CloudKitTransport.address(forUser: "_aaaa1111")!)
        let sealed = try KeyBackup.seal(KeyBackupContents(identity: maria, contacts: []), passphrase: "orbit velvet candle ripple")
        let record = CloudKitKeyBackupStore.record(for: sealed)
        #expect(record.recordType == "KeyBackup")
        #expect(record.recordID.recordName == "key-backup")
        #expect(record.recordID.zoneID == CKRecordZone.default().zoneID)
        #expect(record.allKeys() == ["backup"])
        let stored = try #require(record["backup"] as? Data)
        #expect(stored == sealed)
        for text in ["Μαρία", maria.address.rawValue, "_aaaa1111", maria.mailbox.hex, maria.fingerprint.hex] {
            #expect(stored.range(of: Data(text.utf8)) == nil, "\(text) in the backup record")
        }
        #expect(PrivateKeyLeakScanner(privateKey: maria.privateKey, publicKey: maria.publicKey).encodingsFound(in: stored).isEmpty)
        // Updating an existing record drops any other field.
        let old = CKRecord(recordType: "KeyBackup", recordID: CloudKitKeyBackupStore.recordID)
        old["note"] = "x" as NSString
        #expect(CloudKitKeyBackupStore.record(for: sealed, updating: old).allKeys() == ["backup"])
    }
}
