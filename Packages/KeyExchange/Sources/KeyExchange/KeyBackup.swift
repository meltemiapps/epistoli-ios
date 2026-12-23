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

    public init(_ contact: Contact) {
        id = contact.id
        displayName = contact.displayName
        address = contact.address.rawValue
        mailbox = contact.mailbox
        keyChangedAt = contact.keyChangedAt
        blockedAt = contact.blockedAt
        keys = contact.keys.map(BackupKey.init)
    }

    public func contact() throws -> Contact {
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

    /// The header in front of the OpenPGP message from 1.0.0 (4): these four bytes, then the
    /// `Passphrase.Normalization` raw value. Backups from builds 2 and 3 have no header: they are
    /// the bare OpenPGP message, which starts with a packet tag (0xC3), never with "E".
    static let magic = Data("EPKB".utf8)

    /// Encrypts `contents` with the passphrase: OpenPGP, Argon2 (3 passes, 4 lanes, 64 MiB) and
    /// AEAD, behind a header naming the passphrase normalisation. Takes about a second on purpose;
    /// call it off the main thread.
    public static func seal(_ contents: KeyBackupContents, passphrase: String) throws -> Data {
        try seal(contents, passphrase: passphrase, normalization: .current)
    }

    /// `.legacy` writes a backup exactly as builds 2 and 3 did (no header); used by tests.
    static func seal(_ contents: KeyBackupContents, passphrase: String, normalization: Passphrase.Normalization) throws -> Data {
        let phrase = Passphrase.normalized(passphrase, normalization)
        guard phrase.count >= Passphrase.minimumLength else { throw KeyBackupError.passphraseTooShort }
        var plaintext = try JSONEncoder().encode(contents)
        // JSON allows trailing whitespace, so padding with spaces keeps it decodable.
        let padded = (plaintext.count / padding + 1) * padding
        plaintext.append(contentsOf: [UInt8](repeating: 0x20, count: padded - plaintext.count))
        let message = try SealedCrypto.encrypt(plaintext, passphrase: phrase)
        let sealed = normalization == .legacy ? message : magic + [normalization.rawValue] + message
        guard sealed.count <= maxBytes else { throw KeyBackupError.tooLarge }
        return sealed
    }

    /// The normalisation named in the header (`.legacy` when there is none) and the OpenPGP message.
    static func unwrap(_ sealed: Data) throws -> (Passphrase.Normalization, Data) {
        guard sealed.starts(with: magic) else { return (.legacy, sealed) }
        let rest = Data(sealed.dropFirst(magic.count))
        guard let raw = rest.first, rest.count > 1 else { throw KeyBackupError.damaged }
        guard let normalization = Passphrase.Normalization(rawValue: raw), normalization != .legacy else {
            throw raw > Passphrase.Normalization.current.rawValue ? KeyBackupError.unsupportedVersion(Int(raw)) : KeyBackupError.damaged
        }
        return (normalization, Data(rest.dropFirst()))
    }

    /// Decrypts and checks a backup. Never returns contents that failed authentication.
    ///
    /// The passphrase is tried in the current form first, then in the legacy form (trim and NFC
    /// only), whatever the header says: backups from builds 2 and 3 keep opening, and one made
    /// with lowercase, single-spaced words also opens when they're typed with capitals or extra spaces.
    public static func open(_ sealed: Data, passphrase: String) throws -> KeyBackupContents {
        let (_, message) = try unwrap(sealed)
        var forms = [Passphrase.normalized(passphrase, .current)]
        let legacy = Passphrase.normalized(passphrase, .legacy)
        if legacy != forms[0] { forms.append(legacy) }
        guard let plaintext = forms.lazy.compactMap({ try? SealedCrypto.decrypt(message, passphrase: $0) }).first else {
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
        try identities.clearPreviousKeys()
        try contacts.replaceAll(with: restoredContacts)
        return identity
    }
}

/// Backup passphrases: at least 12 characters, or 6 words from the EFF large wordlist
/// (7,776 words, about 77.5 bits). The passphrase is never stored.
public enum Passphrase {
    public static let minimumLength = 12
    public static let generatedWordCount = 6

    /// How typed text becomes the passphrase the key is derived from. Stored in the backup's
    /// header (`KeyBackup.magic`), so the rules can change again without stranding old backups.
    public enum Normalization: UInt8, Sendable, CaseIterable {
        /// Builds 1.0.0 (2) and (3): surrounding whitespace removed, Unicode composed (NFC).
        /// iOS autocapitalisation, autocorrect, smart punctuation or a double space change it.
        case legacy = 0
        /// From 1.0.0 (4). Six EFF words: lowercased, NFC, split on any whitespace, line break,
        /// hyphen or dash, and joined with single spaces. Free text: NFC, trimmed, smart quotes
        /// and dashes made ASCII; never lowercased.
        case v1 = 1

        public static let current = Normalization.v1
    }

    /// What is actually used for a new backup (`Normalization.current`).
    public static func normalized(_ passphrase: String) -> String {
        normalized(passphrase, .current)
    }

    public static func normalized(_ passphrase: String, _ normalization: Normalization) -> String {
        switch normalization {
        case .legacy:
            return passphrase.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        case .v1:
            if let words = sixWords(passphrase) { return words.joined(separator: " ") }
            return asciiPunctuation(passphrase.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    public static func isAcceptable(_ passphrase: String) -> Bool {
        normalized(passphrase).count >= minimumLength
    }

    /// Whether two typings are the same passphrase ("Check your words").
    public static func matches(_ typed: String, _ chosen: String) -> Bool {
        normalized(typed) == normalized(chosen)
    }

    /// Whether the text is a six-word passphrase: every word is in the EFF list once lowercased.
    public static func isWordPassphrase(_ passphrase: String) -> Bool {
        sixWords(passphrase) != nil
    }

    /// Whitespace, line breaks, the hyphen and the dashes iOS or a keyboard may put between words.
    static let wordSeparators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-\u{2010}\u{2011}\u{2012}\u{2013}\u{2014}\u{2015}\u{2212}"))

    /// Lowercased, NFC, split on `wordSeparators`. EFF's four hyphenated words (drop-down,
    /// felt-tip, t-shirt, yo-yo) become two parts, so they match however they're typed.
    static func parts(_ passphrase: String) -> [String] {
        passphrase.precomposedStringWithCanonicalMapping.lowercased()
            .components(separatedBy: wordSeparators).filter { !$0.isEmpty }
    }

    /// The parts of a six-word EFF passphrase, or `nil` if the text isn't one.
    static func sixWords(_ passphrase: String) -> [String]? {
        let parts = parts(passphrase)
        guard parts.count >= generatedWordCount, parts.count <= 2 * generatedWordCount,
              wordCounts(parts[...]).contains(generatedWordCount) else { return nil }
        return parts
    }

    /// Every number of list words `parts` can be read as (a hyphenated word takes two parts).
    private static func wordCounts(_ parts: ArraySlice<String>) -> Set<Int> {
        guard let first = parts.first else { return [0] }
        var counts = Set<Int>()
        if wordSet.contains(first) { counts.formUnion(wordCounts(parts.dropFirst()).map { $0 + 1 }) }
        if parts.count >= 2, wordSet.contains(first + "-" + parts[parts.startIndex + 1]) {
            counts.formUnion(wordCounts(parts.dropFirst(2)).map { $0 + 1 })
        }
        return counts
    }

    /// Smart quotes and dashes as plain ASCII. iOS turns "--" into an em dash, so that becomes "--".
    static func asciiPunctuation(_ text: String) -> String {
        var out = ""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\u{2018}", "\u{2019}", "\u{201A}", "\u{201B}", "\u{2032}": out += "'"
            case "\u{201C}", "\u{201D}", "\u{201E}", "\u{201F}", "\u{2033}": out += "\""
            case "\u{2010}", "\u{2011}", "\u{2012}", "\u{2013}", "\u{2212}": out += "-"
            case "\u{2014}", "\u{2015}": out += "--"
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    /// While a word passphrase is typed: the 1-based positions of the words that aren't in the
    /// list. A hyphenated list word counts as one word. The last word is marked only when no
    /// list word starts with it. Empty for text that doesn't look like words (digits or symbols,
    /// one word only, or fewer than half the words in the list), so a free-text passphrase
    /// isn't marked.
    public static func unrecognizedWords(in typed: String) -> [Int] {
        let text = typed.precomposedStringWithCanonicalMapping.lowercased()
        guard text.unicodeScalars.allSatisfy({ wordSeparators.contains($0) || ("a"..."z").contains($0) }) else { return [] }
        let parts = parts(text)
        guard parts.count >= 2 else { return [] }
        var words: [String] = []
        var i = 0
        while i < parts.count {
            let joined = i + 1 < parts.count ? parts[i] + "-" + parts[i + 1] : nil
            if let joined, wordSet.contains(joined) || (i + 2 == parts.count && hyphenated.contains { $0.hasPrefix(joined) }) {
                words.append(joined); i += 2
            } else {
                words.append(parts[i]); i += 1
            }
        }
        // The word still being typed: the last one, unless a space follows it (a hyphen may be
        // the middle of t-shirt).
        let last = text.unicodeScalars.last!
        let typingLast = !CharacterSet.whitespacesAndNewlines.contains(last)
        func mayBecomeAWord(_ word: String) -> Bool {
            Self.words.contains { $0.hasPrefix(last == "-" ? word + "-" : word) }
        }
        // A last word that is already a list word counts as finished ("… rippel pebble").
        let finished = typingLast && !wordSet.contains(words.last!) ? words.dropLast() : words[...]
        guard !finished.isEmpty, finished.filter(wordSet.contains).count * 2 >= finished.count else { return [] }
        return words.indices.filter { index in
            !wordSet.contains(words[index]) && !(typingLast && index == words.count - 1 && mayBecomeAWord(words[index]))
        }.map { $0 + 1 }
    }

    static let hyphenated = words.filter { $0.contains("-") }

    /// The EFF large wordlist, bundled with this package.
    public static let words: [String] = {
        guard let url = Bundle.module.url(forResource: "eff_large_wordlist", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map(String.init)
    }()

    static let wordSet = Set(words)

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

    /// The key changed, so a backup made before holds the wrong one: out of date until the next.
    public func invalidate() throws {
        guard let data = try store.data(for: Self.account),
              var entry = try? JSONDecoder().decode(Entry.self, from: data) else { return }
        entry.digest = ""
        try store.set(try JSONEncoder().encode(entry), for: Self.account)
    }

    public func status(of current: KeyBackupContents) -> Status {
        guard let data = try? store.data(for: Self.account),
              let entry = try? JSONDecoder().decode(Entry.self, from: data) else { return .none }
        return entry.digest == current.stateDigest ? .upToDate(entry.date) : .outOfDate(entry.date)
    }
}
