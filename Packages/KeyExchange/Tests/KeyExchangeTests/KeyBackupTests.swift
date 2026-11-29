import Foundation
import GRDB
import Testing
import EpistoliCore
import SealedCrypto
import SealedStorage
import KeyExchangeTestSupport
@testable import KeyExchange

/// One phone: its identity, Keychain, Secure Enclave wrapper (ephemeral in tests) and contacts.
private struct Phone {
    let secrets = MemorySecretStore()
    let wrapper: SecureEnclaveKeyWrapper
    let identities: IdentityStore
    let contacts: ContactStore

    init() throws {
        wrapper = try SecureEnclaveKeyWrapper.ephemeral()
        identities = IdentityStore(store: secrets, wrapper: wrapper)
        var migrator = DatabaseMigrator()
        ContactStore.registerMigrations(in: &migrator)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("kb-\(UUID().uuidString).sqlite")
        let db = try SealedDatabase.open(at: url, key: try DatabaseKeyProvider(store: MemorySecretStore(), wrapper: wrapper).key(),
                                         migrator: migrator)
        contacts = ContactStore(db: db)
    }

    /// Adds `other` as a contact, as scanning their code would.
    @discardableResult
    func add(_ other: Identity, as name: String, me: Identity, source: KeySource = .scannedInPerson) throws -> Contact {
        let offer = OfferedKey(displayName: name, address: other.address, fingerprint: other.fingerprint.hex,
                               publicKey: other.publicKey.data, source: source, mailbox: other.mailbox)
        return try contacts.offer(offer, from: me).contact
    }
}

private let passphrase = "orbit velvet candle ripple meadow tonic"

/// Maria's phone with two contacts: Nikos (verified, blocked) and Eleni (whose key changed once).
private func mariasPhone() throws -> (Phone, Identity) {
    let phone = try Phone()
    let maria = try phone.identities.create(displayName: "Μαρία Παπαδοπούλου")
    let others = try Phone()
    let nikos = try others.identities.create(displayName: "Nikos")
    let eleni1 = try others.identities.create(displayName: "Eleni")
    let eleni2 = try others.identities.replaceKey(of: eleni1)
    try phone.add(nikos, as: "Νίκος Γεωργίου", me: maria)
    try phone.add(eleni1, as: "Eleni Konstantinou", me: maria)
    try phone.add(eleni2, as: "Eleni Konstantinou", me: maria, source: .receivedOtherwise)
    let nikosContact = try #require(try phone.contacts.all().first { $0.address == nikos.address })
    try phone.contacts.setBlocked(nikosContact.id, true)
    return (phone, maria)
}

@Suite struct KeyBackupTests {
    @Test func roundTrip() throws {
        let (phone, maria) = try mariasPhone()
        let contents = KeyBackupContents(identity: maria, contacts: try phone.contacts.all())
        let sealed = try KeyBackup.seal(contents, passphrase: passphrase)
        let opened = try KeyBackup.open(sealed, passphrase: passphrase)
        #expect(opened == contents)
        #expect(try opened.restoredContacts().sorted { $0.id.uuidString < $1.id.uuidString }
                == (try phone.contacts.all()).sorted { $0.id.uuidString < $1.id.uuidString })
    }

    @Test func wrongPassphraseIsRejected() throws {
        let (phone, maria) = try mariasPhone()
        let sealed = try KeyBackup.seal(KeyBackupContents(identity: maria, contacts: try phone.contacts.all()), passphrase: passphrase)
        #expect(throws: KeyBackupError.wrongPassphraseOrDamaged) {
            try KeyBackup.open(sealed, passphrase: "orbit velvet candle ripple meadow tonik")
        }
        #expect(throws: KeyBackupError.wrongPassphraseOrDamaged) { try KeyBackup.open(sealed, passphrase: "") }
    }

    @Test func tamperedBackupIsRejected() throws {
        let (phone, maria) = try mariasPhone()
        let sealed = try KeyBackup.seal(KeyBackupContents(identity: maria, contacts: try phone.contacts.all()), passphrase: passphrase)
        // Flip one bit at several places: the key derivation parameters, the middle and the end.
        for offset in [8, sealed.count / 2, sealed.count - 1] {
            var tampered = sealed
            tampered[offset] ^= 0x01
            #expect(throws: KeyBackupError.self) { try KeyBackup.open(tampered, passphrase: passphrase) }
        }
        #expect(throws: KeyBackupError.self) { try KeyBackup.open(sealed.prefix(sealed.count - 16), passphrase: passphrase) }
    }

    @Test func backupHoldsNoPlaintextKeyNameOrContacts() throws {
        let (phone, maria) = try mariasPhone()
        let contacts = try phone.contacts.all()
        let sealed = try KeyBackup.seal(KeyBackupContents(identity: maria, contacts: contacts), passphrase: passphrase)

        let leaks = PrivateKeyLeakScanner(privateKey: maria.privateKey, publicKey: maria.publicKey)
        #expect(leaks.needleCount > 0)
        #expect(leaks.encodingsFound(in: sealed).isEmpty, "private key material in the sealed backup")

        var forbidden: [String] = [maria.displayName, maria.address.rawValue, String(maria.address.value), maria.mailbox.hex,
                                   maria.fingerprint.hex, "Μαρία", passphrase]
        for contact in contacts {
            forbidden += [contact.displayName, contact.address.rawValue, String(contact.address.value), contact.id.uuidString]
            forbidden += contact.keys.map(\.fingerprint)
            if let mailbox = contact.mailbox { forbidden.append(mailbox.hex) }
        }
        for text in forbidden {
            #expect(sealed.range(of: Data(text.utf8)) == nil, "\(text) appears in the sealed backup")
        }
        for key in contacts.flatMap(\.keys) {
            #expect(sealed.range(of: key.publicKey.prefix(32)) == nil, "a contact's public key appears in the sealed backup")
        }
        // It is an OpenPGP message: a v6 SKESK packet (Argon2) first, and no JSON anywhere.
        #expect(sealed.first == 0xC3)
        #expect(sealed.range(of: Data("\"displayName\"".utf8)) == nil)
        // Padded: a backup with no contacts is the same size bucket as one with two.
        let empty = try KeyBackup.seal(KeyBackupContents(identity: maria, contacts: []), passphrase: passphrase)
        #expect(abs(empty.count - sealed.count) < KeyBackup.padding)
    }

    @Test func restoreKeepsTheSameFingerprintMailboxAddressAndContacts() throws {
        let (oldPhone, maria) = try mariasPhone()
        let contacts = try oldPhone.contacts.all()
        let sealed = try KeyBackup.seal(KeyBackupContents(identity: maria, contacts: contacts), passphrase: passphrase)

        // A new phone: its own Keychain, Secure Enclave key and empty database.
        let newPhone = try Phone()
        let restored = try KeyBackup.restore(try KeyBackup.open(sealed, passphrase: passphrase),
                                             identities: newPhone.identities, contacts: newPhone.contacts)
        #expect(restored.fingerprint == maria.fingerprint)
        #expect(restored.mailbox == maria.mailbox)
        #expect(restored.address == maria.address)
        #expect(restored.displayName == maria.displayName)

        // After a relaunch, the key loads from the new phone's Keychain, wrapped by its own key.
        let loaded = try #require(try newPhone.identities.load())
        #expect(loaded.fingerprint == maria.fingerprint)
        let wrapped = try #require(try newPhone.secrets.data(for: IdentityStore.keyAccount))
        #expect(try newPhone.wrapper.unwrap(wrapped) == maria.privateKey.data)
        #expect(throws: (any Error).self) { try oldPhone.wrapper.unwrap(wrapped) }

        // Contacts come back with their ids, names, verification, key history and blocks.
        let byID = { (list: [Contact]) in Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) }) }
        let after = byID(try newPhone.contacts.all())
        for contact in contacts {
            let back = try #require(after[contact.id])
            #expect(back == contact)
            #expect(back.verification == contact.verification)
        }
        #expect(after.values.contains { $0.isBlocked })
        #expect(after.values.contains { $0.keys.count == 2 && $0.needsKeyChangeWarning })
    }

    @Test func restoreReplacesContactsAlreadyOnThePhone() throws {
        let (oldPhone, maria) = try mariasPhone()
        let contents = KeyBackupContents(identity: maria, contacts: try oldPhone.contacts.all())
        let newPhone = try Phone()
        let temporary = try newPhone.identities.create(displayName: "Temp")
        try newPhone.add(try Phone().identities.create(displayName: "Stranger"), as: "Stranger", me: temporary)
        try KeyBackup.restore(contents, identities: newPhone.identities, contacts: newPhone.contacts)
        #expect(Set(try newPhone.contacts.all().map(\.id)) == Set(contents.contacts.map(\.id)))
    }

    @Test func shortPassphrasesAreRefused() throws {
        let (phone, maria) = try mariasPhone()
        let contents = KeyBackupContents(identity: maria, contacts: try phone.contacts.all())
        #expect(throws: KeyBackupError.passphraseTooShort) { try KeyBackup.seal(contents, passphrase: "  short pass  ") }
        #expect(!Passphrase.isAcceptable("12345678901"))
        #expect(Passphrase.isAcceptable("123456789012"))
        #expect(!Passphrase.isAcceptable("   12345678901   "), "surrounding spaces don't count")
    }

    @Test func passphrasesAreNormalized() throws {
        let (phone, maria) = try mariasPhone()
        // "ά" typed as one character or as α + combining accent, and with stray spaces.
        let sealed = try KeyBackup.seal(KeyBackupContents(identity: maria, contacts: try phone.contacts.all()),
                                        passphrase: "καλημέρα ά κόσμε")
        #expect(throws: Never.self) { try KeyBackup.open(sealed, passphrase: "  καλημέρα \u{03B1}\u{0301} κόσμε ") }
    }

    @Test func generatedPassphrasesAreSixListedWords() {
        #expect(Passphrase.words.count == 7776)
        #expect(Set(Passphrase.words).count == 7776)
        let list = Set(Passphrase.words)
        var seen = Set<String>()
        for _ in 0..<20 {
            let phrase = Passphrase.generate()
            let words = phrase.split(separator: " ").map(String.init)
            #expect(words.count == 6)
            #expect(words.allSatisfy(list.contains))
            #expect(Passphrase.isAcceptable(phrase))
            seen.insert(phrase)
        }
        #expect(seen.count == 20)
    }

    @Test func ledgerNoticesWhenContactsOrKeysChange() throws {
        let (phone, maria) = try mariasPhone()
        let ledger = KeyBackupLedger(store: phone.secrets)
        let current = { KeyBackupContents(identity: maria, contacts: try phone.contacts.all()) }
        #expect(ledger.status(of: try current()) == .none)

        let date = Date(timeIntervalSince1970: 1_800_000_000)
        try ledger.record(try current(), at: date)
        #expect(ledger.status(of: try current()) == .upToDate(date))
        // The backup's own date doesn't matter, only what it holds.
        #expect(ledger.status(of: KeyBackupContents(identity: maria, contacts: try phone.contacts.all(), now: .distantFuture)) == .upToDate(date))

        try phone.add(try Phone().identities.create(displayName: "Yiannis"), as: "Yiannis", me: maria)
        #expect(ledger.status(of: try current()) == .outOfDate(date))

        try ledger.record(try current(), at: date)
        let someone = try #require(try phone.contacts.all().first)
        try phone.contacts.setBlocked(someone.id, !someone.isBlocked)
        #expect(ledger.status(of: try current()) == .outOfDate(date))

        try ledger.clear()
        #expect(ledger.status(of: try current()) == .none)
        // Nothing secret in the ledger.
        try ledger.record(try current())
        let stored = try #require(try phone.secrets.data(for: KeyBackupLedger.account))
        #expect(PrivateKeyLeakScanner(privateKey: maria.privateKey, publicKey: maria.publicKey).encodingsFound(in: stored).isEmpty)
    }

    @Test func folderStoreRoundTrip() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kbf-\(UUID().uuidString)")
        let store = FolderKeyBackupStore(folder: folder)
        #expect(try await store.fetch() == nil)
        try await store.save(Data([1, 2, 3]))
        try await store.save(Data([4, 5]))
        #expect(try await store.fetch() == Data([4, 5]))
        try await store.delete()
        #expect(try await store.fetch() == nil)
    }
}

@Suite struct BlockingTests {
    @Test func blockingIsStoredAndUndone() throws {
        let phone = try Phone()
        let me = try phone.identities.create(displayName: "Me")
        let contact = try phone.add(try Phone().identities.create(displayName: "X"), as: "X", me: me)
        #expect(!contact.isBlocked)
        try phone.contacts.setBlocked(contact.id, true)
        #expect(try phone.contacts.contact(id: contact.id)?.isBlocked == true)
        // Scanning their code again doesn't unblock them.
        let again = try #require(try phone.contacts.contact(id: contact.id))
        #expect(again.keys.count == 1)
        try phone.contacts.setBlocked(contact.id, false)
        #expect(try phone.contacts.contact(id: contact.id)?.isBlocked == false)
    }
}
