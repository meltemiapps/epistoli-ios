import Foundation
import GRDB
import SealedStorage
import EpistoliCore

/// One of the devices that share an identity.
public struct LinkedDevice: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var kind: LinkCode.Device
    /// Seconds since 1970.
    public var linkedAt: Double
    public var removedAt: Double?

    public init(id: UUID, name: String, kind: LinkCode.Device, linkedAt: Date, removedAt: Double? = nil) {
        self.id = id
        self.name = name
        self.kind = kind
        self.linkedAt = linkedAt.timeIntervalSince1970
        self.removedAt = removedAt
    }

    public var isRemoved: Bool { removedAt != nil }
}

/// The requests that make other devices erase themselves, one for each, sealed with the key they
/// know before that key is changed. Kept until iCloud has them.
public struct RemovalNotice: Codable, Equatable, Sendable {
    struct Request: Codable, Equatable, Sendable {
        var name: String
        var sealed: Data
    }
    var requests: [Request]
    /// Items nobody needs any more, to delete.
    var obsolete: [String]
    /// The key's fingerprint. Not sent before the key has changed.
    var signer: String
}

/// What this device knows about linked devices, in the profile's encrypted database.
public final class SyncStore: Sendable {
    private let db: SealedQueue

    public init(db: SealedQueue) { self.db = db }

    /// Migration names must never change.
    public static func registerMigrations(in migrator: inout DatabaseMigrator) {
        migrator.registerMigration("sync.v1") { db in
            try db.create(table: "linkedDevice") { t in
                t.primaryKey("id", .text)
                t.column("data", .blob).notNull()
            }
            try db.create(table: "syncValue") { t in
                t.primaryKey("name", .text)
                t.column("value", .blob).notNull()
            }
            try db.create(table: "usedLinkCode") { t in
                t.primaryKey("id", .text)
                t.column("usedAt", .double).notNull()
            }
            try db.create(table: "keyAnnouncement") { t in
                t.primaryKey("conversation", .text)
                t.column("signer", .text).notNull()
            }
        }
    }

    // MARK: Devices

    /// This device's own ID in the list.
    public func thisDevice() throws -> UUID {
        if let data = try value("device"), let id = UUID(uuidString: String(decoding: data, as: UTF8.self)) { return id }
        let id = UUID()
        try setThisDevice(id)
        return id
    }

    func setThisDevice(_ id: UUID) throws { try set(Data(id.uuidString.utf8), for: "device") }

    /// Every device ever linked, this one included, oldest first. Empty until the first link.
    public func devices() throws -> [LinkedDevice] {
        try db.read { try Data.fetchAll($0, sql: "SELECT data FROM linkedDevice") }
            .map { try JSONDecoder().decode(LinkedDevice.self, from: $0) }
            .sorted { ($0.linkedAt, $0.id.uuidString) < ($1.linkedAt, $1.id.uuidString) }
    }

    /// Adds a device, or its removal. A removal is final: a removed device can't put itself back.
    /// Returns whether anything changed.
    @discardableResult
    public func merge(_ device: LinkedDevice) throws -> Bool {
        try db.write { db in
            let known = try Data.fetchOne(db, sql: "SELECT data FROM linkedDevice WHERE id = ?", arguments: [device.id.uuidString])
                .map { try JSONDecoder().decode(LinkedDevice.self, from: $0) }
            guard known == nil || (known?.isRemoved == false && device.isRemoved) else { return false }
            try db.execute(sql: "INSERT OR REPLACE INTO linkedDevice (id, data) VALUES (?, ?)",
                           arguments: [device.id.uuidString, try JSONEncoder().encode(device)])
            return true
        }
    }

    /// Forgets every device and what was exchanged with them, for a new key or a new identity.
    /// A request to other devices to erase themselves is still delivered.
    public func reset() throws {
        try db.write { db in
            try db.execute(sql: "DELETE FROM linkedDevice")
            try db.execute(sql: "DELETE FROM syncValue WHERE name <> ?", arguments: [Self.removal])
        }
    }

    // MARK: Being linked

    private static let installing = "installing"

    /// A link was being put in place here and didn't finish: this copy must be erased, because no
    /// other device can see or remove it.
    public func isInstalling() throws -> Bool { try value(Self.installing) != nil }
    func setInstalling(_ on: Bool) throws { try set(on ? Data([1]) : nil, for: Self.installing) }

    /// Where the chats' messages are, from the phone that linked this device.
    public func places() throws -> Data? { try value("places") }
    func setPlaces(_ data: Data?) throws { try set(data, for: "places") }

    // MARK: Removing the other devices with a key change

    private static let removal = "removal"

    /// Not yet delivered. There can be several, after several key changes without a connection.
    public func removals() throws -> [RemovalNotice] {
        try value(Self.removal).map { try JSONDecoder().decode([RemovalNotice].self, from: $0) } ?? []
    }

    /// Adds a notice, in place of an earlier one for the same key. `nil` changes nothing.
    public func add(_ notice: RemovalNotice?) throws {
        guard let notice else { return }
        try setRemovals(removals().filter { $0.signer != notice.signer } + [notice])
    }

    func setRemovals(_ notices: [RemovalNotice]) throws {
        try set(notices.isEmpty ? nil : JSONEncoder().encode(notices), for: Self.removal)
    }

    private static let changing = "changingKey"

    /// Just before the key with this fingerprint is replaced.
    public func beginKeyChange(from fingerprint: String) throws { try set(Data(fingerprint.utf8), for: Self.changing) }

    /// At launch: the app may have stopped between replacing the key and forgetting the devices
    /// that only know the old one.
    public func finishKeyChange(current fingerprint: String) throws {
        guard let old = try value(Self.changing) else { return }
        if old == Data(fingerprint.utf8) { try set(nil, for: Self.changing) } else { try reset() }
    }

    // MARK: After a reinstall

    private static let resumed = "resumed"

    /// The app was deleted and installed again, and its key is still here: this is the same device
    /// as before in the others' lists, so that it can be unlinked and gets back in step.
    public func resume(as device: UUID) throws {
        guard try devices().isEmpty else { return }
        try setThisDevice(device)
        try setResumed(true)
    }

    func isResumed() throws -> Bool { try value(Self.resumed) != nil }
    func setResumed(_ on: Bool) throws { try set(on ? Data([1]) : nil, for: Self.resumed) }

    // MARK: Small values

    func value(_ name: String) throws -> Data? {
        try db.read { try Data.fetchOne($0, sql: "SELECT value FROM syncValue WHERE name = ?", arguments: [name]) }
    }

    func set(_ value: Data?, for name: String) throws {
        guard let value else { return try db.write { try $0.execute(sql: "DELETE FROM syncValue WHERE name = ?", arguments: [name]) } }
        try db.write { try $0.execute(sql: "INSERT OR REPLACE INTO syncValue (name, value) VALUES (?, ?)", arguments: [name, value]) }
    }

    // MARK: Link codes

    /// Marks a link code as used. `false` if it was used before.
    func use(linkCode id: String, at now: Date) throws -> Bool {
        try db.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO usedLinkCode (id, usedAt) VALUES (?, ?)", arguments: [id, now.timeIntervalSince1970])
            return db.changesCount > 0
        }
    }

    // MARK: Key-change notices still to send

    public func queueAnnouncements(_ conversations: [ConversationID], signer fingerprint: String) throws {
        try db.write { db in
            for id in conversations {
                // Keep an older one: its members still know only that key.
                try db.execute(sql: "INSERT OR IGNORE INTO keyAnnouncement (conversation, signer) VALUES (?, ?)", arguments: [id.rawValue, fingerprint])
            }
        }
    }

    public func announcements() throws -> [(conversation: ConversationID, signer: String)] {
        try db.read { try Row.fetchAll($0, sql: "SELECT * FROM keyAnnouncement ORDER BY conversation") }.compactMap { row in
            ConversationID(rawValue: row["conversation"]).map { ($0, row["signer"]) }
        }
    }

    public func removeAnnouncement(_ id: ConversationID) throws {
        try db.write { try $0.execute(sql: "DELETE FROM keyAnnouncement WHERE conversation = ?", arguments: [id.rawValue]) }
    }
}
