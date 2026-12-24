import CryptoKit
import Foundation
import EpistoliCore
import KeyExchange
import SealedCrypto
import SealedStorage

// Linking a new device by QR code (docs/LINKED_DEVICES.md, "Pairing protocol").
//
// 1. The new device makes a one-time X25519 key and a random number. It shows the public key and a
//    hash of the number as a QR code (`LinkCode`).
// 2. The phone scans it, makes its own one-time key and leaves the public half in the account's
//    private database.
// 3. The new device takes the first answer it sees, and only then reveals its number there.
// 4. Both work out the same six digits from the two keys and the number. The person compares them
//    and approves on the phone. Whoever swaps a key has to do so before the number is known, so
//    they get one blind guess.
// 5. The phone encrypts the identity, contacts and recent messages with the shared secret and
//    leaves them in the private database. The new device opens them and deletes every item.

public enum LinkError: Error, Equatable, Sendable {
    case notALinkCode
    case unsupportedVersion
    /// Older than ten minutes, or the devices' clocks differ too much.
    case expired
    /// This code was scanned before, here or on another device.
    case alreadyUsed
    case differentAccount
    /// The other device cancelled, or something else answered. Start again.
    case interrupted
    /// The new device didn't react to the phone's answer.
    case noAnswer
    /// The connection failed while the key was being sent. The device was removed again.
    case notSent
    /// The contacts and chats don't fit in one iCloud record. Nothing was sent.
    case tooLarge
    case damaged
}

/// Shared by both sides.
enum LinkSecrets {
    static func accountTag(id: Data, account: String) -> Data {
        Data(SHA256.hash(data: Data("link-account".utf8) + id + Data(account.utf8)).prefix(8))
    }

    static func helloName(_ code: LinkCode) -> String { "link-" + hex(code.id) + "-hello" }
    static func numberName(_ code: LinkCode) -> String { "link-" + hex(code.id) + "-number" }
    static func packageName(_ code: LinkCode) -> String { "link-" + hex(code.id) + "-package" }

    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    struct Session {
        let key: SymmetricKey
        let digits: String
        let transcript: Data
    }

    static func commitment(to number: Data) -> Data { Data(SHA256.hash(data: Data("link-number".utf8) + number)) }

    /// Both one-time keys, everything in the QR code and the number go into the secret and the digits.
    static func session(secret: SharedSecret, code: LinkCode, phoneKey: Data, number: Data) -> Session {
        let transcript = Data(SHA256.hash(data: Data("link-v1".utf8) + code.binary + phoneKey + number))
        let key = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: transcript, sharedInfo: Data("package".utf8), outputByteCount: 32)
        let check = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: transcript, sharedInfo: Data("digits".utf8), outputByteCount: 8)
        let number = check.withUnsafeBytes { $0.reduce(UInt64(0)) { $0 << 8 | UInt64($1) } } % 1_000_000
        let digits = String(format: "%06d", Int(number))
        return Session(key: key, digits: digits.prefix(3) + " " + digits.suffix(3), transcript: transcript)
    }
}

private struct LinkHello: Codable {
    var v = 1
    var publicKey: Data
}

// MARK: - What is handed over

struct HistoryMessage: Codable, Equatable {
    var id: UUID
    var conversation: ConversationID
    var sender: TransportAddress
    var lamport: UInt64
    var sentAt: Date
    var pgp: Bool
    var content: MessageContent
}

/// The identity, contacts, device list, chats and recent messages. In plaintext only in memory.
public struct LinkPackage: Codable, Equatable, Sendable {
    static let version = 1
    /// The most room messages get. Less if everything else needs it, in one CloudKit record.
    static let messageBudget = 400 * 1024

    var v = LinkPackage.version
    public var identity: KeyBackupContents
    var contactChanges: [String: Double]
    var deleted: [String: Double]
    var devices: [LinkedDevice]
    var chats: [SyncChat]
    /// The newest messages that fit, without attached files.
    var messages: [HistoryMessage]
    var read: [UUID]
    /// Not every message fitted: older ones that arrive from iCloud count as read.
    var readBefore: Date?
    /// Where each chat's messages are (`Transport.places`).
    var places: Data?
    /// The phone's key backup, if there is one: the new device shares it.
    public var backup: Backup?

    public struct Backup: Codable, Equatable, Sendable {
        public var date: Date
        public var isCurrent: Bool
        public init(date: Date, isCurrent: Bool) { self.date = date; self.isCurrent = isCurrent }
    }

    /// - Parameter devices: every linked device, the new one included.
    init(identity: Identity, contacts: ContactStore, conversations: ConversationStore, devices: [LinkedDevice], places: Data?,
         backup: Backup?, now: Date) throws {
        let snapshot = try contacts.syncSnapshot()
        self.identity = KeyBackupContents(identity: identity, contacts: snapshot.contacts.map(\.contact), now: now)
        contactChanges = Dictionary(snapshot.contacts.map { ($0.contact.address.rawValue, $0.changed) }, uniquingKeysWith: max)
        deleted = snapshot.deleted
        self.devices = devices
        self.places = places
        self.backup = backup
        let all = try conversations.conversations()
        chats = all.map(SyncChat.init)
        messages = []
        read = []
        var room = min(Self.messageBudget, PrivateStoreLimits.maxBytes - (try WireJSON.encoder.encode(self).count) - 1024)
        for message in try all.flatMap({ try conversations.messages(in: $0.id) }).sorted(by: { $0.sentAt > $1.sentAt }) {
            let item = HistoryMessage(id: message.id, conversation: message.conversation, sender: message.sender, lamport: message.lamport,
                                      sentAt: message.sentAt, pgp: message.pgp, content: message.content)
            room -= try WireJSON.encoder.encode(item).count + 1 + 39   // and its ID in `read`
            guard room > 0 else { readBefore = messages.last?.sentAt ?? now; break }
            messages.append(item)
        }
        let included = Set(messages.map(\.id))
        read = try conversations.readMessages(limit: .max).filter(included.contains)
    }

    /// Puts everything in place on the new device: the key is wrapped by this device's own Secure
    /// Enclave key. If it stops halfway, `SyncStore.isInstalling` stays true and the copy must be
    /// erased: it holds the key but would never be told that it was unlinked.
    @discardableResult
    public func install(as device: UUID, identities: IdentityStore, contacts: ContactStore, conversations: ConversationStore,
                        store: SyncStore, now: Date = Date()) throws -> Identity {
        guard let address = TransportAddress(rawValue: identity.address) else { throw LinkError.damaged }
        try store.reset()
        try store.setInstalling(true)
        let restored = try KeyBackup.restore(identity, identities: identities, contacts: contacts)
        for contact in try contacts.all() {
            if let changed = contactChanges[contact.address.rawValue] { try contacts.merge(contact, changed: changed, now: now) }
        }
        for (address, time) in deleted {
            if let address = TransportAddress(rawValue: address) { try contacts.mergeDeletion(of: address, at: time) }
        }
        for chat in chats where try conversations.conversation(chat.id) == nil {
            try conversations.create(chat.id, title: chat.title, members: chat.members, now: now)
            try conversations.adopt(chat.id, pgp: chat.pgp, lamport: chat.lamport)
        }
        for item in messages.sorted(by: { $0.sentAt < $1.sentAt }) where try conversations.conversation(item.conversation) != nil {
            try conversations.insert(ChatMessage(id: item.id, conversation: item.conversation, sender: item.sender, outgoing: item.sender == address,
                                                 lamport: item.lamport, sentAt: item.sentAt, pgp: item.pgp, content: item.content), now: item.sentAt)
        }
        try conversations.markRead(elsewhere: read, limit: .max)
        try conversations.setReadBefore(readBefore)
        try store.setPlaces(places)
        try store.setThisDevice(device)
        for device in devices { try store.merge(device) }
        try store.setInstalling(false)
        return restored
    }
}

// MARK: - The new device

/// The new device's side. The one-time private key lives only in this object: cancelling, or
/// finishing, forgets it, and the QR code is then worthless.
public actor NewDeviceLink {
    public enum Step: Equatable, Sendable {
        /// Showing the QR code; nobody has scanned it yet.
        case waiting
        /// Scanned: compare these digits with the phone's.
        case compare(String)
        case received(LinkPackage)
    }

    public nonisolated let code: LinkCode
    /// This device's ID in the list of linked devices.
    public nonisolated let device: UUID
    private let oneTime: Curve25519.KeyAgreement.PrivateKey
    private let store: any PrivateStore
    private let now: @Sendable () -> Date
    private let number: Data
    private var phoneKey: Data?
    private var isRevealed = false
    private var isFinished = false

    /// Throws `TransportError.accountUnavailable` when the device isn't signed in to iCloud.
    public init(deviceName: String, kind: LinkCode.Device, store: any PrivateStore, now: @escaping @Sendable () -> Date = Date.init) async throws {
        let account = try await store.accountID()
        oneTime = Curve25519.KeyAgreement.PrivateKey()
        let id = UUID()
        device = id
        let bytes = withUnsafeBytes(of: id.uuid) { Data($0) }
        number = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        code = LinkCode(id: bytes, publicKey: oneTime.publicKey.rawRepresentation, commitment: LinkSecrets.commitment(to: number), created: now(),
                        accountTag: LinkSecrets.accountTag(id: bytes, account: account), device: kind, deviceName: deviceName)
        self.store = store
        self.now = now
    }

    /// Looks for the phone's answer. Call it about once a second.
    public func check() async throws -> Step {
        guard !isFinished else { throw LinkError.interrupted }
        guard now().timeIntervalSince(code.created) <= LinkCode.lifetime else { await cancel(); throw LinkError.expired }
        guard let data = try await store.get(LinkSecrets.helloName(code)) else {
            if phoneKey == nil { return .waiting }
            await cancel()
            throw LinkError.interrupted   // the phone said the digits don't match, or gave up
        }
        guard let hello = try? JSONDecoder().decode(LinkHello.self, from: data), hello.v == 1 else { await cancel(); throw LinkError.damaged }
        // The first answer counts. A different one later means somebody else is answering.
        if let phoneKey, phoneKey != hello.publicKey { await cancel(); throw LinkError.interrupted }
        guard let theirs = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: hello.publicKey),
              let secret = try? oneTime.sharedSecretFromKeyAgreement(with: theirs) else { await cancel(); throw LinkError.damaged }
        phoneKey = hello.publicKey
        // Only now, with the answer fixed, may anyone know the number.
        if !isRevealed { try await store.put(number, name: LinkSecrets.numberName(code)); isRevealed = true }
        let session = LinkSecrets.session(secret: secret, code: code, phoneKey: hello.publicKey, number: number)
        guard let sealed = try await store.get(LinkSecrets.packageName(code)) else { return .compare(session.digits) }
        guard let box = try? ChaChaPoly.SealedBox(combined: sealed),
              let plain = try? ChaChaPoly.open(box, using: session.key, authenticating: session.transcript),
              let package = try? WireJSON.decoder.decode(LinkPackage.self, from: plain), package.v == LinkPackage.version,
              package.devices.contains(where: { $0.id == device && !$0.isRemoved }) else {
            await cancel()
            throw LinkError.damaged
        }
        return .received(package)
    }

    /// After installing, or to give up: removes every item and makes the code useless.
    public func cancel() async {
        isFinished = true
        try? await store.delete(LinkSecrets.packageName(code))
        try? await store.delete(LinkSecrets.numberName(code))
        try? await store.delete(LinkSecrets.helloName(code))
    }
}

// MARK: - The phone

/// The phone has answered a code and waits for the new device's number. Neither side has digits yet.
public struct PhoneAnswer: Sendable {
    public let code: LinkCode
    fileprivate let oneTime: Curve25519.KeyAgreement.PrivateKey
    fileprivate let secret: SharedSecret
    fileprivate let store: any PrivateStore
    fileprivate let now: @Sendable () -> Date

    private init(_ other: PhoneAnswer, store: any PrivateStore) {
        code = other.code; oneTime = other.oneTime; secret = other.secret; now = other.now
        self.store = store
    }

    fileprivate init(code: LinkCode, oneTime: Curve25519.KeyAgreement.PrivateKey, secret: SharedSecret, store: any PrivateStore, now: @escaping @Sendable () -> Date) {
        self.code = code; self.oneTime = oneTime; self.secret = secret; self.store = store; self.now = now
    }

    /// The same answer over another connection, for tests of a failing one.
    func over(_ store: any PrivateStore) -> PhoneAnswer { PhoneAnswer(self, store: store) }

    /// `nil` until the new device has seen the answer. Call it about once a second.
    public func check() async throws -> PhoneLink? {
        guard now().timeIntervalSince(code.created) <= LinkCode.lifetime else { await cancel(); throw LinkError.expired }
        guard let number = try await store.get(LinkSecrets.numberName(code)) else {
            guard try await store.get(LinkSecrets.helloName(code)) != nil else { throw LinkError.interrupted }   // it gave up
            return nil
        }
        guard LinkSecrets.commitment(to: number) == code.commitment else { await cancel(); throw LinkError.damaged }
        let session = LinkSecrets.session(secret: secret, code: code, phoneKey: oneTime.publicKey.rawRepresentation, number: number)
        return PhoneLink(code: code, key: oneTime.publicKey.rawRepresentation, session: session, store: store, now: now)
    }

    /// Waits for the new device, which looks about once a second while its code is on screen.
    public func wait(every interval: Duration = .seconds(1), limit: Int = 45) async throws -> PhoneLink {
        for _ in 0..<limit {
            do {
                if let link = try await check() { return link }
                try await Task.sleep(for: interval)
            } catch {
                // The person left the screen. From a task of its own, which isn't cancelled.
                if Task.isCancelled { await Task { await cancel() }.value }
                throw error
            }
        }
        await cancel()
        throw LinkError.noAnswer
    }

    /// The new device is told by the answer disappearing.
    public func cancel() async { try? await store.delete(LinkSecrets.helloName(code)) }
}

/// The phone's side: from a scanned code to sending the key. Nothing secret leaves this device
/// before `approve`.
public final class PhoneLink: Sendable {
    public let code: LinkCode
    /// Compare with the new device's.
    public let digits: String
    /// The new device's ID in the list of linked devices.
    public let device: UUID
    private let key: Data
    private let session: LinkSecrets.Session
    private let store: any PrivateStore
    private let now: @Sendable () -> Date

    fileprivate init(code: LinkCode, key: Data, session: LinkSecrets.Session, store: any PrivateStore, now: @escaping @Sendable () -> Date) {
        self.code = code
        self.key = key
        device = code.id.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        self.session = session
        digits = session.digits
        self.store = store
        self.now = now
    }

    /// Checks a scanned code and answers it. Both devices can show the digits once the new device has seen the answer.
    public static func start(scanned text: String, store: any PrivateStore, used: SyncStore,
                             now: @escaping @Sendable () -> Date = Date.init) async throws -> PhoneAnswer {
        let code: LinkCode
        do { code = try LinkCode(text: text) } catch {
            switch error {
            case .notALinkCode: throw LinkError.notALinkCode
            case .unsupportedVersion: throw LinkError.unsupportedVersion
            case .malformed: throw LinkError.damaged
            }
        }
        let age = now().timeIntervalSince(code.created)
        guard age <= LinkCode.lifetime, age >= -LinkCode.clockTolerance else { throw LinkError.expired }
        guard code.accountTag == LinkSecrets.accountTag(id: code.id, account: try await store.accountID()) else { throw LinkError.differentAccount }
        let hello = LinkSecrets.helloName(code), package = LinkSecrets.packageName(code)
        guard try await store.get(hello) == nil, try await store.get(package) == nil else { throw LinkError.alreadyUsed }
        // Remembered here before anything is sent, so the same code can never be used again.
        guard try used.use(linkCode: LinkSecrets.hex(code.id), at: now()) else { throw LinkError.alreadyUsed }

        let key = Curve25519.KeyAgreement.PrivateKey()
        guard let theirs = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: code.publicKey),
              let secret = try? key.sharedSecretFromKeyAgreement(with: theirs) else { throw LinkError.damaged }
        try await store.put(try JSONEncoder().encode(LinkHello(publicKey: key.publicKey.rawRepresentation)), name: hello)
        return PhoneAnswer(code: code, oneTime: key, secret: secret, store: store, now: now)
    }

    /// The digits don't match, or the person changed their mind. The new device is told by the
    /// answer disappearing.
    public func cancel() async { try? await store.delete(LinkSecrets.helloName(code)) }

    /// The person confirmed that both devices show the same digits: sends the key, sealed for the
    /// new device alone, and adds it to the list.
    /// - Parameters:
    ///   - confirmed: the digits the person confirmed.
    ///   - thisName, thisKind: how this device appears in the list, if it isn't there yet.
    ///   - places, backup: see `LinkPackage`.
    public func approve(confirmed: String, identity: Identity, contacts: ContactStore, conversations: ConversationStore,
                        devices: SyncStore, thisName: String, thisKind: LinkCode.Device, places: Data? = nil, backup: LinkPackage.Backup? = nil) async throws {
        guard confirmed == digits else { await cancel(); throw LinkError.interrupted }
        guard now().timeIntervalSince(code.created) <= LinkCode.lifetime else { await cancel(); throw LinkError.expired }
        // The new device takes our answer away when it gives up: then nobody is waiting for the key.
        do {
            let hello = try await store.get(LinkSecrets.helloName(code)).flatMap { try? JSONDecoder().decode(LinkHello.self, from: $0) }
            guard hello?.publicKey == key else { throw LinkError.interrupted }
        } catch { await cancel(); throw error }
        let me = try devices.thisDevice()
        var list = try devices.devices()
        if !list.contains(where: { $0.id == me }) { list.append(LinkedDevice(id: me, name: thisName, kind: thisKind, linkedAt: now())) }
        var new = LinkedDevice(id: device, name: code.deviceName, kind: code.device, linkedAt: now())
        let package = try LinkPackage(identity: identity, contacts: contacts, conversations: conversations, devices: list + [new],
                                      places: places, backup: backup, now: now())
        let sealed = try ChaChaPoly.seal(try WireJSON.encoder.encode(package), using: session.key, authenticating: session.transcript).combined
        guard sealed.count <= PrivateStoreLimits.maxBytes else { await cancel(); throw LinkError.tooLarge }
        // In the list before the key leaves this device, so whatever happens next it can be seen
        // there and unlinked.
        for device in list + [new] { try devices.merge(device) }
        do {
            try await store.put(sealed, name: LinkSecrets.packageName(code))
        } catch {
            // It may have arrived all the same, and may have been opened already. Take it back, and
            // remove the device: if it did get the key, it erases it when it next syncs.
            try? await store.delete(LinkSecrets.packageName(code))
            await cancel()
            new.removedAt = now().timeIntervalSince1970
            try await DatabaseSuspension.shared.retrying { [new] in _ = try devices.merge(new) }
            throw LinkError.notSent
        }
    }
}
