import CryptoKit
import Foundation
import GRDB
import OSLog
import EpistoliCore
import KeyExchange
import SealedCrypto
import SealedStorage

public struct OutgoingAttachment: Sendable {
    public var data: Data
    public var name: String
    public var mime: String
    public var source: AttachmentSource

    public init(data: Data, name: String, mime: String, source: AttachmentSource) {
        self.data = data
        self.name = name
        self.mime = mime
        self.source = source
    }
}

public enum MessagingError: Error, Equatable, Sendable {
    case emptyMessage
    case unknownConversation
    /// None of the chat's members is a contact any more.
    case noRecipients
    case groupTooLarge
    case attachmentTooLarge
}

/// What one pass over the mailbox did.
public struct ReceiveReport: Equatable, Sendable {
    /// New messages saved.
    public var received = 0
    /// Envelopes that failed their checks (bad signature, wrong key, damaged), set aside.
    public var rejected = 0
    /// Envelopes left in the mailbox: from someone who isn't a contact yet, or whose attachment
    /// hasn't arrived. They are tried again on the next pass.
    public var waiting = 0
    /// Conversations joined from invitations (CloudKit shares accepted).
    public var joined = 0
    /// Messages and invitations from blocked contacts, dropped.
    public var blocked = 0
    /// Our own messages, sent from another linked device.
    public var fromOwnDevices = 0
    /// Contacts whose key changed by a notice signed with their old key.
    public var keysChanged = 0

    public init() {}
}

/// Sends and receives messages for our identity. Format: docs/WIRE_FORMAT.md.
///
/// Every envelope is signed with our identity key. With PGP on (the default) it is also encrypted
/// to every recipient, so the transport and the cloud provider only see ciphertext. With PGP off it
/// is signed but readable by the provider, as the chat banner says.
public final class Messenger: Sendable {
    public let identity: Identity
    private let contacts: ContactStore
    private let store: ConversationStore
    private let transport: any Transport
    /// Keys we used before "Unlink and change my key", for messages from people who don't have the
    /// new one yet. Never used to sign or to check a signature.
    private let previousKeys: [PGPPrivateKey]
    private let now: @Sendable () -> Date
    private static let log = Logger(subsystem: "Messaging", category: "messenger")

    public static let maxTitleLength = 64

    public init(identity: Identity, contacts: ContactStore, store: ConversationStore, transport: any Transport,
                previousKeys: [PGPPrivateKey] = [], now: @escaping @Sendable () -> Date = Date.init) {
        self.identity = identity
        self.contacts = contacts
        self.store = store
        self.transport = transport
        self.previousKeys = previousKeys
        self.now = now
    }

    // MARK: Conversations

    /// The one-to-one chat with `contact`, created (PGP on) if it doesn't exist yet.
    public func directConversation(with contact: Contact) throws -> Conversation {
        guard let id = ConversationID.direct(identity.address, contact.address) else { throw MessagingError.noRecipients }
        return try store.create(id, title: nil, members: [contact.address], now: now())
    }

    /// A new group with us and `members`. The others see it when the first message arrives.
    public func createGroup(title: String, members: [Contact]) throws -> Conversation {
        let addresses = Set(members.map(\.address)).subtracting([identity.address])
        guard !addresses.isEmpty else { throw MessagingError.noRecipients }
        guard addresses.count + 1 <= ConversationLimits.maxGroupMembers else { throw MessagingError.groupTooLarge }
        let name = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxTitleLength))
        guard !name.isEmpty else { throw MessagingError.emptyMessage }
        return try store.create(.newGroup(), title: name, members: Array(addresses), now: now())
    }

    // MARK: Sending

    @discardableResult
    public func send(text: String, in id: ConversationID) async throws -> ChatMessage {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw MessagingError.emptyMessage }
        return try await send(.text(trimmed), in: id)
    }

    /// Encrypts the attachment on this phone (PGP on), uploads it as a blob and sends a message naming it.
    @discardableResult
    public func send(attachment: OutgoingAttachment, in id: ConversationID) async throws -> ChatMessage {
        guard attachment.data.count <= AttachmentLimits.maxBytes else { throw MessagingError.attachmentTooLarge }
        let (conversation, recipients, mailboxes) = try await DatabaseSuspension.shared.retrying {
            let conversation = try conversation(id)
            return (conversation, try recipients(of: conversation), try mailboxes())
        }
        let blobID = UUID()
        let blob = conversation.pgp
            ? try SealedCrypto.encrypt(attachment.data, to: readers(recipients), signedBy: identity.privateKey)
            : attachment.data
        try await transport.prepare(id, recipients: recipients.map(\.address), mailboxes: mailboxes,
                                    seal: invitationSealer(for: recipients))
        try await transport.putBlob(blob, id: blobID, conversation: id)
        let name = String(attachment.name.prefix(200))
        let info = AttachmentInfo(blob: blobID, name: name.isEmpty ? "attachment" : name, mime: attachment.mime,
                                  size: attachment.data.count, source: attachment.source, blobSHA256: Self.sha256(blob))
        return try await send(.attachment(info), in: id, attachmentData: attachment.data)
    }

    /// Turns PGP on or off for the chat and tells the other members. The notice itself is always
    /// PGP-encrypted, so turning PGP off doesn't leak anything.
    @discardableResult
    public func setPGP(_ on: Bool, in id: ConversationID) async throws -> ChatMessage {
        try await send(.pgpSetting(on: on), in: id)
    }

    private func send(_ content: MessageContent, in id: ConversationID, attachmentData: Data? = nil) async throws -> ChatMessage {
        // The app can be sent to the background, and its database suspended, at any of these steps.
        let (message, envelope, recipients, mailboxes) = try await DatabaseSuspension.shared.retrying {
            let conversation = try conversation(id)
            let recipients = try recipients(of: conversation)
            let pgp = content.isNotice || conversation.pgp
            let message = ChatMessage(id: UUID(), conversation: id, sender: identity.address, outgoing: true,
                                      lamport: try store.nextLamport(in: id), sentAt: now(), pgp: pgp, content: content)
            let payload = Payload(id: message.id, from: identity.address, conversation: id,
                                  group: try groupInfo(for: conversation), lamport: message.lamport, sentAt: message.sentAt, content: content)
            return (message, try seal(payload, pgp: pgp, to: readers(recipients)), recipients, try mailboxes())
        }
        try await transport.prepare(id, recipients: recipients.map(\.address), mailboxes: mailboxes,
                                    seal: invitationSealer(for: recipients))
        try await transport.deliver(envelope, id: message.id, conversation: id, to: recipients.map(\.address))
        // Delivered: it must get into our own chat too, however long that takes.
        try await DatabaseSuspension.shared.retrying {
            try store.insert(message, attachment: attachmentData, now: now())
            try store.markRead(id)   // whoever answers has read the chat
        }
        return message
    }

    /// Everyone who can read what we send: the recipients, and ourselves on our linked devices.
    private func readers(_ recipients: [(address: TransportAddress, key: PGPPublicKey)]) -> [PGPPublicKey] {
        recipients.map(\.key) + [identity.publicKey]
    }

    /// Where each chat's messages are, for a device we link.
    public func places() async -> Data? { await transport.places() }

    // MARK: Changing our key

    var ownFingerprint: String { identity.fingerprint.hex }

    /// The chats that must hear about a new key: every chat, and every contact we could write to.
    /// Blocked people aren't told.
    public func keyChangeAudience() throws -> [ConversationID] {
        let people = try contacts.all().filter { !$0.isBlocked }
        let known = Set(people.map(\.address))
        let chats = try store.conversations().filter { chat in chat.kind == .group || chat.members.contains(where: known.contains) }.map(\.id)
        let direct = people.filter { $0.mailbox != nil }.compactMap { ConversationID.direct(identity.address, $0.address) }
        return chats + direct.filter { !Set(chats).contains($0) }
    }

    /// Tells one chat about our new key, in a notice signed with the key its members know
    /// (`old`). It is delivered like any message, but only shown on their side.
    public func announceKey(replacing old: PGPPrivateKey, in id: ConversationID) async throws {
        let members: [TransportAddress] = id.kind == .direct ? id.directMembers.filter { $0 != identity.address } : try conversation(id).members
        let stored = try store.conversation(id)
        let all = Dictionary(try contacts.all().map { ($0.address, $0) }, uniquingKeysWith: { a, _ in a })
        let recipients = try members.compactMap { all[$0] }.filter { !$0.isBlocked }
            .map { (address: $0.address, key: try PGPPublicKey(data: $0.currentKey.publicKey)) }
        guard !recipients.isEmpty else { return }
        let payload = Payload(id: UUID(), from: identity.address, conversation: id, group: try stored.flatMap(groupInfo(for:)),
                              lamport: stored == nil ? 1 : try store.nextLamport(in: id), sentAt: now(),
                              content: .keyChange(publicKey: identity.publicKey.data))
        let envelope = try Envelope(id: payload.id, from: identity.address, mode: .pgp,
                                    body: SealedCrypto.encrypt(payload.encoded(), to: recipients.map(\.key), signedBy: old)).encoded()
        try await transport.prepare(id, recipients: recipients.map(\.address), mailboxes: try mailboxes(),
                                    seal: invitationSealer(for: recipients, signedBy: old))
        try await transport.deliver(envelope, id: payload.id, conversation: id, to: recipients.map(\.address))
    }

    private func seal(_ payload: Payload, pgp: Bool, to keys: [PGPPublicKey]) throws -> Data {
        let body = try payload.encoded()
        let envelope = pgp
            ? Envelope(id: payload.id, from: identity.address, mode: .pgp,
                       body: try SealedCrypto.encrypt(body, to: keys, signedBy: identity.privateKey))
            : Envelope(id: payload.id, from: identity.address, mode: .signed, body: body,
                       signature: try SealedCrypto.sign(body, with: identity.privateKey))
        return try envelope.encoded()
    }

    /// Seals an invitation for one recipient: an OpenPGP message encrypted to them alone and signed
    /// by us, always, even in a chat with PGP off. There is no envelope around it, so nothing in the
    /// public database says who sent it: the recipient finds out by verifying the signature.
    private func invitationSealer(for recipients: [(address: TransportAddress, key: PGPPublicKey)], signedBy signer: PGPPrivateKey? = nil)
        -> @Sendable (TransportAddress, Invitation) throws -> Data {
        let keys = Dictionary(recipients.map { ($0.address, $0.key) }, uniquingKeysWith: { a, _ in a })
        let me = identity, signer = signer ?? identity.privateKey
        return { address, invitation in
            guard let key = keys[address], invitation.from == me.address else { throw MessagingError.noRecipients }
            return try SealedCrypto.encrypt(invitation.encoded(), to: [key], signedBy: signer)
        }
    }

    /// Our contacts' mailbox IDs, from their codes.
    private func mailboxes() throws -> [TransportAddress: MailboxID] {
        Dictionary(try contacts.all().compactMap { c in c.mailbox.map { (c.address, $0) } }, uniquingKeysWith: { a, _ in a })
    }

    private func conversation(_ id: ConversationID) throws -> Conversation {
        guard let conversation = try store.conversation(id) else { throw MessagingError.unknownConversation }
        return conversation
    }

    /// Members we can encrypt to: those who are contacts, with their current key.
    private func recipients(of conversation: Conversation) throws -> [(address: TransportAddress, key: PGPPublicKey)] {
        let byAddress = Dictionary(try contacts.all().map { ($0.address, $0) }, uniquingKeysWith: { a, _ in a })
        let list = try conversation.members.compactMap { address -> (TransportAddress, PGPPublicKey)? in
            guard let contact = byAddress[address] else { return nil }
            return (address, try PGPPublicKey(data: contact.currentKey.publicKey))
        }
        guard !list.isEmpty else { throw MessagingError.noRecipients }
        return list
    }

    private func groupInfo(for conversation: Conversation) throws -> GroupInfo? {
        guard conversation.kind == .group else { return nil }
        let byAddress = Dictionary(try contacts.all().map { ($0.address, $0) }, uniquingKeysWith: { a, _ in a })
        let others = conversation.members.compactMap { address in
            byAddress[address].map { GroupMember(address: address, name: $0.displayName, publicKey: $0.currentKey.publicKey) }
        }
        let me = GroupMember(address: identity.address, name: identity.displayName, publicKey: identity.publicKey.data)
        return GroupInfo(title: conversation.title ?? "", members: [me] + others)
    }

    // MARK: Receiving

    /// `blocked`: from someone we blocked; removed without a trace and without telling them.
    private enum Outcome { case received, joined, duplicate, rejected, waiting, blocked, own, keyChanged }

    /// One pass over our mailbox. Safe to call often; envelopes already processed are skipped.
    @discardableResult
    public func receive() async throws -> ReceiveReport {
        var report = try await receivePass()
        // Joining a conversation makes its messages fetchable, and a contact's new key makes
        // set-aside messages readable: look again now, not on the next pass.
        if report.keysChanged > 0 { try await transport.retryRejected() }
        if report.joined > 0 || report.keysChanged > 0 {
            let more = try await receivePass()
            report.received += more.received
            report.rejected += more.rejected
            report.joined += more.joined
            report.waiting = more.waiting
            report.blocked += more.blocked
            report.fromOwnDevices += more.fromOwnDevices
            report.keysChanged += more.keysChanged
        }
        return report
    }

    private func receivePass() async throws -> ReceiveReport {
        var report = ReceiveReport()
        for item in try await transport.inbox() {
            let outcome: Outcome
            do {
                outcome = item.kind == .invitation ? try await processInvitation(item) : try await process(item)
            } catch where Self.isTemporary(error) {
                Self.log.info("Will retry \(item.id.uuidString, privacy: .public): \(String(describing: error), privacy: .public)")
                outcome = .waiting
            } catch {
                Self.log.error("Rejected envelope \(item.id.uuidString, privacy: .public): \(String(describing: error), privacy: .public)")
                outcome = .rejected
            }
            switch outcome {
            case .received: report.received += 1; try await transport.remove(item)
            case .joined: report.joined += 1; try await transport.remove(item)
            case .duplicate: try await transport.remove(item)
            case .blocked: report.blocked += 1; try await transport.remove(item)
            case .rejected: report.rejected += 1; try await transport.reject(item)
            case .own: report.fromOwnDevices += 1; try await transport.remove(item)
            case .keyChanged: report.received += 1; report.keysChanged += 1; try await transport.remove(item)
            case .waiting: report.waiting += 1
            }
        }
        return report
    }

    /// The connection, iCloud or the database failed, not the message: it stays where it is and is
    /// tried again on the next pass.
    static func isTemporary(_ error: any Error) -> Bool {
        if error is CancellationError || (error as? TransportError) == .accountUnavailable { return true }
        if let error = error as? DatabaseError { return error.resultCode != .SQLITE_CONSTRAINT }
        return ["CKErrorDomain", NSURLErrorDomain, NSPOSIXErrorDomain].contains((error as NSError).domain)
    }

    /// Puts rejected envelopes back for another try: after a contact's new key is accepted, their
    /// messages signed with it can be read.
    public func retryRejected() async throws {
        try await transport.retryRejected()
    }

    /// An invitation is an OpenPGP message encrypted to us and signed with a contact's key, for a
    /// conversation that includes us. It names no sender on the outside, so we try each contact's
    /// keys; if none verifies, it waits (we may add the sender later) until it expires. A key they
    /// have replaced counts too: they may have invited us before they changed it.
    /// Joining only gives access to ciphertext: every message in the conversation is still checked
    /// by `process` like any other.
    private func processInvitation(_ item: InboxItem) async throws -> Outcome {
        guard item.data.count <= Invitation.maxBytes else { return .rejected }
        var found: (sender: Contact, body: Data, isCurrent: Bool)?
        search: for contact in try contacts.all() {
            for known in contact.keys.reversed() {
                guard let key = try? PGPPublicKey(data: known.publicKey), let body = try? decrypt(item.data, from: key) else { continue }
                found = (contact, body, known.fingerprint == contact.currentKey.fingerprint)
                break search
            }
        }
        guard let (sender, body, isCurrent) = found else { return .waiting }
        if sender.isBlocked { return .blocked }
        let invitation = try Invitation.decode(body)
        guard invitation.v == Invitation.version, invitation.from == sender.address else { return .rejected }
        switch invitation.conversation.kind {
        case .direct:
            guard Set(invitation.conversation.directMembers) == [identity.address, sender.address] else { return .rejected }
        case .group:
            // Membership is checked on every message in it; a group we know invites only by its members.
            if let known = try store.conversation(invitation.conversation), !known.members.contains(sender.address) { return .rejected }
        case .channel, .assistant:
            return .rejected
        }
        try await transport.join(invitation, mayWrite: isCurrent)
        return .joined
    }

    private func process(_ item: InboxItem) async throws -> Outcome {
        let envelope = try Envelope.decode(item.data)
        guard envelope.id == item.id else { return .rejected }
        if try store.isComplete(envelope.id) { return .duplicate }
        let all = try contacts.all()
        if envelope.from == identity.address { return try await processOwn(envelope, item: item, contacts: all) }
        // Only people we've added can message us. Anyone else's envelope waits until we add them.
        guard let sender = all.first(where: { $0.address == envelope.from }) else { return .waiting }
        if sender.isBlocked { return .blocked }
        let (body, senderKey, isCurrentKey) = try open(envelope, from: sender, sent: item.sent)
        let payload = try Payload.decode(body)
        guard payload.v == Payload.version, payload.id == envelope.id, payload.from == envelope.from else { return .rejected }

        guard isAcceptable(payload), try accept(payload, from: sender, contacts: all) else { return .rejected }

        var changedKey = false
        var attachmentData: Data?
        switch payload.content {
        case .text(let text):
            guard !text.isEmpty else { return .rejected }
        case .attachment(let info):
            switch try await attachment(info, route: item.route, mode: envelope.mode, from: senderKey) {
            case .data(let data): attachmentData = data
            case .notYet: return .waiting
            case .bad: return .rejected
            }
        case .pgpSetting:
            break
        case .keyChange(let publicKey):
            // Signed with the key we know, so it comes from whoever holds that key. That may be
            // a lost device, so the contact becomes Unverified until their code is scanned.
            guard envelope.mode == .pgp else { return .rejected }
            guard publicKey.count <= ContactRules.maxKeyBytes else { return .rejected }
            let key = try SealedCrypto.importPublicKey(publicKey)
            // Signed with a key they have replaced already: only the notice we acted on, in another chat.
            guard isCurrentKey || key.fingerprint.hex == sender.currentKey.fingerprint else { return .rejected }
            let offer = OfferedKey(displayName: sender.displayName, address: sender.address, fingerprint: key.fingerprint.hex,
                                   publicKey: key.data, source: .receivedOtherwise)
            // From the server's time of the notice on, the old key counts for nothing.
            let outcome = try contacts.offer(offer, from: identity, now: min(item.sent ?? now(), now()), changedAt: min(payload.sentAt, now())).outcome
            if case .keyChanged = outcome {
                changedKey = true
                // Now, not after the steps below: those can fail, and the next pass sees nothing new.
                try await transport.retryRejected()
            }
        }

        let message = ChatMessage(id: payload.id, conversation: payload.conversation, sender: sender.address, outgoing: false,
                                  lamport: try counter(of: payload), sentAt: payload.sentAt, pgp: envelope.mode == .pgp, content: payload.content)
        let insert = { [store, now] in try store.insert(message, attachment: attachmentData, sent: item.sent, now: now()) }
        // After a key change the notice may not open a second time, so it waits for the database here.
        let isNew = changedKey ? try await DatabaseSuspension.shared.retrying(insert) : try insert()
        try await transport.confirm(item, in: payload.conversation, with: payload.conversation.kind == .direct ? sender.address : nil)
        if changedKey { return .keyChanged }
        return isNew ? .received : .duplicate
    }

    /// A message we sent from another linked device. Only our current key counts: a device that was
    /// unlinked with a key change can't add anything to our chats.
    private func processOwn(_ envelope: Envelope, item: InboxItem, contacts all: [Contact]) async throws -> Outcome {
        let body: Data
        switch envelope.mode {
        case .pgp:
            body = try SealedCrypto.decrypt(envelope.body, with: identity.privateKey, verifyingSender: identity.publicKey)
        case .signed:
            try SealedCrypto.verify(envelope.body, signature: envelope.signature ?? Data(), by: identity.publicKey)
            body = envelope.body
        }
        let payload = try Payload.decode(body)
        guard payload.v == Payload.version, payload.id == envelope.id, payload.from == identity.address, isAcceptable(payload) else { return .rejected }
        let id = payload.conversation
        switch id.kind {
        case .direct:
            let others = id.directMembers.filter { $0 != identity.address }
            guard payload.group == nil, others.count == 1 else { return .rejected }
            // Someone we deleted, or who hasn't come across from the other device yet.
            guard all.contains(where: { $0.address == others[0] }) else { return .waiting }
            try store.create(id, title: nil, members: others, now: now())
        case .group:
            if try store.conversation(id) == nil {
                guard let group = payload.group, isValid(group) else { return .rejected }
                try createGroup(id, group, contacts: all)
            }
        case .channel, .assistant:
            return .rejected
        }
        var data: Data?
        switch payload.content {
        case .text(let text): guard !text.isEmpty else { return .rejected }
        case .attachment(let info):
            switch try await attachment(info, route: item.route, mode: envelope.mode, from: identity.publicKey) {
            case .data(let found): data = found
            case .notYet: return .waiting
            case .bad: return .rejected
            }
        case .pgpSetting: break
        case .keyChange: return .rejected
        }
        let message = ChatMessage(id: payload.id, conversation: id, sender: identity.address, outgoing: true, lamport: try counter(of: payload),
                                  sentAt: payload.sentAt, pgp: envelope.mode == .pgp, content: payload.content)
        let isNew = try store.insert(message, attachment: data, now: now())
        try await transport.confirm(item, in: id, with: id.kind == .direct ? id.directMembers.first { $0 != identity.address } : nil)
        return isNew ? .own : .duplicate
    }

    /// Opens an envelope from a contact: signed with their current key, or with an earlier one if
    /// the server had it before that key was replaced. Whoever keeps the old key, on a lost device
    /// for example, can't backdate anything: the time is the server's.
    private func open(_ envelope: Envelope, from sender: Contact, sent: Date?) throws -> (body: Data, key: PGPPublicKey, isCurrent: Bool) {
        func open(with key: PGPPublicKey) throws -> Data {
            switch envelope.mode {
            case .pgp: return try decrypt(envelope.body, from: key)
            case .signed:
                try SealedCrypto.verify(envelope.body, signature: envelope.signature ?? Data(), by: key)
                return envelope.body
            }
        }
        let current = try PGPPublicKey(data: sender.currentKey.publicKey)
        do { return (try open(with: current), current, true) } catch {
            for known in sender.keys.dropLast().reversed() {
                guard let sent, let replaced = known.replacedAt, sent <= replaced, let key = try? PGPPublicKey(data: known.publicKey),
                      let body = try? open(with: key) else { continue }
                return (body, key, false)
            }
            throw error
        }
    }

    /// With our key, or one we used before. The sender's signature is always checked.
    private func decrypt(_ data: Data, from sender: PGPPublicKey) throws -> Data {
        do {
            return try SealedCrypto.decrypt(data, with: identity.privateKey, verifyingSender: sender)
        } catch {
            for key in previousKeys {
                if let plain = try? SealedCrypto.decrypt(data, with: key, verifyingSender: sender) { return plain }
            }
            throw error
        }
    }

    private enum Fetched { case data(Data), notYet, bad }

    private func attachment(_ info: AttachmentInfo, route: String?, mode: Envelope.Mode, from sender: PGPPublicKey) async throws -> Fetched {
        guard info.size >= 0, info.size <= AttachmentLimits.maxBytes else { return .bad }
        guard let blob = try await transport.blob(info.blob, route: route) else { return .notYet }
        guard Self.sha256(blob) == info.blobSHA256 else { return .bad }
        let data = mode == .pgp ? try decrypt(blob, from: sender) : blob
        return data.count == info.size ? .data(data) : .bad
    }

    /// The counter to store a message with (`Lamport.accepted`).
    private func counter(of payload: Payload) throws -> UInt64 {
        Lamport.accepted(payload.lamport, local: try store.conversation(payload.conversation)?.lamport ?? 0)
    }

    /// Limits on dates and names a sender chooses.
    private func isAcceptable(_ payload: Payload) -> Bool {
        guard Payload.sentAtRange.contains(payload.sentAt) else { return false }
        if case .attachment(let info) = payload.content {
            return !info.name.isEmpty && info.name.count <= 255 && info.mime.count <= 127
        }
        return true
    }

    private func isValid(_ group: GroupInfo) -> Bool {
        let addresses = group.members.map(\.address)
        return Set(addresses).count == addresses.count && addresses.count <= ConversationLimits.maxGroupMembers && addresses.contains(identity.address)
    }

    private func createGroup(_ id: ConversationID, _ group: GroupInfo, contacts all: [Contact]) throws {
        let title = String(group.title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxTitleLength))
        try introduce(group.members, known: Set(all.map(\.address)))
        try store.create(id, title: title.isEmpty ? "Group" : title,
                         members: group.members.map(\.address).filter { $0 != identity.address }, now: now())
    }

    /// Checks the message belongs in its conversation and creates the conversation on first sight.
    private func accept(_ payload: Payload, from sender: Contact, contacts all: [Contact]) throws -> Bool {
        let id = payload.conversation
        switch id.kind {
        case .direct:
            guard payload.group == nil, Set(id.directMembers) == [identity.address, sender.address] else { return false }
            try store.create(id, title: nil, members: [sender.address], now: now())
            return true
        case .group:
            if let existing = try store.conversation(id) {
                // Membership is fixed when the group is created; later lists are ignored.
                return existing.members.contains(sender.address)
            }
            guard let group = payload.group, isValid(group), group.members.contains(where: { $0.address == sender.address }) else { return false }
            try createGroup(id, group, contacts: all)
            return true
        case .channel, .assistant:
            return false
        }
    }

    /// Adds group members we haven't met as Unverified contacts, so we can read and write to them.
    /// Contacts we already have keep their own key: a group can never change a contact's key.
    private func introduce(_ members: [GroupMember], known: Set<TransportAddress>) throws {
        for member in members where member.address != identity.address && !known.contains(member.address) {
            do {
                guard member.publicKey.count <= ContactRules.maxKeyBytes else { throw KeyOfferError.keyTooLarge }
                let key = try SealedCrypto.importPublicKey(member.publicKey)
                let name = String(member.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(ContactCode.maxNameBytes))
                // No mailbox ID: the group's list never carries one (only a contact code does).
                try contacts.offer(OfferedKey(displayName: name.isEmpty ? "Group member" : name, address: member.address,
                                              fingerprint: key.fingerprint.hex, publicKey: key.data, source: .receivedOtherwise),
                                   from: identity, now: now(), changedAt: Self.introduced)
            } catch where Self.isTemporary(error) {
                throw error   // the group isn't created yet, so the next pass starts again
            } catch {
                Self.log.error("Skipped group member \(member.address.rawValue, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// The time of change for an introduced contact: older than anything a person did, so on another
    /// linked device it never replaces a contact added by code.
    private static let introduced = Date(timeIntervalSince1970: 1)

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
