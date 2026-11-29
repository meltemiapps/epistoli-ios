import CryptoKit
import Foundation
import OSLog
import EpistoliCore

/// The section 5 transport (docs/CLOUDKIT.md).
///
/// - Every conversation lives in one record zone owned by whoever sent its first message, shared
///   with the other members through one CKShare (read-write, participants added by user record ID,
///   no public link access).
/// - Messages are `Envelope` records and attachments `Blob` records in that zone. They hold only
///   what `Messenger` gives them: PGP ciphertext, or signed plaintext when PGP is off for the chat.
/// - A new member learns the share's URL from an `Invite` record in the public database, filed
///   under their random mailbox ID from their contact code. It holds only an OpenPGP message
///   encrypted to them and signed by us: no address, name or other identifier. We delete it once
///   they've accepted the share, or after 7 days; they ignore any older than that.
/// - Fetches use change tokens. Fetched items are kept in a local spool (complete file protection)
///   until `Messenger` has processed them, so nothing is lost if the app stops halfway.
public actor CloudKitTransport: Transport {
    public static let alertBody = "New message"
    private static let log = Logger(subsystem: "Messaging", category: "cloudkit")

    private let db: any CloudDatabase
    private let me: TransportAddress
    private let mailbox: MailboxID
    private let folder: URL
    private let now: @Sendable () -> Date
    private var zones: [String: ZoneState]
    private var seenInvites: Set<String>
    private var sentInvites: [String: SentInvite]
    private let cleanupInterval: TimeInterval
    private var lastCleanup: Date?

    struct ZoneState: Codable {
        var zone: ZoneRef
        /// For our own zones: the users the share includes.
        var participants: Set<String>
    }

    /// An `Invite` we saved, kept until we delete it.
    struct SentInvite: Codable {
        var zone: String
        var user: String
        var created: Date
    }

    /// - Parameters:
    ///   - me: our `icloud:` address (`address(forUser:)` of `db.currentUser()`).
    ///   - mailbox: our mailbox ID (in our contact code); invitations for us are filed under it.
    ///   - folder: local state (spool, change token, zone map), in Application Support.
    ///   - cleanupInterval: how often to check whether our invitations can be deleted (it reads each
    ///     pending zone's share, so not on every 30-second fetch).
    public init(database: any CloudDatabase, me: TransportAddress, mailbox: MailboxID, folder: URL,
                now: @escaping @Sendable () -> Date = Date.init, cleanupInterval: TimeInterval = 15 * 60) throws {
        self.db = database
        self.cleanupInterval = cleanupInterval
        self.me = me
        self.mailbox = mailbox
        self.folder = folder
        self.now = now
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        zones = (try? JSONDecoder().decode([String: ZoneState].self, from: Data(contentsOf: folder.appendingPathComponent("zones.json")))) ?? [:]
        seenInvites = (try? JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: folder.appendingPathComponent("invites.json")))) ?? []
        sentInvites = (try? JSONDecoder().decode([String: SentInvite].self,
                                                 from: Data(contentsOf: folder.appendingPathComponent("sent-invites.json")))) ?? [:]
    }

    // MARK: Addresses and names

    public static func address(forUser recordName: String) -> TransportAddress? {
        guard isValidUser(recordName) else { return nil }
        return TransportAddress(scheme: "icloud", value: recordName)
    }

    static func user(of address: TransportAddress) -> String? {
        guard address.scheme == "icloud", isValidUser(String(address.value)) else { return nil }
        return String(address.value)
    }

    static func isValidUser(_ name: String) -> Bool {
        (1...100).contains(name.count) && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
    }

    /// The zone of a conversation: a hash, so zone names don't reveal who is talking to whom.
    public static func zoneName(for conversation: ConversationID) -> String {
        "c-" + hex(SHA256.hash(data: Data(conversation.rawValue.utf8))).prefix(32)
    }

    private static func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }

    // MARK: Transport

    public func prepare(_ conversation: ConversationID, recipients: [TransportAddress], mailboxes: [TransportAddress: MailboxID],
                        seal: @Sendable (TransportAddress, Invitation) throws -> Data) async throws {
        let users = try recipients.map { address -> String in
            guard let user = Self.user(of: address) else { throw TransportError.unsupportedAddress(address.rawValue) }
            return user
        }
        var state = zones[conversation.rawValue]
        // A conversation someone else shared with us: they manage the share.
        if let state, !state.zone.isOurs { return }
        let missing = Set(users).subtracting(state?.participants ?? [])
        guard state == nil || !missing.isEmpty else { return }
        // Check before creating anything: every new participant needs a mailbox ID for their invitation.
        let newRecipients = recipients.filter { missing.contains(Self.user(of: $0) ?? "") }
        for recipient in newRecipients where mailboxes[recipient] == nil { throw TransportError.noMailbox(recipient.rawValue) }

        let name = Self.zoneName(for: conversation)
        if state == nil { try await db.createZone(name) }
        let url = try await db.share(zone: name, with: users)
        for recipient in newRecipients {
            guard let box = mailboxes[recipient], let user = Self.user(of: recipient) else { continue }
            let sealed = try seal(recipient, Invitation(from: me, conversation: conversation, link: url.absoluteString))
            let recordName = UUID().uuidString.lowercased()
            // Exactly two fields: the recipient's mailbox ID and the sealed invitation.
            try await db.savePublic(CloudRecord(type: "Invite", name: recordName,
                                                strings: ["recipient": box.hex], bytes: ["envelope": sealed]))
            sentInvites[recordName] = SentInvite(zone: name, user: user, created: now())
        }
        try saveSentInvites()
        state = ZoneState(zone: ZoneRef(name: name, owner: nil), participants: Set(users).union(state?.participants ?? []))
        zones[conversation.rawValue] = state
        try saveZones()
    }

    public func deliver(_ envelope: Data, id: UUID, conversation: ConversationID, to recipients: [TransportAddress]) async throws {
        guard let zone = zones[conversation.rawValue]?.zone else { throw TransportError.unsupportedAddress(conversation.rawValue) }
        // Envelopes are at most 1 MiB; CloudKit records at most 1 MB, so large ones go in an asset.
        let small = envelope.count <= 700_000
        try await db.save(CloudRecord(type: "Envelope", name: id.uuidString.lowercased(), strings: ["sender": me.rawValue],
                                      bytes: small ? ["envelope": envelope] : [:], assets: small ? [:] : ["envelopeFile": envelope]),
                          in: zone)
    }

    public func putBlob(_ data: Data, id: UUID, conversation: ConversationID) async throws {
        guard let zone = zones[conversation.rawValue]?.zone else { throw TransportError.unsupportedAddress(conversation.rawValue) }
        try await db.save(CloudRecord(type: "Blob", name: "blob-" + id.uuidString.lowercased(), assets: ["data": data]), in: zone)
    }

    public func blob(_ id: UUID, route: String?) async throws -> Data? {
        guard let route, let zone = try? JSONDecoder().decode(ZoneRef.self, from: Data(route.utf8)) else { return nil }
        return try await db.record(named: "blob-" + id.uuidString.lowercased(), in: zone)?.assets["data"]
    }

    public func inbox() async throws -> [InboxItem] {
        try await fetch()
        return try spooled()
    }

    public func remove(_ item: InboxItem) async throws {
        try? FileManager.default.removeItem(at: Spool.file(item.id, in: spool))
    }

    public func reject(_ item: InboxItem) async throws {
        try Spool.reject(item.id, in: spool)
    }

    public func retryRejected() async throws {
        try Spool.retryRejected(in: spool)
    }

    public func join(_ invitation: Invitation) async throws {
        guard let url = URL(string: invitation.link), url.scheme == "https",
              let host = url.host(), host == "icloud.com" || host.hasSuffix(".icloud.com") else { throw TransportError.invalidLink }
        let zone = try await db.acceptShare(url)
        // If we already have a zone for this chat (both sides started it at once), keep writing
        // there; we read both.
        if zones[invitation.conversation.rawValue] == nil {
            zones[invitation.conversation.rawValue] = ZoneState(zone: zone, participants: [])
            try saveZones()
        }
    }

    /// Asks CloudKit for "New message" pushes. They are only a hint to fetch: the app also fetches
    /// on launch, in background refresh and on pull-to-refresh.
    public func subscribeToAlerts() async throws {
        try await db.subscribe(alertBody: Self.alertBody)
    }

    // MARK: Fetching

    private var spool: URL { folder.appendingPathComponent("inbox", isDirectory: true) }
    private var temporary: URL { folder.appendingPathComponent("tmp", isDirectory: true) }

    private struct SpoolEntry: Codable {
        var kind: InboxItem.Kind
        var route: String?
        var data: Data
        /// Invitations: when CloudKit created the `Invite`. One still waiting after 7 days is dropped.
        var created: Date?
    }

    private func fetch() async throws {
        // Messages: every zone we own or joined. The token is saved only after the items are spooled.
        let tokenURL = folder.appendingPathComponent("changes.token")
        let changes = try await db.changes(since: try? Data(contentsOf: tokenURL))
        for (zone, record) in changes.records where record.type == "Envelope" && record.strings["sender"] != me.rawValue {
            guard let id = UUID(uuidString: record.name),
                  let data = record.bytes["envelope"] ?? record.assets["envelopeFile"] else { continue }
            let route = String(decoding: try JSONEncoder().encode(zone), as: UTF8.self)
            try spool(SpoolEntry(kind: .envelope, route: route, data: data), id: id)
        }
        try Spool.writeAtomically(changes.state, to: tokenURL, temporary: temporary, protection: true)

        // Invitations for us in the public database: the one query, by our exact mailbox ID.
        let invites = try await db.queryPublic(type: "Invite", field: "recipient", equals: mailbox.hex)
        var changed = false
        for invite in invites where !seenInvites.contains(invite.name) {
            seenInvites.insert(invite.name)
            changed = true
            // Older than 7 days (or undated): ignored. Its sender deletes it.
            guard let created = invite.created, !isExpired(created),
                  let id = UUID(uuidString: invite.name), let data = invite.bytes["envelope"] else { continue }
            try spool(SpoolEntry(kind: .invitation, route: nil, data: data, created: created), id: id)
        }
        if changed {
            try Spool.writeAtomically(try JSONEncoder().encode(seenInvites), to: folder.appendingPathComponent("invites.json"),
                                      temporary: temporary, protection: true)
        }

        try await deleteFinishedInvites()
    }

    private func isExpired(_ created: Date) -> Bool { now().timeIntervalSince(created) > Invitation.lifetime }

    /// Deletes the invitations we left once their recipient has accepted the share, or after
    /// 7 days. Only we can: the public database lets only a record's creator delete it.
    private func deleteFinishedInvites() async throws {
        guard !sentInvites.isEmpty else { return }
        if let last = lastCleanup, now().timeIntervalSince(last) < cleanupInterval { return }
        lastCleanup = now()
        var accepted: [String: Set<String>] = [:]
        for zone in Set(sentInvites.values.map(\.zone)) {
            accepted[zone] = try await db.acceptedParticipants(zone: zone)
        }
        let done = sentInvites.filter { _, invite in
            accepted[invite.zone]?.contains(invite.user) == true || isExpired(invite.created)
        }.map(\.key)
        guard !done.isEmpty else { return }
        try await db.deletePublic(done.sorted())
        for name in done { sentInvites[name] = nil }
        try saveSentInvites()
        // A count only: never a record name, mailbox ID or user.
        Self.log.info("Deleted \(done.count, privacy: .public) invitation(s)")
    }

    private func spool(_ entry: SpoolEntry, id: UUID) throws {
        let file = Spool.file(id, in: spool)
        let rejected = Spool.file(id, in: spool.appendingPathComponent("rejected", isDirectory: true))
        guard !FileManager.default.fileExists(atPath: rejected.path) else { return }
        try Spool.writeAtomically(try JSONEncoder().encode(entry), to: file, temporary: temporary, protection: true)
    }

    private func spooled() throws -> [InboxItem] {
        // Entries hold the envelope as Base64 inside JSON, so they may be up to 4/3 larger.
        try Spool.read(spool, maxBytes: 2 * Envelope.maxBytes).compactMap { raw in
            // A damaged entry is handed on as an empty envelope, which the messenger rejects.
            guard let entry = try? JSONDecoder().decode(SpoolEntry.self, from: raw.data) else { return InboxItem(id: raw.id, data: Data()) }
            // An invitation still waiting (from someone we haven't added) expires after 7 days.
            if entry.kind == .invitation, entry.created.map(isExpired) ?? true {
                try? FileManager.default.removeItem(at: Spool.file(raw.id, in: spool))
                return nil
            }
            return InboxItem(id: raw.id, kind: entry.kind, data: entry.data, route: entry.route)
        }
    }

    private func saveSentInvites() throws {
        try Spool.writeAtomically(try JSONEncoder().encode(sentInvites), to: folder.appendingPathComponent("sent-invites.json"),
                                  temporary: temporary, protection: true)
    }

    private func saveZones() throws {
        try Spool.writeAtomically(try JSONEncoder().encode(zones), to: folder.appendingPathComponent("zones.json"),
                                  temporary: temporary, protection: true)
    }
}
