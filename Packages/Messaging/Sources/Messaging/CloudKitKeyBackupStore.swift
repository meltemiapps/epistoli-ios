import CloudKit
import Foundation
import KeyExchange

/// The key backup in the person's own iCloud private database: one `KeyBackup` record with a
/// fixed name in the default zone, overwritten on every backup. Its only field is `backup`, the
/// passphrase-sealed OpenPGP message (`KeyBackup.seal`); the name, contacts and key are all inside.
/// Only this iCloud account can read its private database, so a backup can only be restored with
/// the same Apple ID. It is fetched by name, so the record type needs no index.
public struct CloudKitKeyBackupStore: KeyBackupStore {
    public static let recordType = "KeyBackup"
    public static let recordName = "key-backup"
    public static let field = "backup"

    private let container: CKContainer

    public init(containerIdentifier: String) {
        container = CKContainer(identifier: containerIdentifier)
    }

    private var db: CKDatabase { container.privateCloudDatabase }

    public static var recordID: CKRecord.ID {
        CKRecord.ID(recordName: recordName, zoneID: CKRecordZone.default().zoneID)
    }

    /// The record as saved: the type, the fixed name and the sealed bytes, nothing else.
    public static func record(for sealed: Data, updating existing: CKRecord? = nil) -> CKRecord {
        let record = existing ?? CKRecord(recordType: recordType, recordID: recordID)
        for key in record.allKeys() where key != field { record[key] = nil }
        record[field] = sealed as NSData
        return record
    }

    private func requireAccount() async throws {
        guard try await container.accountStatus() == .available else { throw TransportError.accountUnavailable }
    }

    private func existing() async throws -> CKRecord? {
        do {
            return try await db.record(for: Self.recordID)
        } catch let error as CKError where error.code == .unknownItem {
            return nil
        }
    }

    public func fetch() async throws -> Data? {
        try await requireAccount()
        return (try await existing()?[Self.field] as? NSData) as Data?
    }

    public func save(_ sealed: Data) async throws {
        try await requireAccount()
        let record = Self.record(for: sealed, updating: try await existing())
        let result = try await db.modifyRecords(saving: [record], deleting: [], savePolicy: .changedKeys)
        _ = try result.saveResults[record.recordID]?.get()
    }

    public func delete() async throws {
        try await requireAccount()
        do {
            let result = try await db.modifyRecords(saving: [], deleting: [Self.recordID])
            _ = try result.deleteResults[Self.recordID]?.get()
        } catch let error as CKError where error.code == .unknownItem {
            // Already gone.
        }
    }
}
