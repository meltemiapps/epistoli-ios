import CryptoKit
import Foundation
import EpistoliCore
import SealedCrypto
import SealedStorage

// Encrypted key backup: the identity and the contact list, sealed with a passphrase the person
// chooses (or is offered), and stored in their own iCloud private database (docs/CLOUDKIT.md,
// "Key backup"). A new or reset phone restores the same key, mailbox and address, so contacts see
// no key change and nobody re-scans. Message history is not included.

/// Everything a backup holds. It exists in plaintext only in memory, never on disk.
public struct KeyBackupContents: Codable, Equatable, Sendable {
    public static let version = 1

    public var v: Int
    public var displayName: String
    public var address: String
    public var mailbox: MailboxID
    /// Binary OpenPGP private key packets.
    public var privateKey: Data
    public var contacts: [BackupContact]
    public var createdAt: Date

    public init(identity: Identity, contacts: [Contact], now: Date = Date()) {
        v = Self.version
        displayName = identity.displayName
        address = identity.address.rawValue
        mailbox = identity.mailbox
        privateKey = identity.privateKey.data
        self.contacts = contacts.sorted { $0.id.uuidString < $1.id.uuidString }.map(BackupContact.init)
        createdAt = now
    }

    /// The contacts as the app stores them.
    public func restoredContacts() throws -> [Contact] {
        try contacts.map { try $0.contact() }
    }

    /// A digest of everything in the backup except the private key and the date. Equal digests
    /// mean the backup is up to date. Built from public information only, so it can be kept on
    /// the phone next to the backup date.
    public var stateDigest: String {
        var copy = self
        copy.privateKey = Data()
        copy.createdAt = Date(timeIntervalSince1970: 0)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = (try? encoder.encode(copy)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

public struct BackupContact: Codable, Equatable, Sendable {
    public var id: UUID
    public var displayName: String
    public var address: String
    public var mailbox: MailboxID?
    public var keyChangedAt: Date?
    public var blockedAt: Date?
    public var keys: [BackupKey]

    init(_ contact: Contact) {
        id = contact.id
        displayName = contact.displayName
        address = contact.address.rawValue
        mailbox = contact.mailbox
        keyChangedAt = contact.keyChangedAt
        blockedAt = contact.blockedAt
        keys = contact.keys.map(BackupKey.init)
    }

    func contact() throws -> Contact {
        guard let address = TransportAddress(rawValue: address), !keys.isEmpty else { throw KeyBackupError.damaged }
        return Contact(id: id, displayName: displayName, address: address, keys: keys.map(\.key), keyChangedAt: keyChangedAt,
                       mailbox: mailbox, blockedAt: blockedAt)
    }
}

public struct BackupKey: Codable, Equatable, Sendable {
    public var fingerprint: String
    public var publicKey: Data
    public var source: KeySource
    public var firstSeen: Date
    public var replacedAt: Date?

    init(_ key: ContactKey) {
        fingerprint = key.fingerprint
        publicKey = key.publicKey
        source = key.source
        firstSeen = key.firstSeen
        replacedAt = key.replacedAt
    }

    var key: ContactKey {
        ContactKey(fingerprint: fingerprint, publicKey: publicKey, source: source, firstSeen: firstSeen, replacedAt: replacedAt)
    }
}

public enum KeyBackupError: Error, Equatable, Sendable {
    /// The passphrase is wrong, or the backup was changed or damaged. OpenPGP's authenticated
    /// encryption can't tell the two apart, and neither can anyone else.
    case wrongPassphraseOrDamaged
    /// Shorter than `Passphrase.minimumLength`.
    case passphraseTooShort
    /// Made by a newer version of the app.
    case unsupportedVersion(Int)
    /// Decrypted, but the contents don't make sense.
    case damaged
    /// Larger than a CloudKit record can hold.
    case tooLarge
    /// There is no backup to update or restore.
    case noBackup
}

public enum KeyBackup {
    /// CloudKit records hold up to 1 MB; stay well below.
    public static let maxBytes = 900 * 1024
    /// The plaintext is padded to a multiple of this, so the size says little about the contact count.
    static let padding = 4096

    /// Encrypts `contents` with the passphrase: OpenPGP, Argon2 (3 passes, 4 lanes, 64 MiB) and
    /// AEAD. Takes about a second on purpose; call it off the main thread.
    public static func seal(_ contents: KeyBackupContents, passphrase: String) throws -> Data {
        let phrase = Passphrase.normalized(passphrase)
        guard Passphrase.isAcceptable(phrase) else { throw KeyBackupError.passphraseTooShort }
        var plaintext = try JSONEncoder().encode(contents)
        // JSON allows trailing whitespace, so padding with spaces keeps it decodable.
        let padded = (plaintext.count / padding + 1) * padding
        plaintext.append(contentsOf: [UInt8](repeating: 0x20, count: padded - plaintext.count))
        let sealed = try SealedCrypto.encrypt(plaintext, passphrase: phrase)
        guard sealed.count <= maxBytes else { throw KeyBackupError.tooLarge }
        return sealed
    }

    /// Decrypts and checks a backup. Never returns contents that failed authentication.
    public static func open(_ sealed: Data, passphrase: String) throws -> KeyBackupContents {
        let plaintext: Data
        do {
            plaintext = try SealedCrypto.decrypt(sealed, passphrase: Passphrase.normalized(passphrase))
        } catch {
            throw KeyBackupError.wrongPassphraseOrDamaged
        }
        struct Version: Decodable { let v: Int }
        guard let version = try? JSONDecoder().decode(Version.self, from: plaintext) else { throw KeyBackupError.damaged }
        guard version.v == KeyBackupContents.version else { throw KeyBackupError.unsupportedVersion(version.v) }
        guard let contents = try? JSONDecoder().decode(KeyBackupContents.self, from: plaintext),
              TransportAddress(rawValue: contents.address) != nil,
              (try? SealedCrypto.publicKey(of: PGPPrivateKey(data: contents.privateKey))) != nil else {
            throw KeyBackupError.damaged
        }
        return contents
    }

    /// Restores a backup on this phone: the identity key is wrapped again by this device's Secure
    /// Enclave key, and the contact list replaces any contacts here. The fingerprint, mailbox and
    /// address are the same as on the old phone.
    @discardableResult
    public static func restore(_ contents: KeyBackupContents, identities: IdentityStore, contacts: ContactStore) throws -> Identity {
        guard let address = TransportAddress(rawValue: contents.address) else { throw KeyBackupError.damaged }
        let restoredContacts = try contents.restoredContacts()
        let identity = try identities.restore(displayName: contents.displayName, address: address, mailbox: contents.mailbox,
                                              privateKey: PGPPrivateKey(data: contents.privateKey))
        try contacts.replaceAll(with: restoredContacts)
        return identity
    }
}

/// Backup passphrases: at least 12 characters, or 6 words from the EFF large wordlist
/// (7,776 words, about 77.5 bits). The passphrase is never stored.
public enum Passphrase {
    public static let minimumLength = 12
    public static let generatedWordCount = 6

    /// What is actually used: surrounding spaces removed, Unicode in composed form (so a Greek
    /// accented letter typed two ways is the same passphrase).
    public static func normalized(_ passphrase: String) -> String {
        passphrase.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
    }

    public static func isAcceptable(_ passphrase: String) -> Bool {
        normalized(passphrase).count >= minimumLength
    }

    /// The EFF large wordlist, bundled with this package.
    public static let words: [String] = {
        guard let url = Bundle.module.url(forResource: "eff_large_wordlist", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map(String.init)
    }()

    /// Six random words separated by spaces, chosen with the system's secure random generator.
    public static func generate() -> String {
        var rng = SystemRandomNumberGenerator()
        return generate(using: &rng)
    }

    static func generate<R: RandomNumberGenerator>(using rng: inout R) -> String {
        precondition(words.count == 7776, "wordlist missing")
        return (0..<generatedWordCount).map { _ in words[Int.random(in: 0..<words.count, using: &rng)] }.joined(separator: " ")
    }
}

/// Where the sealed backup lives: the iCloud private database (`CloudKitKeyBackupStore` in
/// Messaging), or a folder for simulators and tests.
public protocol KeyBackupStore: Sendable {
    /// The sealed backup, or `nil` if there is none.
    func fetch() async throws -> Data?
    /// Saves the sealed backup, replacing any earlier one.
    func save(_ sealed: Data) async throws
    func delete() async throws
}

/// A backup in a folder: the loopback transport's shared folder, so a second simulator can
/// restore what the first backed up (Checkpoint F).
public struct FolderKeyBackupStore: KeyBackupStore {
    public let file: URL

    public init(folder: URL) {
        file = folder.appendingPathComponent("KeyBackup.pgp")
    }

    public func fetch() async throws -> Data? {
        FileManager.default.fileExists(atPath: file.path) ? try Data(contentsOf: file) : nil
    }

    public func save(_ sealed: Data) async throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try sealed.write(to: file, options: .atomic)
    }

    public func delete() async throws {
        try? FileManager.default.removeItem(at: file)
    }
}

/// What this phone knows about its backup: when it was made and a digest of what it held. Public
/// information only (see `KeyBackupContents.stateDigest`); kept in the Keychain next to the key.
public struct KeyBackupLedger: Sendable {
    public static let account = "key-backup.state"

    private struct Entry: Codable {
        var date: Date
        var digest: String
    }

    public enum Status: Equatable, Sendable {
        case none
        case upToDate(Date)
        /// Contacts or keys changed after the last backup.
        case outOfDate(Date)
    }

    private let store: any SecretStore

    public init(store: any SecretStore) {
        self.store = store
    }

    public func record(_ contents: KeyBackupContents, at date: Date = Date()) throws {
        try store.set(try JSONEncoder().encode(Entry(date: date, digest: contents.stateDigest)), for: Self.account)
    }

    public func clear() throws {
        try store.delete(Self.account)
    }

    public func status(of current: KeyBackupContents) -> Status {
        guard let data = try? store.data(for: Self.account),
              let entry = try? JSONDecoder().decode(Entry.self, from: data) else { return .none }
        return entry.digest == current.stateDigest ? .upToDate(entry.date) : .outOfDate(entry.date)
    }
}
