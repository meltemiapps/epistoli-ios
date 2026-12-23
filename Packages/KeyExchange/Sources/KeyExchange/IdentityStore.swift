import Foundation
import OSLog
import Security
import EpistoliCore
import SealedCrypto
import SealedStorage

/// Our own identity: the OpenPGP key pair plus what we show in "My code".
public struct Identity: Sendable {
    public let displayName: String
    public let address: TransportAddress
    /// Our random mailbox ID, shown in "My code". Invitations to new chats are left for us under it.
    public let mailbox: MailboxID
    public let privateKey: PGPPrivateKey
    public let publicKey: PGPPublicKey

    public var fingerprint: Fingerprint { publicKey.fingerprint }
}

public enum IdentityError: Error, Equatable, Sendable {
    case emptyName
    case corruptProfile
}

/// Keeps the identity private key exactly like the database key: in the Keychain
/// (`WhenUnlockedThisDeviceOnly`, never synced), wrapped by the Secure Enclave P-256 key
/// (a software key on the simulator). The private key is never written to the database,
/// to files, to logs or into any export; "My code" carries only the public key.
///
/// The only copy that leaves the device is the passphrase-encrypted key backup (`KeyBackup`).
public struct IdentityStore: Sendable {
    /// Keychain account holding the wrapped private key.
    public static let keyAccount = "identity-key.wrapped"
    /// Keychain account holding the display name and address (not secret; kept next to the key
    /// so the pair survives together).
    public static let profileAccount = "identity-profile"

    /// Keychain account holding earlier private keys, each wrapped like the current one. Only
    /// `rotateKey` writes it (docs/LINKED_DEVICES.md, "Unlinking").
    public static let previousKeysAccount = "identity-key.previous"
    /// How many earlier keys are kept.
    public static let maxPreviousKeys = 5

    /// The OpenPGP user ID of every identity key. The person's name is carried in the contact code
    /// and the profile instead, so the key reveals no name, renaming never needs a new key, and the
    /// QR code stays small (a Greek name would otherwise be stored twice, at 2 bytes per letter).
    public static let keyUserID = "-"

    private static let log = Logger(subsystem: "KeyExchange", category: "identity")

    private let store: any SecretStore
    private let wrapper: any KeyWrapper

    public init(store: any SecretStore, wrapper: any KeyWrapper) {
        self.store = store
        self.wrapper = wrapper
    }

    private struct Profile: Codable {
        var displayName: String
        var address: String
        /// Missing in profiles from builds before section 5; `load()` then adds one.
        var mailbox: MailboxID?
    }

    /// The stored identity, or `nil` before onboarding.
    public func load() throws -> Identity? {
        guard let wrapped = try store.data(for: Self.keyAccount),
              let profileData = try store.data(for: Self.profileAccount) else { return nil }
        let privateKey = PGPPrivateKey(data: try wrapper.unwrap(wrapped))
        guard let profile = try? JSONDecoder().decode(Profile.self, from: profileData),
              let address = TransportAddress(rawValue: profile.address) else { throw IdentityError.corruptProfile }
        var mailbox = profile.mailbox
        if mailbox == nil {
            mailbox = .random()
            try store.set(try JSONEncoder().encode(Profile(displayName: profile.displayName, address: profile.address, mailbox: mailbox)),
                          for: Self.profileAccount)
        }
        return Identity(displayName: profile.displayName, address: address, mailbox: mailbox!,
                        privateKey: privateKey, publicKey: try SealedCrypto.publicKey(of: privateKey))
    }

    /// Creates a new key pair and a new loopback address (section 4). Replaces any existing identity.
    public func create(displayName: String) throws -> Identity {
        try create(displayName: displayName, address: try Self.newLoopbackAddress())
    }

    /// Creates a new key pair for a given address, for example `icloud:<user record name>` from
    /// the CloudKit transport (section 5). Replaces any existing identity.
    public func create(displayName: String, address: TransportAddress) throws -> Identity {
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw IdentityError.emptyName }
        return try save(name: name, address: address, mailbox: .random(), privateKey: SealedCrypto.generateIdentity(name: Self.keyUserID))
    }

    /// A new key pair for the same name and address: what a contact sees when someone gets a new
    /// phone. Used by the Debug-only "Simulate new phone" setting to test the key-change warning.
    public func replaceKey(of identity: Identity) throws -> Identity {
        try save(name: identity.displayName, address: identity.address, mailbox: identity.mailbox,
                 privateKey: SealedCrypto.generateIdentity(name: Self.keyUserID))
    }

    /// "Unlink and change my key": a new key for the same name, address and mailbox. The old one is
    /// kept, to read messages from people who haven't got the new one yet, never to sign or to
    /// check a signature. It is saved first, so no failure can lose a key.
    public func rotateKey(of identity: Identity) throws -> Identity {
        var previous = try wrappedPreviousKeys()
        previous.append(try wrapper.wrap(identity.privateKey.data))
        try store.set(try JSONEncoder().encode(Array(previous.suffix(Self.maxPreviousKeys))), for: Self.previousKeysAccount)
        return try replaceKey(of: identity)
    }

    /// Earlier private keys, newest first.
    public func previousKeys() throws -> [PGPPrivateKey] {
        try wrappedPreviousKeys().reversed().map { PGPPrivateKey(data: try wrapper.unwrap($0)) }
    }

    /// Forgets earlier keys: after a restore or a link, they belong to another identity.
    public func clearPreviousKeys() throws { try store.delete(Self.previousKeysAccount) }

    private func wrappedPreviousKeys() throws -> [Data] {
        guard let data = try store.data(for: Self.previousKeysAccount) else { return [] }
        return try JSONDecoder().decode([Data].self, from: data)
    }

    /// Stores an identity from a key backup, wrapped by this device's Secure Enclave key. The
    /// fingerprint, mailbox and address stay the same, so contacts see no key change.
    public func restore(displayName: String, address: TransportAddress, mailbox: MailboxID, privateKey: PGPPrivateKey) throws -> Identity {
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw IdentityError.emptyName }
        return try save(name: name, address: address, mailbox: mailbox, privateKey: privateKey)
    }

    /// Changes the name shown in "My code". The key stays the same.
    public func rename(_ identity: Identity, to displayName: String) throws -> Identity {
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw IdentityError.emptyName }
        try store.set(try JSONEncoder().encode(Profile(displayName: name, address: identity.address.rawValue, mailbox: identity.mailbox)),
                      for: Self.profileAccount)
        return Identity(displayName: name, address: identity.address, mailbox: identity.mailbox, privateKey: identity.privateKey, publicKey: identity.publicKey)
    }

    private func save(name: String, address: TransportAddress, mailbox: MailboxID, privateKey: PGPPrivateKey) throws -> Identity {
        let publicKey = try SealedCrypto.publicKey(of: privateKey)
        try store.set(try wrapper.wrap(privateKey.data), for: Self.keyAccount)
        try store.set(try JSONEncoder().encode(Profile(displayName: name, address: address.rawValue, mailbox: mailbox)), for: Self.profileAccount)
        // Only public information is ever logged.
        Self.log.info("Stored identity key \(publicKey.fingerprint.hex, privacy: .public)")
        return Identity(displayName: name, address: address, mailbox: mailbox, privateKey: privateKey, publicKey: publicKey)
    }

    /// A random mailbox on the loopback transport (section 4). Section 5 adds iCloud addresses.
    static func newLoopbackAddress() throws -> TransportAddress {
        var bytes = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else { throw SealedStorageError.randomFailed(status) }
        return TransportAddress(scheme: "loopback", value: bytes.map { String(format: "%02x", $0) }.joined())!
    }
}
