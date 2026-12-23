import Foundation
import KeyExchange
@testable import Messaging

/// A clock tests can move forward, shared by the mock iCloud and the phones.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { date } }
    func advance(days: Double) { lock.withLock { date += days * 24 * 60 * 60 } }
    func advance(_ seconds: TimeInterval) { lock.withLock { date += seconds } }
}

/// An in-memory iCloud with several users, enforcing the rules the transport relies on:
/// - a zone is readable and writable only by its owner and by participants who accepted its share;
/// - only participants the owner added can accept a share (no public link access);
/// - the public database has the security roles in docs/CLOUDKIT.md: no World (signed-out) access;
///   signed-in users may create and read; only a record's creator may change or delete it;
/// - public queries need a QUERYABLE index: only `Invite.recipient` has one, and there is no
///   `recordName` index, so the public database can't be listed.
actor MockCloud {
    struct PublicRecord {
        var record: CloudRecord
        var creator: String
    }

    struct Zone {
        var participants: Set<String> = []
        var accepted: Set<String> = []
        var records: [String: CloudRecord] = [:]
        var url: URL?
        /// One-time links: unused until the first person opens one.
        var oneTime: [URL: String?] = [:]
    }

    /// The default zone of each user's private database.
    private(set) var privateItems: [String: [String: Data]] = [:]
    /// What each user downloaded, to check that a profile leaves the others' zones alone.
    private(set) var downloads: [String: Set<String>] = [:]

    private(set) var zones: [String: [String: Zone]] = [:]          // owner → name → zone
    private var publicStore: [PublicRecord] = []
    var publicRecords: [CloudRecord] { publicStore.map(\.record) }
    private(set) var log: [(seq: Int, owner: String, zone: String, record: String)] = []
    private(set) var subscriptions: [String: String] = [:]           // user → alert body
    private var seq = 0
    let clock: TestClock
    /// Hands changes over newest first: CloudKit promises no order.
    private var shuffles = false
    /// Private items larger than CloudKit takes are refused, and every save fails while offline.
    private(set) var isOffline = false
    func shuffle() { shuffles = true }
    func setOffline(_ on: Bool) { isOffline = on }
    /// Fetching single records (attached files) fails, as on a bad connection.
    private var recordsFail = false
    func setRecordsFail(_ on: Bool) { recordsFail = on }
    static let queryable: [String: Set<String>] = ["Invite": ["recipient"]]

    init(clock: TestClock = TestClock()) { self.clock = clock }

    enum Failure: Error, Equatable { case notPermitted, noSuchZone, noSuchShare, notQueryable, offline }

    func createZone(_ name: String, owner: String) {
        if zones[owner]?[name] == nil { zones[owner, default: [:]][name] = Zone() }
    }

    func share(_ name: String, owner: String, with users: [String], links: Int) throws -> (url: URL, oneTime: [URL]) {
        guard var zone = zones[owner]?[name] else { throw Failure.noSuchZone }
        zone.participants.formUnion(users)
        let url = zone.url ?? URL(string: "https://www.icloud.com/share/\(UUID().uuidString.lowercased())")!
        zone.url = url
        let oneTime = (0..<links).map { _ in URL(string: "https://www.icloud.com/share/once-\(UUID().uuidString.lowercased())")! }
        for link in oneTime { zone.oneTime.updateValue(nil, forKey: link) }
        zones[owner]?[name] = zone
        return (url, oneTime)
    }

    private func owner(of zone: ZoneRef, user: String) -> String { zone.owner ?? user }

    private func check(_ zone: ZoneRef, user: String) throws -> (owner: String, zone: Zone) {
        let owner = owner(of: zone, user: user)
        guard let z = zones[owner]?[zone.name] else { throw Failure.noSuchZone }
        guard owner == user || z.accepted.contains(user) else { throw Failure.notPermitted }
        return (owner, z)
    }

    func save(_ record: CloudRecord, in zone: ZoneRef, user: String) throws {
        let (owner, _) = try check(zone, user: user)
        var record = record
        record.modified = clock.now
        zones[owner]?[zone.name]?.records[record.name] = record
        seq += 1
        log.append((seq, owner, zone.name, record.name))
    }

    func record(_ name: String, in zone: ZoneRef, user: String) throws -> CloudRecord? {
        if recordsFail { throw URLError(.networkConnectionLost) }
        return try check(zone, user: user).zone.records[name]
    }

    func changes(user: String, since: Int, wanted: @Sendable (ZoneRef) -> Bool) -> ([(ZoneRef, CloudRecord)], Int) {
        let visible = log.filter { $0.seq > since }.compactMap { entry -> (ZoneRef, CloudRecord)? in
            guard let zone = zones[entry.owner]?[entry.zone], entry.owner == user || zone.accepted.contains(user),
                  let record = zone.records[entry.record] else { return nil }
            let ref = ZoneRef(name: entry.zone, owner: entry.owner == user ? nil : entry.owner)
            guard wanted(ref) else { return nil }
            downloads[user, default: []].insert(entry.zone)
            return (ref, record)
        }
        return (shuffles ? visible.reversed() : visible, seq)
    }

    /// `user == nil` is World: someone not signed in to iCloud.
    func savePublic(_ record: CloudRecord, user: String?) throws {
        guard let user else { throw Failure.notPermitted }
        var record = record
        record.created = clock.now
        publicStore.append(PublicRecord(record: record, creator: user))
    }

    func queryPublic(type: String, field: String, value: String, user: String?) throws -> [CloudRecord] {
        guard user != nil else { throw Failure.notPermitted }                       // no World read
        guard Self.queryable[type]?.contains(field) == true else { throw Failure.notQueryable }
        return publicStore.filter { $0.record.type == type && $0.record.strings[field] == value }.map(\.record)
    }

    /// A query for every record of a type (`TRUEPREDICATE`). CloudKit needs a QUERYABLE
    /// `recordName` index for it, which `Invite` doesn't have.
    func listPublic(type: String, user: String?) throws -> [CloudRecord] {
        guard user != nil else { throw Failure.notPermitted }
        guard Self.queryable[type]?.contains("recordName") == true else { throw Failure.notQueryable }
        return publicStore.filter { $0.record.type == type }.map(\.record)
    }

    func deletePublic(_ names: [String], user: String?) throws {
        for name in names {
            guard let record = publicStore.first(where: { $0.record.name == name }) else { continue }
            guard record.creator == user else { throw Failure.notPermitted }        // creator only
        }
        publicStore.removeAll { names.contains($0.record.name) }
    }

    func acceptedParticipants(zone name: String, owner: String) -> Set<String> {
        zones[owner]?[name]?.accepted ?? []
    }

    func accept(_ url: URL, user: String) throws -> ZoneRef {
        for (owner, ownerZones) in zones {
            for (name, zone) in ownerZones where zone.url == url || zone.oneTime.keys.contains(url) {
                if let holder = zone.oneTime[url] {
                    guard holder == nil || holder == user else { throw Failure.notPermitted }   // used by someone else
                    zones[owner]?[name]?.oneTime[url] = .some(user)
                    zones[owner]?[name]?.participants.insert(user)
                } else {
                    guard zone.participants.contains(user) else { throw Failure.notPermitted }
                }
                zones[owner]?[name]?.accepted.insert(user)
                // Accepting makes the zone's existing records visible to the next fetch.
                for record in zone.records.keys {
                    seq += 1
                    log.append((seq, owner, name, record))
                }
                return ZoneRef(name: name, owner: owner)
            }
        }
        throw Failure.noSuchShare
    }

    func item(_ name: String, user: String) -> Data? { privateItems[user]?[name] }
    func setItem(_ data: Data?, name: String, user: String) { privateItems[user, default: [:]][name] = data }

    func subscribe(user: String, alertBody: String) { subscriptions[user] = alertBody }

    /// Every byte stored anywhere, for checking what Apple could see.
    func allStoredData() -> [Data] {
        let zoneData = zones.values.flatMap(\.values).flatMap(\.records.values).flatMap { r in
            Array(r.bytes.values) + Array(r.assets.values) + r.strings.values.map { Data($0.utf8) }
        }
        let publicData = publicRecords.flatMap { r in Array(r.bytes.values) + r.strings.values.map { Data($0.utf8) } }
        return zoneData + publicData + privateItems.values.flatMap(\.values)
    }
}

/// One user's view of `MockCloud`.
struct MockCloudDatabase: CloudDatabase {
    let cloud: MockCloud
    let user: String

    func currentUser() async throws -> String { user }
    func createZone(_ name: String) async throws { await cloud.createZone(name, owner: user) }
    func share(zone name: String, with users: [String], links: Int) async throws -> (url: URL, oneTime: [URL]) {
        try await cloud.share(name, owner: user, with: users, links: links)
    }
    func save(_ record: CloudRecord, in zone: ZoneRef) async throws { try await cloud.save(record, in: zone, user: user) }
    func record(named name: String, in zone: ZoneRef) async throws -> CloudRecord? { try await cloud.record(name, in: zone, user: user) }

    func changes(since state: Data?, wanted: @Sendable (ZoneRef) -> Bool) async throws -> CloudChanges {
        let since = state.flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0
        let (records, next) = await cloud.changes(user: user, since: since, wanted: wanted)
        return CloudChanges(records: records.map { (zone: $0.0, record: $0.1) }, state: Data(String(next).utf8))
    }

    func savePublic(_ record: CloudRecord) async throws { try await cloud.savePublic(record, user: user) }
    func queryPublic(type: String, field: String, equals value: String) async throws -> [CloudRecord] {
        try await cloud.queryPublic(type: type, field: field, value: value, user: user)
    }
    func deletePublic(_ names: [String]) async throws { try await cloud.deletePublic(names, user: user) }
    func acceptedParticipants(zone name: String) async throws -> Set<String> {
        await cloud.acceptedParticipants(zone: name, owner: user)
    }
    func acceptShare(_ url: URL) async throws -> ZoneRef { try await cloud.accept(url, user: user) }
    func subscribe(alertBody: String) async throws { await cloud.subscribe(user: user, alertBody: alertBody) }
}

/// One user's private items in `MockCloud` (the default zone of their private database).
struct MockPrivateStore: PrivateStore {
    let cloud: MockCloud
    let user: String

    func accountID() async throws -> String { user }
    func get(_ name: String) async throws -> Data? { await cloud.item(name, user: user) }
    func put(_ data: Data, name: String) async throws {
        guard await !cloud.isOffline else { throw MockCloud.Failure.offline }
        guard data.count <= PrivateStoreLimits.maxBytes else { throw PrivateStoreError.tooLarge }
        await cloud.setItem(data, name: name, user: user)
    }
    func delete(_ name: String) async throws { await cloud.setItem(nil, name: name, user: user) }
}
