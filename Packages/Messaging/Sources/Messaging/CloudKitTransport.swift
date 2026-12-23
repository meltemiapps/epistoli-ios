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
    /// The zone of each chat in which a genuine message was found, by the hash of its ID. A linked
    /// or restored device finds a chat's existing zone here instead of starting a second one. A
    /// zone's name alone proves nothing: any contact can name a zone like someone else's chat.
    private var seenZones: [String: ZoneRef]
    private let claimedElsewhere: @Sendable (ZoneRef) -> Bool
    private var seenInvites: Set<String>
    private var sentInvites: [String: SentInvite]
    private let cleanupInterval: TimeInterval
    private var lastCleanup: Date?

    struct ZoneState: Codable {
        var zone: ZoneRef
        /// For our own zones: the users (or `icloud-profile:` addresses) the share includes.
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
    ///   - claimedElsewhere: whether another profile on this device uses a zone (`claimedZones(in:)`).
    ///     All profiles share one iCloud account, so each sees the others' zones and must skip them.
    ///   - places: from the phone this device was linked to (`places()`).
    ///   - cleanupInterval: how often to check whether our invitations can be deleted (it reads each
    ///     pending zone's share, so not on every 30-second fetch).
    public init(database: any CloudDatabase, me: TransportAddress, mailbox: MailboxID, folder: URL, places: Data? = nil,
                claimedElsewhere: @escaping @Sendable (ZoneRef) -> Bool = { _ in false },
                now: @escaping @Sendable () -> Date = Date.init, cleanupInterval: TimeInterval = 15 * 60) throws {
        self.db = database
        self.cleanupInterval = cleanupInterval
        self.me = me
        self.mailbox = mailbox
        self.folder = folder
        self.now = now
        self.claimedElsewhere = claimedElsewhere
        let seen = (try? JSONDecoder().decode([String: ZoneRef].self, from: Data(contentsOf: folder.appendingPathComponent("seen-zones.json")))) ?? [:]
        let given = places.flatMap { try? JSONDecoder().decode([String: ZoneRef].self, from: $0) } ?? [:]
        seenZones = seen.merging(given) { own, _ in own }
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

    /// Whether we can invite this address: a known iCloud user, or a further profile (by one-time link).
    static func canReach(_ address: TransportAddress) -> Bool { user(of: address) != nil || address.isProfile }

    /// How a member is remembered in `ZoneState.participants`.
    private static func participant(_ address: TransportAddress) -> String { user(of: address) ?? address.rawValue }

    static func isValidUser(_ name: String) -> Bool {
        (1...100).contains(name.count) && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
    }

    /// The zone of a conversation: a hash, so zone names don't reveal who is talking to whom.
    public static func zoneName(for conversation: ConversationID) -> String { "c-" + hash(conversation) }

    private static func hash(_ conversation: ConversationID) -> String {
        String(hex(SHA256.hash(data: Data(conversation.rawValue.utf8))).prefix(32))
    }

    /// Our own zones. The first profile's are named as in 1.0.0 (`c-…`). A further profile's start
    /// with `p-` and a tag made from its mailbox ID, which everyone in its chats already knows, so
    /// each profile can tell its zones from the others' and contacts learn nothing new.
    private func ownZoneName(for conversation: ConversationID) -> String {
        me.isProfile ? ownPrefix + Self.hash(conversation) : Self.zoneName(for: conversation)
    }

    private var ownPrefix: String {
        me.isProfile ? "p-" + String(Self.hex(SHA256.hash(data: Data("zones".utf8) + mailbox.bytes)).prefix(12)) + "-" : "c-"
    }

    /// Whether a zone may be ours: in our private database only by its prefix, in the shared
    /// database unless another profile on this device has joined it.
    private func isWanted(_ zone: ZoneRef, prefix: String) -> Bool {
        zone.isOurs ? zone.name.hasPrefix(prefix) : !claimedElsewhere(zone)
    }

    /// The zones a profile with this state folder has made or joined.
    public static func claimedZones(in folder: URL) -> Set<ZoneRef> {
        let zones = (try? JSONDecoder().decode([String: ZoneState].self, from: Data(contentsOf: folder.appendingPathComponent("zones.json")))) ?? [:]
        let seen = (try? JSONDecoder().decode([String: ZoneRef].self, from: Data(contentsOf: folder.appendingPathComponent("seen-zones.json")))) ?? [:]
        return Set(zones.values.map(\.zone)).union(seen.values)
    }

    private static func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }

    // MARK: Transport

    public func prepare(_ conversation: ConversationID, recipients: [TransportAddress], mailboxes: [TransportAddress: MailboxID],
                        seal: @Sendable (TransportAddress, Invitation) throws -> Data) async throws {
        for address in recipients where !Self.canReach(address) { throw TransportError.unsupportedAddress(address.rawValue) }
        if zones[conversation.rawValue] == nil, let seen = seenZones[Self.hash(conversation)] {
            // Another of our devices started or joined this chat, or we did before a reinstall.
            let known = seen.isOurs ? try await db.acceptedParticipants(zone: seen.name) : []
            zones[conversation.rawValue] = ZoneState(zone: seen, participants: known)
            try saveZones()
        }
        var state = zones[conversation.rawValue]
        // A conversation someone else shared with us: they manage the share.
        if let state, !state.zone.isOurs { return }
        let missing = Set(recipients.map(Self.participant)).subtracting(state?.participants ?? [])
        guard state == nil || !missing.isEmpty else { return }
        // Check before creating anything: every new participant needs a mailbox ID for their invitation.
        let newRecipients = recipients.filter { missing.contains(Self.participant($0)) }
        for recipient in newRecipients where mailboxes[recipient] == nil { throw TransportError.noMailbox(recipient.rawValue) }

        let name = state?.zone.name ?? ownZoneName(for: conversation)
        if state == nil { try await db.createZone(name) }
        let profiles = newRecipients.filter(\.isProfile)
        let (url, oneTime) = try await db.share(zone: name, with: recipients.compactMap(Self.user(of:)), links: profiles.count)
        let links = Dictionary(zip(profiles, oneTime), uniquingKeysWith: { a, _ in a })
        for recipient in newRecipients {
            guard let box = mailboxes[recipient] else { continue }
            let link = links[recipient] ?? url
            let sealed = try seal(recipient, Invitation(from: me, conversation: conversation, link: link.absoluteString))
            let recordName = UUID().uuidString.lowercased()
            // Exactly two fields: the recipient's mailbox ID and the sealed invitation.
            try await db.savePublic(CloudRecord(type: "Invite", name: recordName,
                                                strings: ["recipient": box.hex], bytes: ["envelope": sealed]))
            sentInvites[recordName] = SentInvite(zone: name, user: Self.participant(recipient), created: now())
        }
        try saveSentInvites()
        state = ZoneState(zone: ZoneRef(name: name, owner: nil),
                          participants: Set(recipients.map(Self.participant)).union(state?.participants ?? []))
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

    public func join(_ invitation: Invitation, mayWrite: Bool) async throws {
        guard let url = URL(string: invitation.link), url.scheme == "https",
              let host = url.host(), host == "icloud.com" || host.hasSuffix(".icloud.com") else { throw TransportError.invalidLink }
        let zone = try await db.acceptShare(url)
        // If we already have a zone for this chat (both sides started it at once), keep writing
        // there; we read both.
        if mayWrite, zones[invitation.conversation.rawValue] == nil, belongs(zone, to: invitation.conversation, with: invitation.from) {
            zones[invitation.conversation.rawValue] = ZoneState(zone: zone, participants: [])
            try saveZones()
        }
    }

    public func confirm(_ item: InboxItem, in conversation: ConversationID, with other: TransportAddress?) throws {
        guard let route = item.route, let zone = try? JSONDecoder().decode(ZoneRef.self, from: Data(route.utf8)),
              zones[conversation.rawValue] == nil, belongs(zone, to: conversation, with: other) else { return }
        let key = Self.hash(conversation), known = seenZones[key]
        // Prefer our own zone if both sides started the chat at once, so all our devices agree.
        guard known == nil || (zone.isOurs && known?.isOurs == false) else { return }
        seenZones[key] = zone
        try saveSeenZones()
    }

    /// Whether a zone can be this chat's: named after it and, for two people, owned by one of them.
    /// (A further profile's address doesn't name its iCloud user, so there the name must do.)
    private func belongs(_ zone: ZoneRef, to conversation: ConversationID, with other: TransportAddress?) -> Bool {
        guard zone.name.hasSuffix("-" + Self.hash(conversation)) else { return false }
        guard conversation.kind == .direct, let owner = zone.owner, let other, let user = Self.user(of: other) else { return true }
        return owner == user
    }

    public func places() -> Data? {
        var all = seenZones
        for (id, state) in zones { if let id = ConversationID(rawValue: id) { all[Self.hash(id)] = state.zone } }
        return try? JSONEncoder().encode(all)
    }

    private func saveSeenZones() throws {
        try Spool.writeAtomically(try JSONEncoder().encode(seenZones), to: folder.appendingPathComponent("seen-zones.json"),
                                  temporary: temporary, protection: true)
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
        /// When CloudKit saved it. An invitation still waiting after 7 days is dropped.
        var created: Date?
    }

    private func fetch() async throws {
        // Messages: every zone we own or joined. The token is saved only after the items are spooled.
        let tokenURL = folder.appendingPathComponent("changes.token")
        let prefix = ownPrefix, elsewhere = claimedElsewhere
        let changes = try await db.changes(since: try? Data(contentsOf: tokenURL)) { zone in
            zone.isOurs ? zone.name.hasPrefix(prefix) : !elsewhere(zone)
        }
        // Oldest first: CloudKit gives them in no order, and a message must come before the notice
        // that replaced the key it was signed with.
        let envelopes = changes.records.filter { $0.record.type == "Envelope" && isWanted($0.zone, prefix: prefix) }
            .sorted { ($0.record.modified ?? .distantPast) < ($1.record.modified ?? .distantPast) }
        for (zone, record) in envelopes {
            // Our own messages come back too: they may be from another linked device.
            guard let id = UUID(uuidString: record.name),
                  let data = record.bytes["envelope"] ?? record.assets["envelopeFile"] else { continue }
            let route = String(decoding: try JSONEncoder().encode(zone), as: UTF8.self)
            try spool(SpoolEntry(kind: .envelope, route: route, data: data, created: record.modified), id: id)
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
            return InboxItem(id: raw.id, kind: entry.kind, data: entry.data, route: entry.route, sent: entry.created)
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
