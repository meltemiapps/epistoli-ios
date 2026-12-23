import Foundation
import EpistoliCore

/// Something waiting to be processed: an envelope, or an invitation to join a conversation.
public struct InboxItem: Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case envelope, invitation }

    public let id: UUID
    public let kind: Kind
    /// An `Envelope`, JSON-encoded.
    public let data: Data
    /// Where the item came from, opaque to the messenger. Blobs a message names are fetched from
    /// the same place (CloudKit: the conversation's record zone).
    public let route: String?
    /// When it was sent, by the server's clock, never by the sender's.
    public let sent: Date?

    public init(id: UUID, kind: Kind = .envelope, data: Data, route: String? = nil, sent: Date? = nil) {
        self.id = id
        self.kind = kind
        self.data = data
        self.route = route
        self.sent = sent
    }
}

/// Moves sealed envelopes and blobs between phones. It never sees plaintext when PGP is on.
/// Section 4: `LoopbackTransport`. Section 5: `CloudKitTransport`.
public protocol Transport: Sendable {
    /// Makes sure every recipient can receive messages in the conversation. CloudKit creates the
    /// conversation's zone and share on first use and leaves each new participant an invitation
    /// under their mailbox ID (from their contact code). `seal` turns an invitation into an OpenPGP
    /// message encrypted to that one recipient and signed by us, whatever the chat's PGP setting.
    func prepare(_ conversation: ConversationID, recipients: [TransportAddress], mailboxes: [TransportAddress: MailboxID],
                 seal: @Sendable (TransportAddress, Invitation) throws -> Data) async throws
    /// Delivers one envelope (already encrypted to all of `recipients`).
    func deliver(_ envelope: Data, id: UUID, conversation: ConversationID, to recipients: [TransportAddress]) async throws
    /// Stores an attachment blob next to the conversation's messages.
    func putBlob(_ data: Data, id: UUID, conversation: ConversationID) async throws
    /// `nil` if the blob hasn't arrived (yet). `route` is the route of the message that names it.
    func blob(_ id: UUID, route: String?) async throws -> Data?
    /// Fetches anything new and returns everything waiting, oldest first.
    func inbox() async throws -> [InboxItem]
    /// Done with an item: processed, or a duplicate.
    func remove(_ item: InboxItem) async throws
    /// Set aside an item that failed its checks. `retryRejected` puts them back.
    func reject(_ item: InboxItem) async throws
    /// Puts rejected items back, for example after a contact's new key is accepted.
    func retryRejected() async throws
    /// Joins a conversation someone shared with us. Called only after the invitation was decrypted
    /// and its signature verified as coming from a contact.
    /// `mayWrite`: also send our own messages there from now on, if the chat has no place yet.
    /// False for an invitation signed with a key the contact has replaced: it lets us read, but
    /// where we write waits for a message that is checked (`confirm`).
    func join(_ invitation: Invitation, mayWrite: Bool) async throws
    /// `item` was a genuine message of this conversation, so the place it came from belongs to it.
    func confirm(_ item: InboxItem, in conversation: ConversationID, with other: TransportAddress?) async throws
    /// Where each chat's messages are, for a device that is being linked. Opaque.
    func places() async -> Data?
}

extension Transport {
    public func confirm(_ item: InboxItem, in conversation: ConversationID, with other: TransportAddress?) async throws {}
    public func places() async -> Data? { nil }
}

public enum TransportError: Error, Equatable, Sendable {
    /// The address isn't one this transport can deliver to.
    case unsupportedAddress(String)
    /// The transport's account isn't available (CloudKit: not signed in to iCloud).
    case accountUnavailable
    case invalidLink
    /// We have no mailbox ID for this person (a group member we were introduced to, never added by
    /// code), so we can't leave them an invitation.
    case noMailbox(String)
}

/// The section 4 transport: a folder on disk. Simulators on one Mac share it, so two simulators can
/// message each other. Layout: `LoopbackLayout` and docs/WIRE_FORMAT.md. Every file is written to a
/// temporary name and then renamed, so a reader never sees half a file.
public struct LoopbackTransport: Transport {
    public let layout: LoopbackLayout
    /// Whose mailbox `inbox()` reads.
    public let owner: TransportAddress
    /// This device's own state, when several linked devices read the same mailbox. As on CloudKit,
    /// messages then stay in the shared place, every device keeps its own list of what it has
    /// processed, and what we send reaches our other devices too. `nil`: one phone, one mailbox.
    public let device: URL?

    public init(root: URL, owner: TransportAddress, device: URL? = nil) {
        layout = LoopbackLayout(root: root)
        self.owner = owner
        self.device = device
    }

    private var seenFolder: URL? { device?.appendingPathComponent("seen", isDirectory: true) }

    private func hasSeen(_ name: String) -> Bool {
        seenFolder.map { files.fileExists(atPath: $0.appendingPathComponent(name).path) } ?? false
    }

    private func markSeen(_ id: UUID) throws {
        guard let seenFolder else { return }
        try files.createDirectory(at: seenFolder, withIntermediateDirectories: true)
        try Data().write(to: seenFolder.appendingPathComponent(id.uuidString.lowercased() + ".json"))
    }

    private var files: FileManager { .default }

    /// Every mailbox is reachable on loopback: nothing to set up.
    public func prepare(_ conversation: ConversationID, recipients: [TransportAddress], mailboxes: [TransportAddress: MailboxID],
                        seal: @Sendable (TransportAddress, Invitation) throws -> Data) async throws {
        for recipient in recipients where layout.mailbox(for: recipient) == nil {
            throw TransportError.unsupportedAddress(recipient.rawValue)
        }
    }

    public func deliver(_ envelope: Data, id: UUID, conversation: ConversationID, to recipients: [TransportAddress]) async throws {
        for recipient in recipients {
            try deliver(envelope, id: id, to: recipient)
        }
        if device != nil {
            try deliver(envelope, id: id, to: owner)
        }
    }

    /// Puts an envelope straight into one mailbox (also used by tests to replay or forge envelopes).
    public func deliver(_ envelope: Data, id: UUID, to recipient: TransportAddress) throws {
        guard let mailbox = layout.mailbox(for: recipient), let file = layout.envelopeFile(id, for: recipient) else {
            throw TransportError.unsupportedAddress(recipient.rawValue)
        }
        try files.createDirectory(at: mailbox, withIntermediateDirectories: true)
        try writeAtomically(envelope, to: file)
    }

    public func putBlob(_ data: Data, id: UUID, conversation: ConversationID) async throws {
        try files.createDirectory(at: layout.blobs, withIntermediateDirectories: true)
        try writeAtomically(data, to: layout.blob(id))
    }

    public func blob(_ id: UUID, route: String?) async throws -> Data? {
        let url = layout.blob(id)
        guard files.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
    }

    public func inbox() async throws -> [InboxItem] {
        guard let mailbox = layout.mailbox(for: owner) else { throw TransportError.unsupportedAddress(owner.rawValue) }
        guard let device else { return try Spool.read(mailbox) }
        return try Spool.read(mailbox, skipping: hasSeen) + Spool.read(device)   // plus items put back for another try
    }

    public func remove(_ item: InboxItem) async throws {
        if let device {
            try markSeen(item.id)
            try? files.removeItem(at: Spool.file(item.id, in: device))
            return
        }
        guard let file = layout.envelopeFile(item.id, for: owner) else { throw TransportError.unsupportedAddress(owner.rawValue) }
        try? files.removeItem(at: file)
    }

    public func reject(_ item: InboxItem) async throws {
        guard let mailbox = layout.mailbox(for: owner) else { throw TransportError.unsupportedAddress(owner.rawValue) }
        if let device {
            try Spool.writeAtomically(item.data, to: Spool.file(item.id, in: device), temporary: layout.temporary)
            try Spool.reject(item.id, in: device)
            try markSeen(item.id)
            return
        }
        try Spool.reject(item.id, in: mailbox)
    }

    public func retryRejected() async throws {
        guard let mailbox = device ?? layout.mailbox(for: owner) else { return }
        try Spool.retryRejected(in: mailbox)
    }

    public func join(_ invitation: Invitation, mayWrite: Bool) async throws {}

    private func writeAtomically(_ data: Data, to url: URL) throws {
        try Spool.writeAtomically(data, to: url, temporary: layout.temporary)
    }
}

/// A folder of `<uuid>.json` items with a `rejected/` subfolder: the loopback mailbox, and
/// CloudKit's local copy of fetched items that haven't been processed yet.
enum Spool {
    static func read(_ folder: URL, kind: InboxItem.Kind = .envelope, route: String? = nil,
                     maxBytes: Int = Envelope.maxBytes, skipping: (String) -> Bool = { _ in false }) throws -> [InboxItem] {
        let files = FileManager.default
        guard files.fileExists(atPath: folder.path) else { return [] }
        let urls = try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey, .fileSizeKey])
        return try urls.compactMap { url -> (Date, String, InboxItem)? in
            guard let id = LoopbackLayout.envelopeID(fromFileName: url.lastPathComponent), !skipping(url.lastPathComponent) else { return nil }
            let values = try url.resourceValues(forKeys: [.creationDateKey, .fileSizeKey])
            // Too large to be an envelope: leave it for `Envelope.decode` to refuse without reading it all.
            let data = (values.fileSize ?? 0) > maxBytes ? Data(count: Envelope.maxBytes + 1) : try Data(contentsOf: url)
            return (values.creationDate ?? .distantPast, url.lastPathComponent, InboxItem(id: id, kind: kind, data: data, route: route, sent: values.creationDate))
        }
        .sorted { ($0.0, $0.1) < ($1.0, $1.1) }
        .map(\.2)
    }

    static func file(_ id: UUID, in folder: URL) -> URL {
        folder.appendingPathComponent(id.uuidString.lowercased() + ".json")
    }

    static func reject(_ id: UUID, in folder: URL) throws {
        let files = FileManager.default
        let rejected = folder.appendingPathComponent("rejected", isDirectory: true)
        try files.createDirectory(at: rejected, withIntermediateDirectories: true)
        let source = file(id, in: folder), target = file(id, in: rejected)
        guard files.fileExists(atPath: source.path) else { return }
        try? files.removeItem(at: target)
        try files.moveItem(at: source, to: target)
    }

    static func retryRejected(in folder: URL) throws {
        let files = FileManager.default
        let rejected = folder.appendingPathComponent("rejected", isDirectory: true)
        guard files.fileExists(atPath: rejected.path) else { return }
        for url in try files.contentsOfDirectory(at: rejected, includingPropertiesForKeys: nil)
        where LoopbackLayout.envelopeID(fromFileName: url.lastPathComponent) != nil {
            let target = folder.appendingPathComponent(url.lastPathComponent)
            if files.fileExists(atPath: target.path) { try files.removeItem(at: url) } else { try files.moveItem(at: url, to: target) }
        }
    }

    static func writeAtomically(_ data: Data, to url: URL, temporary: URL, protection: Bool = false) throws {
        let files = FileManager.default
        try files.createDirectory(at: temporary, withIntermediateDirectories: true)
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let scratch = temporary.appendingPathComponent(UUID().uuidString)
        try data.write(to: scratch, options: protection ? [.completeFileProtection] : [])
        do {
            if files.fileExists(atPath: url.path) { try files.removeItem(at: url) }
            try files.moveItem(at: scratch, to: url)
        } catch {
            try? files.removeItem(at: scratch)
            throw error
        }
    }
}
