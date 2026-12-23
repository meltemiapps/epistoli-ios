import Foundation

/// A few small sealed items, by name, in the person's own iCloud private database: what linked
/// devices share, one-time linking messages, and the backups of further profiles. Everything put
/// here is already encrypted. `CloudKitPrivateStore` in Messaging is the real one.
public protocol PrivateStore: Sendable {
    /// Something that is equal on two devices exactly when they use the same iCloud account.
    /// Throws when there is no account.
    func accountID() async throws -> String
    func get(_ name: String) async throws -> Data?
    func put(_ data: Data, name: String) async throws
    /// No error if it doesn't exist.
    func delete(_ name: String) async throws
}

public enum PrivateStoreError: Error, Equatable, Sendable {
    case tooLarge
}

public enum PrivateStoreLimits {
    /// CloudKit records hold up to 1 MB; stay well below.
    public static let maxBytes = 900 * 1024
}

/// Items in a folder: the loopback transport's shared folder, for simulators and tests.
public struct FolderPrivateStore: PrivateStore {
    public let folder: URL
    private let account: String

    public init(folder: URL, account: String = "loopback") {
        self.folder = folder
        self.account = account
    }

    private func file(_ name: String) -> URL {
        // Names are made by the app from hex and a few fixed words, never from free text.
        precondition(!name.isEmpty && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
        return folder.appendingPathComponent(name)
    }

    public func accountID() async throws -> String { account }

    public func get(_ name: String) async throws -> Data? {
        let url = file(name)
        return FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
    }

    public func put(_ data: Data, name: String) async throws {
        guard data.count <= PrivateStoreLimits.maxBytes else { throw PrivateStoreError.tooLarge }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: file(name), options: .atomic)
    }

    public func delete(_ name: String) async throws {
        let url = file(name)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }
}

/// The key backup of a further profile. The first profile keeps the fixed record 1.0.0 uses, so
/// older versions and the first profile never see these. Each has a random name, listed in one
/// index item so that a new device can find them; nothing says whose backup it is.
public struct ProfileKeyBackupStore: KeyBackupStore {
    public static let indexName = "key-backup-index"
    private let store: any PrivateStore
    public let name: String

    /// - Parameter id: random hex, chosen when the profile is made.
    public init(store: any PrivateStore, id: String) {
        self.store = store
        name = "key-backup-" + id
    }

    private init(store: any PrivateStore, name: String) {
        self.store = store
        self.name = name
    }

    /// The part of `name` that `init(store:id:)` takes.
    public var id: String { String(name.dropFirst("key-backup-".count)) }

    public func fetch() async throws -> Data? { try await store.get(name) }

    public func save(_ sealed: Data) async throws {
        try await store.put(sealed, name: name)
        var names = try await Self.names(in: store)
        if !names.contains(name) {
            names.append(name)
            try await store.put(try JSONEncoder().encode(names), name: Self.indexName)
        }
    }

    public func delete() async throws {
        let names = try await Self.names(in: store)
        if names.contains(name) { try await store.put(try JSONEncoder().encode(names.filter { $0 != name }), name: Self.indexName) }
        try await store.delete(name)
    }

    private static func names(in store: any PrivateStore) async throws -> [String] {
        guard let data = try await store.get(indexName) else { return [] }
        let names = (try? JSONDecoder().decode([String].self, from: data)) ?? []
        return names.filter { $0.hasPrefix("key-backup-") && $0 != indexName && $0.dropFirst(11).allSatisfy(\.isHexDigit) }
    }

    /// The backups of further profiles in this iCloud account.
    public static func all(in store: any PrivateStore) async throws -> [ProfileKeyBackupStore] {
        try await names(in: store).map { ProfileKeyBackupStore(store: store, name: $0) }
    }
}
