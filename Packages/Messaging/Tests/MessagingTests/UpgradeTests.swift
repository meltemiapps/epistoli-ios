import Foundation
import GRDB
import Testing
import EpistoliCore
import KeyExchange
import KeyExchangeTestSupport
import SealedCrypto
import SealedStorage
@testable import Messaging

/// A database, identity and backup written by 1.0.0 itself (see Fixtures/README.md), opened by this version.
@Suite struct UpgradeTests {
    struct Fixture {
        let meta: [String: Any]
        let url: URL

        init() throws {
            let source = try #require(Bundle.module.url(forResource: "Fixtures", withExtension: nil))
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("upgrade-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.copyItem(at: source, to: folder)
            url = folder.appendingPathComponent("store-1.0.0.sqlite")
            meta = try #require(try PropertyListSerialization.propertyList(
                from: Data(contentsOf: folder.appendingPathComponent("store-1.0.0.plist")), format: nil) as? [String: Any])
        }

        func data(_ key: String) throws -> Data { try #require(meta[key] as? Data) }
        func string(_ key: String) throws -> String { try #require(meta[key] as? String) }

        func open() throws -> any DatabaseWriter {
            var migrator = DatabaseMigrator()
            ContactStore.registerMigrations(in: &migrator)
            ConversationStore.registerMigrations(in: &migrator)
            SyncStore.registerMigrations(in: &migrator)
            return try SealedDatabase.open(at: url, key: data("databaseKey"), migrator: migrator)
        }
    }

    struct SavedContact: Codable, Equatable {
        var id: String, name: String, address: String, mailbox: String?, keyChangedAt: Date?, blockedAt: Date?
        var fingerprints: [String], sources: [String], verified: Bool
        init(_ c: Contact) {
            id = c.id.uuidString; name = c.displayName; address = c.address.rawValue; mailbox = c.mailbox?.hex
            keyChangedAt = c.keyChangedAt; blockedAt = c.blockedAt
            fingerprints = c.keys.map(\.fingerprint); sources = c.keys.map(\.source.rawValue); verified = c.verification == .verified
        }
    }

    @Test func nothingIsLost() throws {
        let fixture = try Fixture()
        #expect(try #require(fixture.meta["migrations"] as? [String]) == ["contacts.v1", "contacts.v2-mailbox", "contacts.v3-blocked", "messaging.v1"])
        let db = try fixture.open()
        let contacts = ContactStore(db: db), store = ConversationStore(db: db)

        let saved = try #require(fixture.meta["contacts"] as? [Data]).map { try JSONDecoder().decode(SavedContact.self, from: $0) }
        #expect(saved.count == 4)
        #expect(try contacts.all().map(SavedContact.init) == saved)

        let messages = try #require(fixture.meta["messages"] as? [[String: Any]])
        #expect(messages.count == 7)
        var seen = 0
        for conversation in try store.conversations() {
            // An upgrade must not mark years of messages as unread.
            #expect(conversation.unread == 0)
            for message in try store.messages(in: conversation.id) {
                let old = try #require(messages.first { $0["id"] as? String == message.id.uuidString })
                #expect(old["conversation"] as? String == message.conversation.rawValue)
                #expect(old["sender"] as? String == message.sender.rawValue)
                #expect(old["outgoing"] as? Bool == message.outgoing && old["pgp"] as? Bool == message.pgp)
                #expect(old["lamport"] as? Int == Int(message.lamport) && old["sentAt"] as? Date == message.sentAt)
                #expect(try WireJSON.decoder.decode(MessageContent.self, from: #require(old["content"] as? Data)) == message.content)
                if case .attachment = message.content { #expect(try store.attachmentData(of: message.id) == fixture.data("photo")) }
                seen += 1
            }
        }
        #expect(seen == messages.count)
        #expect(try SyncStore(db: db).devices().isEmpty)
    }

    @Test func openingTwiceChangesNothingMore() throws {
        let fixture = try Fixture()
        let before = try ContactStore(db: fixture.open()).all()
        #expect(try ContactStore(db: fixture.open()).all() == before)
    }

    @Test func theKeyIsTheSame() throws {
        let fixture = try Fixture()
        let secrets = MemorySecretStore(), wrapper = try SecureEnclaveKeyWrapper.ephemeral()
        try secrets.set(wrapper.wrap(fixture.data("privateKey")), for: IdentityStore.keyAccount)
        try secrets.set(fixture.data("profile"), for: IdentityStore.profileAccount)
        try secrets.set(fixture.data("ledger"), for: KeyBackupLedger.account)
        let identities = IdentityStore(store: secrets, wrapper: wrapper)
        let me = try #require(try identities.load())
        #expect(try me.fingerprint.hex == fixture.string("fingerprint"))
        #expect(try me.privateKey.data == fixture.data("privateKey"))
        #expect(try me.address.rawValue == fixture.string("address"))
        #expect(try me.mailbox.hex == fixture.string("mailbox"))
        #expect(try identities.previousKeys().isEmpty)
        // The backup made with 1.0.0 is still recognised as up to date.
        let contacts = try ContactStore(db: fixture.open()).all()
        guard case .upToDate = try KeyBackupLedger(store: secrets).status(of: KeyBackupContents(identity: me, contacts: contacts, now: Date()))
        else { Issue.record("backup reported as out of date"); return }
    }

    @Test func aBackupFrom100Opens() throws {
        let fixture = try Fixture()
        let contents = try KeyBackup.open(fixture.data("backup"), passphrase: "harbor velvet candle ripple pebble lantern")
        #expect(try contents.privateKey == fixture.data("privateKey"))
        #expect(contents.contacts.count == 4)
    }
}
