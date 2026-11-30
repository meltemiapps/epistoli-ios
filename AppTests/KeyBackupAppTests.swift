import Foundation
import Testing
import EpistoliCore
import KeyExchange
import KeyExchangeTestSupport
import Messaging
import SealedCrypto
import SealedStorage
@testable import Epistoli

/// Two installs of the app sharing one backup store, as a reset phone and its old self share an
/// iCloud account: back up on the first, restore during onboarding on the second.
@MainActor @Suite(.serialized) struct KeyBackupAppTests {
    @MainActor private final class Install {
        let service: String
        let tag: String
        let directory: URL
        let model: AppModel
        let env: AppEnvironment

        init(sharedRoot: URL) throws {
            let id = UUID().uuidString
            service = "tests.backup.\(id)"
            tag = "tests.backup.wrap.\(id)"
            let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            directory = support.appendingPathComponent("tests-\(id)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let env = try AppEnvironment.make(service: service, wrapperTag: tag, databaseURL: directory.appendingPathComponent("store.sqlite"),
                                              loopbackRoot: sharedRoot)
            self.env = env
            model = AppModel(environment: { env }, defaults: UserDefaults(suiteName: "tests.backup.\(id)")!)
        }

        func tearDown() {
            for account in [IdentityStore.keyAccount, IdentityStore.profileAccount, DatabaseKeyProvider.account, KeyBackupLedger.account] {
                try? env.secrets.delete(account)
            }
            SecureEnclaveKeyWrapper.deleteKey(tag: tag)
            UserDefaults.standard.removePersistentDomain(forName: service)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private static func sharedRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("backup-root-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func backUpOnOnePhoneRestoreOnAnother() async throws {
        let root = try Self.sharedRoot()
        let old = try Install(sharedRoot: root), new = try Install(sharedRoot: root)
        defer { old.tearDown(); new.tearDown() }

        try await old.model.createIdentity(name: "Μαρία")
        let friendStore = IdentityStore(store: MemorySecretStore(), wrapper: try SecureEnclaveKeyWrapper.ephemeral())
        let friend = try friendStore.create(displayName: "Νίκος")
        let added = try old.model.accept(try ContactCodec.read(try ContactCodec.code(for: friend), source: .scannedInPerson))
        #expect(old.model.offerBackup, "adding the first contact offers a backup")
        #expect(old.model.backupStatus == .none)

        let words = Passphrase.generate()
        try await old.model.backUp(passphrase: words, checkingExisting: false)
        guard case .upToDate = old.model.backupStatus else { Issue.record("status \(old.model.backupStatus)"); return }
        // Back up again: a wrong passphrase is refused, so a typo can't change it silently.
        await #expect(throws: KeyBackupError.wrongPassphraseOrDamaged) {
            try await old.model.backUp(passphrase: words + "x", checkingExisting: true)
        }

        // The reset phone finds the backup during onboarding.
        #expect(new.model.phase == .onboarding)
        await new.model.lookForBackup()
        #expect(new.model.foundBackup != nil)
        await #expect(throws: KeyBackupError.wrongPassphraseOrDamaged) { try await new.model.restoreBackup(passphrase: "not the passphrase") }
        try await new.model.restoreBackup(passphrase: "  " + words + " ")

        let me = try #require(new.model.identity), was = try #require(old.model.identity)
        #expect(me.fingerprint == was.fingerprint && me.mailbox == was.mailbox && me.address == was.address)
        #expect(new.model.phase == .ready)
        #expect(new.model.contacts.map(\.id) == [added.id])
        #expect(new.model.contacts.first?.verification == .verified)
        guard case .upToDate = new.model.backupStatus else { Issue.record("status \(new.model.backupStatus)"); return }
        // The restored key is wrapped by the new install's own key, not the old one's.
        let wrapped = try #require(try new.env.secrets.data(for: IdentityStore.keyAccount))
        #expect(try SecureEnclaveKeyWrapper(tag: new.tag).unwrap(wrapped) == was.privateKey.data)
        #expect(PrivateKeyLeakScanner(privateKey: was.privateKey, publicKey: was.publicKey).encodingsFound(in: wrapped).isEmpty)
        // The passphrase is stored nowhere.
        for account in [IdentityStore.keyAccount, IdentityStore.profileAccount, KeyBackupLedger.account] {
            let data = try new.env.secrets.data(for: account) ?? Data()
            #expect(data.range(of: Data(words.utf8)) == nil)
        }

        // Change passphrase, then delete.
        try await new.model.backUp(passphrase: "a brand new passphrase", checkingExisting: false)
        await #expect(throws: KeyBackupError.wrongPassphraseOrDamaged) { try await new.model.backUp(passphrase: words, checkingExisting: true) }
        try await new.model.deleteBackup()
        #expect(new.model.backupStatus == .none)
        #expect(try await new.env.backups.fetch() == nil)
    }

    @Test func blockingIsSavedAndMarksTheBackupOutOfDate() async throws {
        let root = try Self.sharedRoot()
        let phone = try Install(sharedRoot: root)
        defer { phone.tearDown() }
        try await phone.model.createIdentity(name: "Μαρία")
        let friend = try IdentityStore(store: MemorySecretStore(), wrapper: try SecureEnclaveKeyWrapper.ephemeral()).create(displayName: "Νίκος")
        let contact = try phone.model.accept(try ContactCodec.read(try ContactCodec.code(for: friend), source: .scannedInPerson))
        try await phone.model.backUp(passphrase: "orbit velvet candle ripple", checkingExisting: false)
        try phone.model.setBlocked(contact, true)
        #expect(phone.model.contact(id: contact.id)?.isBlocked == true)
        guard case .outOfDate = phone.model.backupStatus else { Issue.record("status \(phone.model.backupStatus)"); return }
    }
}

@Suite struct ReportEmailTests {
    private var messages: [ReportEmail.Line] {
        (1...25).map { i in
            ReportEmail.Line(sentAt: Date(timeIntervalSince1970: 1_800_000_000 + Double(i)), sender: "Νίκος", text: "message \(i)")
        }
    }

    @Test func noMessageContentUnlessChosen() throws {
        let subject = ReportEmail.Subject(contactName: "Νίκος", fingerprint: "ABCD 1234", chatTitle: nil)
        let email = ReportEmail.make(to: "support@example.com", about: subject, messages: nil, appVersion: "1.0.0 (2)")
        #expect(email.subject == "Report: Νίκος")
        #expect(email.body.contains("ABCD 1234") && email.body.contains("1.0.0 (2)"))
        #expect(email.body.contains("No messages are included."))
        #expect(!email.body.contains("message 1"))

        let url = try #require(email.url)
        #expect(url.scheme == "mailto")
        #expect(url.absoluteString.hasPrefix("mailto:support@example.com?subject="))
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(items.first { $0.name == "body" }?.value == email.body)
    }

    @Test func chosenMessagesAreTheLastTwenty() {
        let email = ReportEmail.make(to: "support@example.com", about: .init(contactName: "Νίκος"), messages: messages,
                                     appVersion: "1.0.0 (2)")
        #expect(email.body.contains("Νίκος: message 25"))
        #expect(email.body.contains("Νίκος: message 6"))
        #expect(!email.body.contains("message 5\n") && !email.body.hasSuffix("message 5"))
        #expect(email.body.components(separatedBy: "\n").filter { $0.hasPrefix("[") }.count == ReportEmail.messageLimit)
    }

    @Test func noAddressNoLink() {
        #expect(ReportEmail.make(to: "", about: .init(chatTitle: "Family"), messages: nil, appVersion: "1").url == nil)
    }
}
