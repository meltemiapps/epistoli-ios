import CryptoKit
import Foundation
import OSLog
import Synchronization
import EpistoliCore
import KeyExchange
import SealedCrypto
import SealedStorage

/// A chat as linked devices tell each other about it. The messages themselves travel in the chat.
public struct SyncChat: Codable, Equatable, Sendable {
    public var id: ConversationID
    public var title: String?
    public var members: [TransportAddress]
    public var pgp: Bool
    public var lamport: UInt64

    init(_ c: Conversation) {
        id = c.id; title = c.title; members = c.members; pgp = c.pgp; lamport = c.lamport
    }
}

struct SyncContact: Codable, Equatable {
    var contact: BackupContact
    var changed: Double
}

/// Everything one device tells the others: its whole view, so nothing is lost if a device was away.
struct DeviceState: Codable, Equatable {
    static let version = 1
    var v = DeviceState.version
    var device: UUID
    var devices: [LinkedDevice]
    var contacts: [SyncContact]
    var deleted: [String: Double]
    var chats: [SyncChat]
    /// The newest received messages that have been read on this device.
    var read: [UUID]
}

public struct SyncReport: Equatable, Sendable {
    /// Contacts, chats, read state or the device list changed here.
    public var changed = false
    /// A contact changed here, so set-aside messages may be readable now.
    public var contactsChanged = false
    /// Our own state no longer fits in one iCloud record, so the others don't get it.
    public var tooLarge = false
    /// Another device removed this one: the profile must be erased from this device.
    public var unlinked = false
    public init() {}
}

/// Keeps contacts, blocks, read state and the device list in step across linked devices
/// (docs/LINKED_DEVICES.md, "Staying in step").
///
/// Each device writes one item, its complete state, encrypted to and signed with the shared
/// identity key, in the account's private database. The others read it and merge: per contact the
/// later change wins, a read message stays read, and a removal is final. Merging the same states in
/// any order gives the same result everywhere. With no linked device, nothing is written.
///
/// The device list is also written as a small item of its own. However much a contact manages to
/// put into our contacts, removing a device always fits. A removed device finds the request under a
/// name of its own, whichever device removed it and whatever becomes of that one.
public final class SyncEngine: Sendable {
    private static let log = Logger(subsystem: "Messaging", category: "sync")

    private let identity: Identity
    private let contacts: ContactStore
    private let conversations: ConversationStore
    public let store: SyncStore
    private let cloud: any PrivateStore
    private let now: @Sendable () -> Date
    private let turns = Turns()
    private let halted = Mutex(false)
    /// Merged but not reported yet: a pass can be cut short after it.
    private let contactsChanged = Mutex(false)

    public init(identity: Identity, contacts: ContactStore, conversations: ConversationStore, store: SyncStore, cloud: any PrivateStore,
                now: @escaping @Sendable () -> Date = Date.init) {
        self.identity = identity
        self.contacts = contacts
        self.conversations = conversations
        self.store = store
        self.cloud = cloud
        self.now = now
    }

    /// A device's item. The name comes from the private key and the device ID, so it says nothing,
    /// and changes with the key.
    func itemName(_ device: UUID, listOnly: Bool = false) -> String { itemName(device, suffix: listOnly ? "-list" : "") }

    /// Where a device finds the request to erase itself.
    func removalName(_ device: UUID) -> String { itemName(device, suffix: "-removed") }

    private func itemName(_ device: UUID, suffix: String) -> String {
        let key = SymmetricKey(data: SHA256.hash(data: Data("device-items".utf8) + identity.privateKey.data))
        let mac = HMAC<SHA256>.authenticationCode(for: Data((device.uuidString + suffix).utf8), using: key)
        return "device-" + mac.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Nothing more is read, merged or written: the key or the identity is about to change.
    public func halt() { halted.withLock { $0 = true } }

    /// `halt`, and waits for what is under way.
    public func stop() async {
        halt()
        try? await turns.take {}
    }

    private func checkRunning() throws { if halted.withLock({ $0 }) { throw CancellationError() } }

    /// Reads what the other devices wrote, then writes our state if it changed.
    @discardableResult
    public func sync() async throws -> SyncReport { try await turns.take { [self] in try await syncNow() } }

    /// Writes our state if the others don't have it yet.
    public func push() async throws { try await turns.take { [self] in try await pushNow() } }

    private func syncNow() async throws -> SyncReport {
        var report = SyncReport()
        for notice in try store.removals() where notice.signer != identity.fingerprint.hex {
            for request in notice.requests {
                try checkRunning()
                try await cloud.put(request.sealed, name: request.name)
            }
            try store.setRemovals(store.removals().filter { $0 != notice })
            for name in notice.obsolete { try? await cloud.delete(name) }
        }
        let me = try store.thisDevice()
        let isResumed = try store.isResumed()
        guard try isResumed || store.devices().count > 1 else { return report }
        if let sealed = try await cloud.get(removalName(me)), let request = try? open(sealed, from: me),
           request.devices.contains(where: { $0.id == me && $0.isRemoved }) {
            report.unlinked = true
            return report
        }
        if isResumed {
            // What we wrote before the app was deleted says which devices there are. They have the rest.
            for listOnly in [true, false] {
                guard let sealed = try await cloud.get(itemName(me, listOnly: listOnly)), let mine = try? open(sealed, from: me) else { continue }
                try checkRunning()
                for device in mine.devices where try store.merge(device) { report.changed = true }
            }
            try store.setResumed(false)
        }
        let all = try store.devices()
        guard all.count > 1 else { return report }
        if all.first(where: { $0.id == me })?.isRemoved == true { report.unlinked = true; return report }
        for device in all where device.id != me && !device.isRemoved {
            for listOnly in [true, false] {
                guard let sealed = try await cloud.get(itemName(device.id, listOnly: listOnly)) else { continue }
                let digest = Data(SHA256.hash(data: sealed)), seen = (listOnly ? "seenlist-" : "seen-") + device.id.uuidString
                guard try store.value(seen) != digest else { continue }
                try checkRunning()
                do {
                    try await merge(open(sealed, from: device.id), into: &report)
                } catch where Messenger.isTemporary(error) {
                    throw error   // our database, not their state: it isn't "seen", so the next pass reads it again
                } catch {
                    // Damaged or not ours: leave our data alone. A newer state replaces it.
                    Self.log.error("Skipped a device state: \(String(describing: error), privacy: .public)")
                }
                try store.set(digest, for: seen)
                if try store.devices().first(where: { $0.id == me })?.isRemoved == true { report.unlinked = true; return report }
            }
        }
        do { try await pushNow() } catch PrivateStoreError.tooLarge { report.tooLarge = true }
        report.contactsChanged = contactsChanged.withLock { changed in defer { changed = false }; return changed }
        return report
    }

    private func pushNow() async throws {
        guard try store.devices().count > 1 else { return }
        try checkRunning()
        let me = try store.thisDevice()
        // The list first, by itself: it always fits.
        let list = try WireJSON.encoder.encode(DeviceState(device: me, devices: store.devices(), contacts: [], deleted: [:], chats: [], read: []))
        let listDigest = Data(SHA256.hash(data: list))
        if try store.value("pushedlist") != listDigest {
            try await cloud.put(try seal(list), name: itemName(me, listOnly: true))
            try store.set(listDigest, for: "pushedlist")
        }
        let encoded = try WireJSON.encoder.encode(try state(of: me))
        let digest = Data(SHA256.hash(data: encoded))
        guard try store.value("pushed") != digest else { return }
        try await cloud.put(try seal(encoded), name: itemName(me))
        try store.set(digest, for: "pushed")
    }

    private func seal(_ encoded: Data) throws -> Data {
        try SealedCrypto.encrypt(encoded, to: [identity.publicKey], signedBy: identity.privateKey)
    }

    func state(of me: UUID) throws -> DeviceState {
        let snapshot = try contacts.syncSnapshot()
        return DeviceState(device: me, devices: try store.devices(),
                           contacts: snapshot.contacts.map { SyncContact(contact: BackupContact($0.contact), changed: $0.changed) },
                           deleted: snapshot.deleted,
                           chats: try conversations.conversations().map(SyncChat.init).sorted { $0.id.rawValue < $1.id.rawValue },
                           read: try conversations.readMessages())
    }

    private func open(_ sealed: Data, from device: UUID) throws -> DeviceState {
        let state = try WireJSON.decoder.decode(DeviceState.self, from: SealedCrypto.decrypt(sealed, with: identity.privateKey, verifyingSender: identity.publicKey))
        guard state.v == DeviceState.version else { throw WireError.unsupportedVersion(state.v) }
        // One device's item can't be passed off as another's.
        guard state.device == device else { throw WireError.malformed }
        return state
    }

    private func merge(_ state: DeviceState, into report: inout SyncReport) async throws {
        for device in state.devices where try store.merge(device) { report.changed = true }
        for item in state.contacts {
            let contact = try item.contact.contact()
            guard contact.address != identity.address else { continue }
            if try contacts.merge(contact, changed: item.changed, now: now()) { report.changed = true; contactsChanged.withLock { $0 = true } }
        }
        for (address, time) in state.deleted {
            guard let address = TransportAddress(rawValue: address), try contacts.mergeDeletion(of: address, at: time) else { continue }
            // As on the device where the contact was deleted: the one-to-one chat goes too.
            if let chat = ConversationID.direct(identity.address, address) {
                // The deletion counts only once, so its second half waits if the database is suspended.
                try await DatabaseSuspension.shared.retrying { try conversations.delete(chat) }
            }
            report.changed = true
        }
        if try await merge(state.chats) { report.changed = true }
        if try conversations.markRead(elsewhere: state.read) { report.changed = true }
    }

    func merge(_ chats: [SyncChat]) async throws -> Bool {
        var changed = false
        let known = Set(try contacts.all().map(\.address))
        for chat in chats {
            if try conversations.conversation(chat.id) == nil {
                switch chat.id.kind {
                case .direct:
                    let others = chat.id.directMembers.filter { $0 != identity.address }
                    guard others.count == 1, known.contains(others[0]) else { continue }   // deleted here
                    try conversations.create(chat.id, title: nil, members: others, now: now())
                case .group:
                    guard !chat.members.isEmpty, chat.members.count < ConversationLimits.maxGroupMembers else { continue }
                    try conversations.create(chat.id, title: chat.title, members: chat.members, now: now())
                case .channel, .assistant: continue
                }
                try await DatabaseSuspension.shared.retrying { try conversations.adopt(chat.id, pgp: chat.pgp, lamport: chat.lamport) }
                changed = true
            }
        }
        return changed
    }

    // MARK: Unlinking

    /// Asks `device` to erase this profile, and stops reading what it writes. The others learn of it
    /// from our list. Throws if iCloud can't be reached; then nothing has changed here either.
    public func unlink(_ device: UUID) async throws {
        try await turns.take { [self] in
            try checkRunning()
            guard var known = try store.devices().first(where: { $0.id == device && !$0.isRemoved }) else { return }
            known.removedAt = now().timeIntervalSince1970
            // Tell iCloud first, so an unreachable iCloud leaves the list as it was.
            let request = try request(removing: known)
            try await cloud.put(request.sealed, name: request.name)
            try await DatabaseSuspension.shared.retrying { _ = try store.merge(known) }
            try? await pushNow()
            for listOnly in [true, false] { try? await cloud.delete(itemName(device, listOnly: listOnly)) }
        }
    }

    /// Whether a device that was just linked has everything in place: it has written its own state.
    public func hasStarted(_ device: UUID) async throws -> Bool { try await cloud.get(itemName(device)) != nil }

    /// The requests that remove every device but this one, made before a key change and delivered
    /// by `sync` after it, however long iCloud takes. Devices removed earlier are asked once more.
    /// `nil` when no other device was ever linked.
    public func removalOfOthers() throws -> RemovalNotice? {
        let me = try store.thisDevice(), time = now().timeIntervalSince1970
        let others = try store.devices().filter { $0.id != me }.map { device in
            var device = device; device.removedAt = device.removedAt ?? time; return device
        }
        guard !others.isEmpty else { return nil }
        return RemovalNotice(requests: try others.map(request(removing:)),
                             obsolete: ([me] + others.map(\.id)).flatMap { [itemName($0), itemName($0, listOnly: true)] },
                             signer: identity.fingerprint.hex)
    }

    private func request(removing device: LinkedDevice) throws -> RemovalNotice.Request {
        let state = DeviceState(device: device.id, devices: [device], contacts: [], deleted: [:], chats: [], read: [])
        return .init(name: removalName(device.id), sealed: try seal(WireJSON.encoder.encode(state)))
    }
}

/// One after another, in the order they were asked for.
private actor Turns {
    private var last: Task<Void, Never>?

    func take<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) async throws -> T {
        let previous = last
        let turn = Task { await previous?.value; return try await body() }
        last = Task { _ = await turn.result }
        return try await turn.value
    }
}

extension Messenger {
    /// Sends the key-change notices still waiting. Call it on every pass until none are left.
    public func deliverAnnouncements(from store: SyncStore, previousKeys: [PGPPrivateKey]) async {
        guard let waiting = try? store.announcements(), !waiting.isEmpty else { return }
        let keys = Dictionary(previousKeys.compactMap { key in (try? SealedCrypto.publicKey(of: key).fingerprint.hex).map { ($0, key) } },
                              uniquingKeysWith: { a, _ in a })
        for (id, signer) in waiting {
            do {
                if signer == ownFingerprint { continue }   // queued, but the key hasn't changed yet
                if let key = keys[signer] { try await announceKey(replacing: key, in: id) }
                try store.removeAnnouncement(id)
            } catch TransportError.noMailbox, TransportError.unsupportedAddress, MessagingError.unknownConversation {
                try? store.removeAnnouncement(id)   // nobody there can be reached; trying again won't help
            } catch {
                continue   // offline: next time
            }
        }
    }
}
