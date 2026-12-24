import Foundation
import GRDB
import SealedStorage
import EpistoliCore

/// Contacts and their key history, in the SQLCipher database. Public keys only.
public final class ContactStore: Sendable {
    private let db: SealedQueue

    public init(db: SealedQueue) {
        self.db = db
    }

    /// Adds this store's tables to the app's migrator. Migration names must never change.
    public static func registerMigrations(in migrator: inout DatabaseMigrator) {
        migrator.registerMigration("contacts.v1") { db in
            try db.create(table: "contact") { t in
                t.primaryKey("id", .text)
                t.column("displayName", .text).notNull()
                t.column("address", .text).notNull().unique()
                t.column("keyChangedAt", .datetime)
                t.column("createdAt", .datetime).notNull()
            }
            try db.create(table: "contactKey") { t in
                t.autoIncrementedPrimaryKey("id")
                t.belongsTo("contact", onDelete: .cascade).notNull()
                t.column("fingerprint", .text).notNull()
                t.column("publicKey", .blob).notNull()
                t.column("source", .text).notNull()
                t.column("firstSeen", .datetime).notNull()
                t.column("replacedAt", .datetime)
            }
            try db.create(index: "contactKey_fingerprint", on: "contactKey", columns: ["fingerprint"])
        }
        migrator.registerMigration("contacts.v2-mailbox") { db in
            try db.alter(table: "contact") { t in t.add(column: "mailbox", .text) }
        }
        migrator.registerMigration("contacts.v3-blocked") { db in
            try db.alter(table: "contact") { t in t.add(column: "blockedAt", .datetime) }
        }
        // 1.1.0, linked devices: when each contact last changed, and which were deleted.
        migrator.registerMigration("contacts.v4-sync") { db in
            try db.alter(table: "contact") { t in t.add(column: "updatedAt", .double).notNull().defaults(to: 0) }
            try db.create(table: "deletedContact") { t in
                t.primaryKey("address", .text)
                t.column("deletedAt", .double).notNull()
            }
        }
    }

    /// Every contact, by name.
    public func all() throws -> [Contact] {
        try db.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM contact ORDER BY displayName COLLATE NOCASE, createdAt")
                .map { try Self.contact(from: $0, in: db) }
        }
    }

    public func contact(id: UUID) throws -> Contact? {
        try db.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM contact WHERE id = ?", arguments: [id.uuidString])
                .map { try Self.contact(from: $0, in: db) }
        }
    }

    /// Applies a scanned or pasted key (see `ContactRules`) and saves the result, atomically.
    /// - Parameter changedAt: for a key that arrived by itself (a group introduction, a key-change
    ///   notice), when it was sent. It then never overrides something the person did later on
    ///   another linked device, such as scanning the new code.
    @discardableResult
    public func offer(_ offer: OfferedKey, from me: Identity, now: Date = Date(), changedAt: Date? = nil) throws
        -> (contact: Contact, outcome: KeyOfferOutcome) {
        try db.write { db in
            let existing = try Row.fetchOne(db, sql: "SELECT * FROM contact WHERE address = ?", arguments: [offer.address.rawValue])
                .map { try Self.contact(from: $0, in: db) }
            let sameKey = try Row.fetchOne(db, sql: """
                SELECT contact.* FROM contact JOIN contactKey ON contactKey.contactId = contact.id
                WHERE contactKey.fingerprint = ? AND contactKey.replacedAt IS NULL LIMIT 1
                """, arguments: [offer.fingerprint])
                .map { try Self.contact(from: $0, in: db) }
            let result = try ContactRules.apply(offer, to: existing, contactWithSameKey: sameKey,
                                                ownFingerprint: me.fingerprint.hex, ownAddress: me.address, now: now)
            try Self.save(result.contact, isNew: existing == nil, now: now, in: db)
            if result.outcome != .unchanged || result.contact != existing {
                // Someone deleted here and then introduced again by a group: later than the deletion,
                // or another linked device would delete them again.
                let deleted = try Double.fetchOne(db, sql: "SELECT deletedAt FROM deletedContact WHERE address = ?", arguments: [offer.address.rawValue])
                let time = max((changedAt ?? now).timeIntervalSince1970, (deleted ?? 0) + 0.001)
                try Self.touch(result.contact.id, at: Date(timeIntervalSince1970: time), in: db)
            }
            try db.execute(sql: "DELETE FROM deletedContact WHERE address = ?", arguments: [offer.address.rawValue])
            return result
        }
    }

    public func rename(_ id: UUID, to name: String, now: Date = Date()) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try db.write {
            try $0.execute(sql: "UPDATE contact SET displayName = ? WHERE id = ?", arguments: [trimmed, id.uuidString])
            try Self.touch(id, at: now, in: $0)
        }
    }

    /// Blocks or unblocks a contact. Blocking keeps their key and history.
    public func setBlocked(_ id: UUID, _ blocked: Bool, now: Date = Date()) throws {
        try db.write {
            try $0.execute(sql: "UPDATE contact SET blockedAt = ? WHERE id = ?", arguments: [blocked ? now : nil, id.uuidString])
            try Self.touch(id, at: now, in: $0)
        }
    }

    /// Replaces every contact with `contacts`, atomically: used to restore a key backup on a
    /// new or reset phone. Ids, names, mailboxes, key histories, verification and blocks are kept.
    public func replaceAll(with contacts: [Contact], now: Date = Date()) throws {
        try db.write { db in
            try db.execute(sql: "DELETE FROM contact")
            try db.execute(sql: "DELETE FROM deletedContact")
            for contact in contacts { try Self.save(contact, isNew: true, now: now, in: db) }
        }
    }

    public func delete(_ id: UUID, now: Date = Date()) throws {
        try db.write { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT address, updatedAt FROM contact WHERE id = ?", arguments: [id.uuidString]) else { return }
            try Self.markDeleted(row["address"], at: Self.later(than: row["updatedAt"], now), in: db)
        }
    }

    // MARK: Linked devices

    /// Every contact with the time of its last change, and the deleted ones, for `SyncEngine`.
    public func syncSnapshot() throws -> (contacts: [(contact: Contact, changed: Double)], deleted: [String: Double]) {
        try db.read { db in
            let contacts = try Row.fetchAll(db, sql: "SELECT * FROM contact ORDER BY address").map { row in
                (contact: try Self.contact(from: row, in: db), changed: row["updatedAt"] as Double)
            }
            let deleted = try Row.fetchAll(db, sql: "SELECT * FROM deletedContact").map { ($0["address"] as String, $0["deletedAt"] as Double) }
            return (contacts, Dictionary(deleted, uniquingKeysWith: max))
        }
    }

    /// A contact as another of our linked devices has it. The later change wins; on a tie, both
    /// devices pick the same one. Returns whether anything changed here.
    @discardableResult
    public func merge(_ contact: Contact, changed: Double, now: Date = Date()) throws -> Bool {
        try db.write { db in
            let address = contact.address.rawValue
            if let deleted = try Double.fetchOne(db, sql: "SELECT deletedAt FROM deletedContact WHERE address = ?", arguments: [address]),
               deleted >= changed { return false }
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM contact WHERE address = ?", arguments: [address]) else {
                var contact = contact
                // The same id is kept across devices unless something here already has it.
                if try Bool.fetchOne(db, sql: "SELECT 1 FROM contact WHERE id = ?", arguments: [contact.id.uuidString]) == true { contact.id = UUID() }
                try Self.save(contact, isNew: true, now: now, in: db)
                try Self.touch(contact.id, exactly: changed, in: db)
                try db.execute(sql: "DELETE FROM deletedContact WHERE address = ?", arguments: [address])
                return true
            }
            let mine = try Self.contact(from: row, in: db)
            let myChange: Double = row["updatedAt"]
            var theirs = contact
            theirs.id = mine.id
            guard theirs != mine else {
                if changed > myChange { try Self.touch(mine.id, exactly: changed, in: db) }
                return false
            }
            guard changed > myChange || (changed == myChange && Self.tieBreak(theirs) > Self.tieBreak(mine)) else { return false }
            try Self.save(theirs, isNew: false, now: now, in: db)
            try db.execute(sql: "UPDATE contact SET displayName = ?, blockedAt = ? WHERE id = ?",
                           arguments: [theirs.displayName, theirs.blockedAt, mine.id.uuidString])
            try Self.touch(mine.id, exactly: changed, in: db)
            return true
        }
    }

    /// Another linked device deleted this contact. Returns whether it was still here.
    @discardableResult
    public func mergeDeletion(of address: TransportAddress, at deleted: Double) throws -> Bool {
        try db.write { db in
            if let changed = try Double.fetchOne(db, sql: "SELECT updatedAt FROM contact WHERE address = ?", arguments: [address.rawValue]) {
                guard deleted > changed else { return false }
                try Self.markDeleted(address.rawValue, at: deleted, in: db)
                return true
            }
            let known = try Double.fetchOne(db, sql: "SELECT deletedAt FROM deletedContact WHERE address = ?", arguments: [address.rawValue]) ?? 0
            if deleted > known { try Self.markDeleted(address.rawValue, at: deleted, in: db) }
            return false
        }
    }

    private static func markDeleted(_ address: String, at time: Double, in db: Database) throws {
        try db.execute(sql: "DELETE FROM contact WHERE address = ?", arguments: [address])
        try db.execute(sql: "INSERT OR REPLACE INTO deletedContact (address, deletedAt) VALUES (?, ?)", arguments: [address, time])
    }

    /// Always later than the last change, even if the clock was put back.
    private static func later(than last: Double, _ now: Date) -> Double { max(now.timeIntervalSince1970, last + 0.001) }

    private static func touch(_ id: UUID, at now: Date, in db: Database) throws {
        guard let last = try Double.fetchOne(db, sql: "SELECT updatedAt FROM contact WHERE id = ?", arguments: [id.uuidString]) else { return }
        try touch(id, exactly: later(than: last, now), in: db)
    }

    private static func touch(_ id: UUID, exactly time: Double, in db: Database) throws {
        try db.execute(sql: "UPDATE contact SET updatedAt = ? WHERE id = ?", arguments: [time, id.uuidString])
    }

    /// The same on every device, whatever the contact's local id. A scanned key wins over one that wasn't.
    private static func tieBreak(_ c: Contact) -> String {
        let key = c.currentKey
        return "\(c.verification == .verified ? 1 : 0)|\(c.keys.count)|\(key.fingerprint)|\(c.isBlocked ? 1 : 0)|\(c.displayName)|\(c.mailbox?.hex ?? "")"
    }

    // MARK: Rows

    private static func save(_ contact: Contact, isNew: Bool, now: Date, in db: Database) throws {
        if isNew {
            try db.execute(sql: """
                INSERT INTO contact (id, displayName, address, keyChangedAt, createdAt, mailbox, blockedAt) VALUES (?, ?, ?, ?, ?, ?, ?)
                """, arguments: [contact.id.uuidString, contact.displayName, contact.address.rawValue, contact.keyChangedAt, now,
                                 contact.mailbox?.hex, contact.blockedAt])
        } else {
            // The scanner may have renamed the contact; a code's name never overwrites it.
            try db.execute(sql: "UPDATE contact SET keyChangedAt = ?, mailbox = ? WHERE id = ?",
                           arguments: [contact.keyChangedAt, contact.mailbox?.hex, contact.id.uuidString])
        }
        // Rewrite the history: it is small (a few keys) and this keeps rows and model identical.
        try db.execute(sql: "DELETE FROM contactKey WHERE contactId = ?", arguments: [contact.id.uuidString])
        for key in contact.keys {
            try db.execute(sql: """
                INSERT INTO contactKey (contactId, fingerprint, publicKey, source, firstSeen, replacedAt)
                VALUES (?, ?, ?, ?, ?, ?)
                """, arguments: [contact.id.uuidString, key.fingerprint, key.publicKey, key.source.rawValue, key.firstSeen, key.replacedAt])
        }
    }

    private static func contact(from row: Row, in db: Database) throws -> Contact {
        let id: String = row["id"]
        let keys = try Row.fetchAll(db, sql: "SELECT * FROM contactKey WHERE contactId = ? ORDER BY id", arguments: [id]).map { k in
            ContactKey(fingerprint: k["fingerprint"], publicKey: k["publicKey"],
                       source: KeySource(rawValue: k["source"]) ?? .receivedOtherwise,
                       firstSeen: k["firstSeen"], replacedAt: k["replacedAt"])
        }
        guard let uuid = UUID(uuidString: id), let address = TransportAddress(rawValue: row["address"]), !keys.isEmpty else {
            throw DatabaseError(message: "corrupt contact row \(id)")
        }
        let mailbox = (row["mailbox"] as String?).flatMap(MailboxID.init(hex:))
        return Contact(id: uuid, displayName: row["displayName"], address: address, keys: keys, keyChangedAt: row["keyChangedAt"],
                       mailbox: mailbox, blockedAt: row["blockedAt"])
    }
}
