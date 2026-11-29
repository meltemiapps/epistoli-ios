import Foundation
@testable import Messaging

/// A clock tests can move forward, shared by the mock iCloud and the phones.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { date } }
    func advance(days: Double) { lock.withLock { date += days * 24 * 60 * 60 } }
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
    }

    private(set) var zones: [String: [String: Zone]] = [:]          // owner → name → zone
    private var publicStore: [PublicRecord] = []
    var publicRecords: [CloudRecord] { publicStore.map(\.record) }
    private(set) var log: [(seq: Int, owner: String, zone: String, record: String)] = []
    private(set) var subscriptions: [String: String] = [:]           // user → alert body
    private var seq = 0
    let clock: TestClock
    static let queryable: [String: Set<String>] = ["Invite": ["recipient"]]

    init(clock: TestClock = TestClock()) { self.clock = clock }

    enum Failure: Error, Equatable { case notPermitted, noSuchZone, noSuchShare, notQueryable }

    func createZone(_ name: String, owner: String) {
        if zones[owner]?[name] == nil { zones[owner, default: [:]][name] = Zone() }
    }

    func share(_ name: String, owner: String, with users: [String]) throws -> URL {
        guard var zone = zones[owner]?[name] else { throw Failure.noSuchZone }
        zone.participants.formUnion(users)
        let url = zone.url ?? URL(string: "https://www.icloud.com/share/\(UUID().uuidString.lowercased())")!
        zone.url = url
        zones[owner]?[name] = zone
        return url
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
        zones[owner]?[zone.name]?.records[record.name] = record
        seq += 1
        log.append((seq, owner, zone.name, record.name))
    }

    func record(_ name: String, in zone: ZoneRef, user: String) throws -> CloudRecord? {
        try check(zone, user: user).zone.records[name]
    }

    func changes(user: String, since: Int) -> ([(ZoneRef, CloudRecord)], Int) {
        let visible = log.filter { $0.seq > since }.compactMap { entry -> (ZoneRef, CloudRecord)? in
            guard let zone = zones[entry.owner]?[entry.zone], entry.owner == user || zone.accepted.contains(user),
                  let record = zone.records[entry.record] else { return nil }
            return (ZoneRef(name: entry.zone, owner: entry.owner == user ? nil : entry.owner), record)
        }
        return (visible, seq)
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
            for (name, zone) in ownerZones where zone.url == url {
                guard zone.participants.contains(user) else { throw Failure.notPermitted }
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

    func subscribe(user: String, alertBody: String) { subscriptions[user] = alertBody }

    /// Every byte stored anywhere, for checking what Apple could see.
    func allStoredData() -> [Data] {
        let zoneData = zones.values.flatMap(\.values).flatMap(\.records.values).flatMap { r in
            Array(r.bytes.values) + Array(r.assets.values) + r.strings.values.map { Data($0.utf8) }
        }
        let publicData = publicRecords.flatMap { r in Array(r.bytes.values) + r.strings.values.map { Data($0.utf8) } }
        return zoneData + publicData
    }
}

/// One user's view of `MockCloud`.
struct MockCloudDatabase: CloudDatabase {
    let cloud: MockCloud
    let user: String

    func currentUser() async throws -> String { user }
    func createZone(_ name: String) async throws { await cloud.createZone(name, owner: user) }
    func share(zone name: String, with users: [String]) async throws -> URL { try await cloud.share(name, owner: user, with: users) }
    func save(_ record: CloudRecord, in zone: ZoneRef) async throws { try await cloud.save(record, in: zone, user: user) }
    func record(named name: String, in zone: ZoneRef) async throws -> CloudRecord? { try await cloud.record(name, in: zone, user: user) }

    func changes(since state: Data?) async throws -> CloudChanges {
        let since = state.flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0
        let (records, next) = await cloud.changes(user: user, since: since)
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
