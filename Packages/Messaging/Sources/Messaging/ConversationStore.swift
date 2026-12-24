import Foundation
import GRDB
import SealedStorage
import EpistoliCore

/// A chat as this phone sees it.
public struct Conversation: Equatable, Sendable, Identifiable {
    public var id: ConversationID
    /// Groups only; a direct chat shows the contact's name.
    public var title: String?
    /// Everyone except us.
    public var members: [TransportAddress]
    /// PGP for the messages we send (on by default). Shared: changing it tells the other members.
    public var pgp: Bool
    /// The highest Lamport counter seen in this chat.
    public var lamport: UInt64
    public var lastActivity: Date
    public var lastMessage: ChatMessage?
    /// Received texts and files not read yet. Notices don't count.
    public var unread = 0

    public var kind: ConversationKind { id.kind }
}

public struct ChatMessage: Equatable, Sendable, Identifiable {
    public var id: UUID
    public var conversation: ConversationID
    public var sender: TransportAddress
    public var outgoing: Bool
    public var lamport: UInt64
    public var sentAt: Date
    /// Whether this message travelled PGP-encrypted (`false`: signed, TLS only).
    public var pgp: Bool
    public var content: MessageContent

    public init(id: UUID, conversation: ConversationID, sender: TransportAddress, outgoing: Bool, lamport: UInt64,
                sentAt: Date, pgp: Bool, content: MessageContent) {
        self.id = id
        self.conversation = conversation
        self.sender = sender
        self.outgoing = outgoing
        self.lamport = lamport
        self.sentAt = sentAt
        self.pgp = pgp
        self.content = content
    }

    var orderKey: (lamport: UInt64, sender: String, id: UUID) { (lamport, sender.rawValue, id) }
}

/// Conversations, messages and attachments, in the SQLCipher database next to the contacts.
/// Attachments are kept decrypted only inside the encrypted database.
public final class ConversationStore: Sendable {
    private let db: SealedQueue

    public init(db: SealedQueue) { self.db = db }

    /// Adds this store's tables to the app's migrator. Migration names must never change.
    public static func registerMigrations(in migrator: inout DatabaseMigrator) {
        migrator.registerMigration("messaging.v1") { db in
            try db.create(table: "conversation") { t in
                t.primaryKey("id", .text)
                t.column("title", .text)
                t.column("pgp", .boolean).notNull()
                t.column("pgpLamport", .integer).notNull().defaults(to: 0)
                t.column("lamport", .integer).notNull()
                t.column("createdAt", .datetime).notNull()
                t.column("lastActivity", .datetime).notNull()
            }
            try db.create(table: "conversationMember") { t in
                t.belongsTo("conversation", onDelete: .cascade).notNull()
                t.column("address", .text).notNull()
                t.primaryKey(["conversationId", "address"])
            }
            try db.create(table: "attachment") { t in
                t.primaryKey("id", .text)
                t.column("data", .blob).notNull()
            }
            try db.create(table: "message") { t in
                t.primaryKey("id", .text)
                t.belongsTo("conversation", onDelete: .cascade).notNull()
                t.column("sender", .text).notNull()
                t.column("outgoing", .boolean).notNull()
                t.column("lamport", .integer).notNull()
                t.column("sentAt", .datetime).notNull()
                t.column("receivedAt", .datetime).notNull()
                t.column("pgp", .boolean).notNull()
                t.column("content", .blob).notNull()
                t.column("attachmentId", .text).references("attachment", onDelete: .setNull)
            }
            try db.create(index: "message_order", on: "message", columns: ["conversationId", "lamport"])
        }
        // 1.1.0: read state, for each message by itself: counters are chosen by senders, and two
        // messages can have the same one. Everything received before the update counts as read.
        migrator.registerMigration("messaging.v2-read") { db in
            try db.alter(table: "message") { t in t.add(column: "read", .boolean).notNull().defaults(to: true) }
            try db.create(index: "message_unread", on: "message", columns: ["conversationId", "read"])
            // Read on another linked device before the message got here.
            try db.create(table: "readElsewhere") { t in
                t.autoIncrementedPrimaryKey("position")
                t.column("id", .text).notNull().unique()
            }
            // A linked device: what iCloud had before this moment is older than the history it was given.
            try db.create(table: "readBefore") { t in t.column("time", .double).notNull() }
        }
    }

    // MARK: Reading

    /// Every conversation, most recent first, each with its last message.
    public func conversations() throws -> [Conversation] {
        try db.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM conversation ORDER BY lastActivity DESC").map { try Self.conversation($0, in: db) }
        }
    }

    public func conversation(_ id: ConversationID) throws -> Conversation? {
        try db.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM conversation WHERE id = ?", arguments: [id.rawValue]).map { try Self.conversation($0, in: db) }
        }
    }

    /// Messages in display order (`Lamport.precedes`).
    public func messages(in id: ConversationID) throws -> [ChatMessage] {
        try db.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM message WHERE conversationId = ?", arguments: [id.rawValue])
                .map(Self.message)
                .sorted { Lamport.precedes($0.orderKey, $1.orderKey) }
        }
    }

    public func hasAttachmentData(of message: UUID) throws -> Bool {
        try db.read {
            try Bool.fetchOne($0, sql: "SELECT attachmentId IS NOT NULL FROM message WHERE id = ?", arguments: [message.uuidString]) ?? false
        }
    }

    /// The file of an attachment message, or `nil` if it isn't on this device.
    public func attachmentData(of message: UUID) throws -> Data? {
        try db.read {
            try Data.fetchOne($0, sql: "SELECT attachment.data FROM attachment JOIN message ON message.attachmentId = attachment.id WHERE message.id = ?",
                              arguments: [message.uuidString])
        }
    }

    /// The message is stored, and so is its attachment. A linked device gets earlier messages from
    /// the phone without their files, and fills them in when the originals arrive.
    public func isComplete(_ id: UUID) throws -> Bool {
        try db.read {
            guard let row = try Row.fetchOne($0, sql: "SELECT content, attachmentId FROM message WHERE id = ?", arguments: [id.uuidString]) else { return false }
            guard row["attachmentId"] as String? == nil else { return true }
            if case .attachment = try WireJSON.decoder.decode(MessageContent.self, from: row["content"] as Data) { return false }
            return true
        }
    }

    public func hasMessage(_ id: UUID) throws -> Bool {
        try db.read { try Bool.fetchOne($0, sql: "SELECT 1 FROM message WHERE id = ?", arguments: [id.uuidString]) ?? false }
    }

    // MARK: Writing

    /// Creates the conversation if it doesn't exist yet. Returns the stored one.
    @discardableResult
    public func create(_ id: ConversationID, title: String?, members: [TransportAddress], pgp: Bool = true, now: Date) throws -> Conversation {
        try db.write { db in
            if try Row.fetchOne(db, sql: "SELECT id FROM conversation WHERE id = ?", arguments: [id.rawValue]) == nil {
                try db.execute(sql: "INSERT INTO conversation (id, title, pgp, lamport, createdAt, lastActivity) VALUES (?, ?, ?, 0, ?, ?)",
                               arguments: [id.rawValue, title, pgp, now, now])
                for member in Set(members) {
                    try db.execute(sql: "INSERT INTO conversationMember (conversationId, address) VALUES (?, ?)",
                                   arguments: [id.rawValue, member.rawValue])
                }
            }
            return try Self.conversation(try Row.fetchOne(db, sql: "SELECT * FROM conversation WHERE id = ?", arguments: [id.rawValue])!, in: db)
        }
    }

    /// Takes the next Lamport counter for a message we're about to send.
    public func nextLamport(in id: ConversationID) throws -> UInt64 {
        try db.write { db in
            let local = try Int64.fetchOne(db, sql: "SELECT lamport FROM conversation WHERE id = ?", arguments: [id.rawValue]) ?? 0
            let next = Lamport.next(after: UInt64(max(0, local)))
            try db.execute(sql: "UPDATE conversation SET lamport = ? WHERE id = ?", arguments: [Int64(next), id.rawValue])
            return next
        }
    }

    /// Saves a message (sent or received), merges its Lamport counter and applies a PGP setting
    /// change. A message already stored (same ID) is ignored. Returns `false` for a duplicate.
    @discardableResult
    public func insert(_ message: ChatMessage, attachment: Data? = nil, sent: Date? = nil, now: Date) throws -> Bool {
        try db.write { db in
            if let row = try Row.fetchOne(db, sql: "SELECT attachmentId FROM message WHERE id = ?", arguments: [message.id.uuidString]) {
                // Known already. Only a missing file is filled in; nothing stored is ever changed.
                guard row["attachmentId"] as String? == nil, let attachment else { return false }
                let id = try Self.store(attachment, of: message, in: db)
                try db.execute(sql: "UPDATE message SET attachmentId = ? WHERE id = ?", arguments: [id, message.id.uuidString])
                return false
            }
            var attachmentID: String?
            if case .attachment = message.content, let attachment { attachmentID = try Self.store(attachment, of: message, in: db) }
            let id = message.id.uuidString
            let read = try message.outgoing || message.content.isNotice
                || Bool.fetchOne(db, sql: "SELECT 1 FROM readElsewhere WHERE id = ?", arguments: [id]) == true
                || sent != nil && Bool.fetchOne(db, sql: "SELECT 1 FROM readBefore WHERE time > ?", arguments: [sent?.timeIntervalSince1970]) == true
            try db.execute(sql: "DELETE FROM readElsewhere WHERE id = ?", arguments: [id])
            try db.execute(sql: """
                INSERT INTO message (id, conversationId, sender, outgoing, lamport, sentAt, receivedAt, pgp, content, attachmentId, read)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [id, message.conversation.rawValue, message.sender.rawValue, message.outgoing,
                                 Int64(clamping: message.lamport), message.sentAt, now, message.pgp,
                                 try WireJSON.encoder.encode(message.content), attachmentID, read])
            let row = try Row.fetchOne(db, sql: "SELECT lamport, pgpLamport FROM conversation WHERE id = ?", arguments: [message.conversation.rawValue])
            let local = UInt64(max(0, row?["lamport"] as Int64? ?? 0))
            try db.execute(sql: "UPDATE conversation SET lamport = ?, lastActivity = ? WHERE id = ?",
                           arguments: [Int64(clamping: Lamport.merge(local: local, received: message.lamport)), now, message.conversation.rawValue])
            // The latest setting wins, by Lamport counter, so every member ends up with the same one.
            if case .pgpSetting(let on) = message.content, Int64(clamping: message.lamport) >= (row?["pgpLamport"] as Int64? ?? 0) {
                try db.execute(sql: "UPDATE conversation SET pgp = ?, pgpLamport = ? WHERE id = ?",
                               arguments: [on, Int64(clamping: message.lamport), message.conversation.rawValue])
            }
            return true
        }
    }

    /// Files are kept under the message's own ID, not the ID its sender chose: a sender who learnt
    /// another file's ID could otherwise replace that file.
    private static func store(_ data: Data, of message: ChatMessage, in db: Database) throws -> String {
        let id = message.id.uuidString
        try db.execute(sql: "INSERT OR REPLACE INTO attachment (id, data) VALUES (?, ?)", arguments: [id, data])
        return id
    }

    /// Marks everything here in the chat as read. Returns whether anything changed.
    @discardableResult
    public func markRead(_ id: ConversationID) throws -> Bool {
        try db.write { db in
            try db.execute(sql: "UPDATE message SET read = 1 WHERE conversationId = ? AND read = 0", arguments: [id.rawValue])
            return db.changesCount > 0
        }
    }

    /// How many read messages linked devices tell each other about, newest first.
    static let sharedReadLimit = 2000

    /// Older messages, by the server's time, count as read when they arrive.
    func setReadBefore(_ time: Date?) throws {
        try db.write { db in
            try db.execute(sql: "DELETE FROM readBefore")
            if let time { try db.execute(sql: "INSERT INTO readBefore (time) VALUES (?)", arguments: [time.timeIntervalSince1970]) }
        }
    }

    /// The newest received messages that have been read here.
    func readMessages(limit: Int = sharedReadLimit) throws -> [UUID] {
        try db.read {
            try String.fetchAll($0, sql: "SELECT id FROM message WHERE read = 1 AND outgoing = 0 ORDER BY receivedAt DESC, id LIMIT ?",
                                arguments: [limit])
        }.compactMap(UUID.init(uuidString:))
    }

    /// Read on another linked device. One that isn't here yet is remembered until it arrives.
    /// Returns whether anything here changed.
    @discardableResult
    func markRead(elsewhere ids: [UUID], limit: Int = sharedReadLimit) throws -> Bool {
        try db.write { db in
            var changed = false
            for id in ids.prefix(limit).map(\.uuidString) {
                if let read = try Bool.fetchOne(db, sql: "SELECT read FROM message WHERE id = ?", arguments: [id]) {
                    guard !read else { continue }
                    try db.execute(sql: "UPDATE message SET read = 1 WHERE id = ?", arguments: [id])
                    changed = true
                } else {
                    try db.execute(sql: "INSERT OR IGNORE INTO readElsewhere (id) VALUES (?)", arguments: [id])
                }
            }
            try db.execute(sql: "DELETE FROM readElsewhere WHERE position <= (SELECT MAX(position) FROM readElsewhere) - ?",
                           arguments: [5 * Self.sharedReadLimit])
            return changed
        }
    }

    /// From a linked device: the chat's PGP setting and counter, for a chat this device just learnt about.
    func adopt(_ id: ConversationID, pgp: Bool, lamport: UInt64) throws {
        try db.write { db in
            try db.execute(sql: """
                UPDATE conversation SET pgp = CASE WHEN pgpLamport = 0 THEN ? ELSE pgp END, lamport = MAX(lamport, ?)
                WHERE id = ?
                """, arguments: [pgp, Int64(clamping: lamport), id.rawValue])
        }
    }

    public func delete(_ id: ConversationID) throws {
        try db.write { db in
            try db.execute(sql: """
                DELETE FROM attachment WHERE id IN (SELECT attachmentId FROM message WHERE conversationId = ? AND attachmentId IS NOT NULL)
                """, arguments: [id.rawValue])
            try db.execute(sql: "DELETE FROM conversation WHERE id = ?", arguments: [id.rawValue])
        }
    }

    // MARK: Rows

    private static func conversation(_ row: Row, in db: Database) throws -> Conversation {
        let raw: String = row["id"]
        guard let id = ConversationID(rawValue: raw) else { throw DatabaseError(message: "corrupt conversation id \(raw)") }
        let members = try String.fetchAll(db, sql: "SELECT address FROM conversationMember WHERE conversationId = ? ORDER BY address",
                                          arguments: [raw]).compactMap(TransportAddress.init(rawValue:))
        let last = try Row.fetchAll(db, sql: "SELECT * FROM message WHERE conversationId = ? ORDER BY lamport DESC LIMIT 8", arguments: [raw])
            .map(message).max { Lamport.precedes($0.orderKey, $1.orderKey) }
        let unread = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message WHERE conversationId = ? AND read = 0", arguments: [raw]) ?? 0
        return Conversation(id: id, title: row["title"], members: members, pgp: row["pgp"],
                            lamport: UInt64(max(0, row["lamport"] as Int64)), lastActivity: row["lastActivity"], lastMessage: last,
                            unread: unread)
    }

    private static func message(_ row: Row) throws -> ChatMessage {
        let id: String = row["id"], conversation: String = row["conversationId"], sender: String = row["sender"]
        guard let uuid = UUID(uuidString: id), let cid = ConversationID(rawValue: conversation),
              let from = TransportAddress(rawValue: sender) else { throw DatabaseError(message: "corrupt message row \(id)") }
        return ChatMessage(id: uuid, conversation: cid, sender: from, outgoing: row["outgoing"], lamport: UInt64(max(0, row["lamport"] as Int64)),
                           sentAt: row["sentAt"], pgp: row["pgp"],
                           content: try WireJSON.decoder.decode(MessageContent.self, from: row["content"] as Data))
    }
}
