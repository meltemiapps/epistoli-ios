import CloudKit
import Foundation
import KeyExchange

/// `PrivateStore` in the person's own iCloud private database. It reuses the `KeyBackup` record
/// type of 1.0.0 (one field of sealed bytes), so 1.1.0 needs no schema change, and the default
/// zone, which "New message" subscriptions don't watch: linked devices can keep each other up to
/// date without setting off alerts, and 1.0.0 never sees these records.
public struct CloudKitPrivateStore: PrivateStore {
    private let container: CKContainer

    public init(containerIdentifier: String) {
        container = CKContainer(identifier: containerIdentifier)
    }

    private var db: CKDatabase { container.privateCloudDatabase }

    private func id(_ name: String) -> CKRecord.ID { CKRecord.ID(recordName: name, zoneID: CKRecordZone.default().zoneID) }

    public func accountID() async throws -> String {
        guard try await container.accountStatus() == .available else { throw TransportError.accountUnavailable }
        return try await container.userRecordID().recordName
    }

    public func get(_ name: String) async throws -> Data? {
        do {
            return try await db.record(for: id(name))[CloudKitKeyBackupStore.field] as? Data
        } catch let error as CKError where error.code == .unknownItem {
            return nil
        }
    }

    public func put(_ data: Data, name: String) async throws {
        guard data.count <= PrivateStoreLimits.maxBytes else { throw PrivateStoreError.tooLarge }
        let record = CKRecord(recordType: CloudKitKeyBackupStore.recordType, recordID: id(name))
        record[CloudKitKeyBackupStore.field] = data as NSData
        let result = try await db.modifyRecords(saving: [record], deleting: [], savePolicy: .allKeys)
        _ = try result.saveResults[record.recordID]?.get()
    }

    public func delete(_ name: String) async throws {
        do {
            let result = try await db.modifyRecords(saving: [], deleting: [id(name)])
            _ = try result.deleteResults[id(name)]?.get()
        } catch let error as CKError where error.code == .unknownItem {
            // Already gone.
        }
    }
}
