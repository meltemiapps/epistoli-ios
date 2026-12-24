import CryptoKit
import Foundation
import EpistoliCore
import GRDB
import KeyExchange
import Messaging
import SealedStorage
import Synchronization

/// Another profile on this device.
struct Sibling: Sendable {
    let profile: ProfileID
    let identity: Identity
}

/// The app's stores, wired to the real Keychain, Secure Enclave and SQLCipher database.
///
/// One Secure Enclave P-256 key (a software key on the simulator) wraps both the database key and
/// the identity private key. Both wrapped secrets are Keychain items, `WhenUnlockedThisDeviceOnly`.
struct AppEnvironment: Sendable {
    let identities: IdentityStore
    let contacts: ContactStore
    let conversations: ConversationStore
    /// Linked devices (docs/LINKED_DEVICES.md): the list, and what was exchanged with them.
    let sync: SyncStore
    /// Small sealed items in our own iCloud private database, or a folder on simulators.
    let items: any PrivateStore
    let profile: ProfileID
    /// The transport state folders of the other profiles, which share our iCloud account.
    let otherStates: @Sendable () -> [URL]
    let transportKind: TransportKind
    /// The loopback folder (section 4).
    let loopbackRoot: URL
    /// CloudKit (section 5): the container and the transport's local state folder.
    let cloud: (any CloudDatabase)?
    let cloudState: URL
    /// The first profile's sealed key backup: the iCloud private database, or the loopback folder on
    /// simulators. `backupStore(for:)` gives each identity's own.
    let backups: any KeyBackupStore
    /// When this phone last backed up, and what the backup held (public information only).
    let ledger: KeyBackupLedger
    let database: SealedQueue
    let databaseURL: URL
    let secrets: KeychainStore
    let wrapperTag: String
    /// Says this app container has been set up. Unlike the Keychain, it is deleted with the app.
    let installMarker: InstallMarker
    /// The database file was already there when the app opened it, so the container wasn't wiped.
    let databaseExisted: Bool

    /// The real configuration. The Keychain service and key tag derive from the bundle identifier,
    /// so no brand string is hard-coded here.
    static func live(profile: ProfileID = .first) throws -> AppEnvironment {
        let service = profile.service(base: Bundle.main.bundleIdentifier ?? "app")
        let container = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                    appropriateFor: nil, create: true)
        let support = profile.folder(support: container)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let kind = TransportKind(rawValue: Bundle.main.object(forInfoDictionaryKey: "TransportKind") as? String ?? "") ?? .loopback
        let cloudContainer = Bundle.main.object(forInfoDictionaryKey: "CloudKitContainer") as? String ?? ""
        let useCloud = kind == .cloudkit && !cloudContainer.isEmpty
        let databaseURL = support.appendingPathComponent("store.sqlite")
        let cloudState = support.appendingPathComponent("CloudKit", isDirectory: true)
        #if DEBUG || DEMO_DATA
        // The in-process Mac tests open one window after another, each erasing the last one's data.
        // Two connections, one of them to an erased file, would share the name of a journal.
        try? opened.withLock { $0.removeValue(forKey: databaseURL)?.database }?.close()
        // UI tests (EraseRestoreDemo): `-uitest.reset YES` starts with no key at all;
        // `-uitest.reinstall YES` deletes what deleting the app deletes and keeps the Keychain.
        let sharedLoopback = loopbackRoot(default: container.appendingPathComponent(DemoData.isRequested ? "DemoLoopback" : "Loopback", isDirectory: true))
        if !profile.isFirst {
            // Further profiles: the hooks below are about the first one.
        } else if UserDefaults.standard.bool(forKey: "uitest.reset") {
            try make(service: service, wrapperTag: service + ".wrapping-key", databaseURL: databaseURL,
                     loopbackRoot: support, cloudState: cloudState).eraseFromDevice()
        } else if UserDefaults.standard.bool(forKey: "uitest.reinstall") {
            for suffix in ["", "-wal", "-shm", "-journal"] {
                try? FileManager.default.removeItem(atPath: databaseURL.path + suffix)
            }
            try? FileManager.default.removeItem(at: support.appendingPathComponent("install-marker"))
            try? FileManager.default.removeItem(at: cloudState)
        }
        // App Store screenshots (DemoData): `-demo.data YES` starts again with fictional people,
        // on a private loopback folder whatever TRANSPORT_KIND says, so nothing reaches iCloud.
        if DemoData.isRequested, !profile.isFirst {
            return try make(service: service, wrapperTag: service + ".wrapping-key", databaseURL: databaseURL,
                            loopbackRoot: sharedLoopback, cloudState: cloudState, profile: profile, support: container)
        }
        if DemoData.isRequested {
            // `-loopback.root` (UI tests) keeps the demo backup where a later launch can find it.
            let demoRoot = loopbackRoot(default: support.appendingPathComponent("DemoLoopback", isDirectory: true))
            try make(service: service, wrapperTag: service + ".wrapping-key", databaseURL: databaseURL,
                     loopbackRoot: demoRoot, cloudState: cloudState).eraseFromDevice()
            try? FileManager.default.removeItem(at: demoRoot)
            let demo = try make(service: service, wrapperTag: service + ".wrapping-key", databaseURL: databaseURL,
                                loopbackRoot: demoRoot, cloudState: cloudState, support: container)
            try DemoData.seed(into: demo)
            return demo
        }
        #endif
        return try make(service: service, wrapperTag: service + ".wrapping-key",
                        databaseURL: databaseURL,
                        loopbackRoot: loopbackRoot(default: container.appendingPathComponent("Loopback", isDirectory: true)),
                        transportKind: kind,
                        cloud: useCloud ? CloudKitDatabase(containerIdentifier: cloudContainer) : nil,
                        cloudState: cloudState,
                        backups: useCloud ? CloudKitKeyBackupStore(containerIdentifier: cloudContainer) : nil,
                        items: useCloud ? CloudKitPrivateStore(containerIdentifier: cloudContainer) : nil,
                        profile: profile, support: container)
    }

    #if DEBUG || DEMO_DATA
    private struct Opened: Sendable { weak var database: SealedQueue? }
    private static let opened = Mutex<[URL: Opened]>([:])
    #endif

    /// The loopback transport's shared folder (section 4). Simulators on one Mac pass the same
    /// folder with the launch argument `-loopback.root <path>`; otherwise messages stay on this phone.
    static func loopbackRoot(default fallback: URL) -> URL {
        if let path = UserDefaults.standard.string(forKey: "loopback.root"), path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return fallback
    }

    static func make(service: String, wrapperTag: String, databaseURL: URL, loopbackRoot: URL,
                     transportKind: TransportKind = .loopback, cloud: (any CloudDatabase)? = nil,
                     cloudState: URL? = nil, backups: (any KeyBackupStore)? = nil, items: (any PrivateStore)? = nil,
                     profile: ProfileID = .first, support: URL? = nil) throws -> AppEnvironment {
        let ownState = cloudState ?? databaseURL.deletingLastPathComponent().appendingPathComponent("CloudKit")
        let others: @Sendable () -> [URL] = {
            guard let support else { return [] }
            let profiles = (try? FileManager.default.contentsOfDirectory(at: support.appendingPathComponent("Profiles"), includingPropertiesForKeys: nil)) ?? []
            return ([support] + profiles).map { $0.appendingPathComponent("CloudKit", isDirectory: true) }
                .filter { $0.standardizedFileURL.path != ownState.standardizedFileURL.path }
        }
        let secrets = KeychainStore(service: service)
        // Erasing was interrupted: finish it before anything is opened.
        if FileManager.default.fileExists(atPath: erasing(databaseURL).path) {
            try erase(secrets: secrets, wrapperTag: wrapperTag, databaseURL: databaseURL, cloudState: ownState, profile: profile)
            try FileManager.default.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        let databaseExisted = FileManager.default.fileExists(atPath: databaseURL.path)
        let wrapper = try SecureEnclaveKeyWrapper(tag: wrapperTag)
        let key = try DatabaseKeyProvider(store: secrets, wrapper: wrapper).key()
        let database = try SealedDatabase.open(at: databaseURL, key: key, migrator: migrator)
        #if DEBUG || DEMO_DATA
        opened.withLock { $0[databaseURL] = Opened(database: database) }
        #endif
        return AppEnvironment(identities: IdentityStore(store: secrets, wrapper: wrapper),
                              contacts: ContactStore(db: database), conversations: ConversationStore(db: database),
                              sync: SyncStore(db: database),
                              items: items ?? FolderPrivateStore(folder: loopbackRoot.appendingPathComponent("private", isDirectory: true)),
                              profile: profile, otherStates: others,
                              transportKind: transportKind, loopbackRoot: loopbackRoot, cloud: cloud,
                              cloudState: ownState,
                              backups: backups ?? FolderKeyBackupStore(folder: loopbackRoot.appendingPathComponent("backup", isDirectory: true)),
                              ledger: KeyBackupLedger(store: secrets),
                              database: database, databaseURL: databaseURL,
                              secrets: secrets, wrapperTag: wrapperTag,
                              installMarker: InstallMarker(databaseURL: databaseURL),
                              databaseExisted: databaseExisted)
    }

    /// Erases everything this app keeps on the device: the identity key and profile, the database
    /// key and the database, the backup ledger, the Secure Enclave wrapping key, the CloudKit
    /// state and the install marker. The backup in iCloud (or the loopback folder) is kept.
    func eraseFromDevice() throws {
        try database.close()
        try Self.erase(secrets: secrets, wrapperTag: wrapperTag, databaseURL: databaseURL, cloudState: cloudState, profile: profile)
    }

    private static let linkedDeviceAccount = "linked-device"

    /// This device's ID in the list of linked devices. In the Keychain, like the key, so that it
    /// outlives the app being deleted: otherwise the key would stay on a device that nobody could unlink.
    func linkedDevice() -> UUID? {
        (try? secrets.data(for: Self.linkedDeviceAccount)).flatMap { UUID(uuidString: String(decoding: $0, as: UTF8.self)) }
    }

    func setLinkedDevice(_ id: UUID?) throws {
        if let id { try secrets.set(Data(id.uuidString.utf8), for: Self.linkedDeviceAccount) } else { try secrets.delete(Self.linkedDeviceAccount) }
    }

    private static func erasing(_ databaseURL: URL) -> URL { databaseURL.deletingLastPathComponent().appendingPathComponent("erasing") }

    /// The marker comes first and goes last, so that stopping anywhere in between is made good at
    /// the next launch. The key itself is the first thing to go.
    private static func erase(secrets: KeychainStore, wrapperTag: String, databaseURL: URL, cloudState: URL, profile: ProfileID) throws {
        let files = FileManager.default, marker = erasing(databaseURL)
        try Data("1".utf8).write(to: marker, options: .atomic)
        for account in [IdentityStore.keyAccount, IdentityStore.previousKeysAccount, IdentityStore.profileAccount, DatabaseKeyProvider.account, KeyBackupLedger.account,
                        linkedDeviceAccount] {
            try secrets.delete(account)
        }
        SecureEnclaveKeyWrapper.deleteKey(tag: wrapperTag)
        for suffix in ["", "-wal", "-shm", "-journal"] {
            let url = URL(fileURLWithPath: databaseURL.path + suffix)
            if files.fileExists(atPath: url.path) { try files.removeItem(at: url) }
        }
        if files.fileExists(atPath: cloudState.path) { try files.removeItem(at: cloudState) }
        try InstallMarker(databaseURL: databaseURL).remove()
        // A further profile has a folder of its own, with its background photo.
        let folder = databaseURL.deletingLastPathComponent()
        if !profile.isFirst, files.fileExists(atPath: folder.path) { try files.removeItem(at: folder) } else { try files.removeItem(at: marker) }
    }

    /// Where the backup of `identity` goes. The iCloud user's own identity keeps the record 1.0.0
    /// made; every further identity has a record of its own, named from its mailbox ID so that its
    /// linked devices use the same one.
    func backupStore(for identity: Identity) -> any KeyBackupStore {
        isFurther(identity.address, in: profile) ? ProfileKeyBackupStore(store: items, id: Self.backupID(of: identity.mailbox)) : backups
    }

    private func isFurther(_ address: TransportAddress, in profile: ProfileID) -> Bool {
        address.isProfile || (transportKind == .loopback && !profile.isFirst)
    }

    static func backupID(of mailbox: MailboxID) -> String {
        SHA256.hash(data: Data("backup".utf8) + mailbox.bytes).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Every backup in this iCloud account, except those of identities already on this device.
    func restorableBackups(excluding here: [Sibling]) async throws -> [Data] {
        let further = here.filter { isFurther($0.identity.address, in: $0.profile) }
        let used = Set(further.map { ProfileKeyBackupStore(store: items, id: Self.backupID(of: $0.identity.mailbox)).name })
        var found: [Data] = []
        if further.count == here.count, let sealed = try await backups.fetch() { found.append(sealed) }
        for store in try await ProfileKeyBackupStore.all(in: items) where !used.contains(store.name) {
            if let sealed = try await store.fetch() { found.append(sealed) }
        }
        return found
    }

    /// The transport for our identity: its address, and on CloudKit its mailbox ID for invitations.
    func transport(for identity: Identity) throws -> any Transport {
        switch transportKind {
        case .loopback:
            return LoopbackTransport(root: loopbackRoot, owner: identity.address,
                                     device: cloudState.appendingPathComponent("Loopback", isDirectory: true))
        case .cloudkit:
            guard let cloud else { throw TransportError.accountUnavailable }
            return try CloudKitTransport(database: cloud, me: identity.address, mailbox: identity.mailbox, folder: cloudState,
                                         places: try sync.places(),
                                         claimedElsewhere: { [otherStates] zone in
                                             otherStates().contains { CloudKitTransport.claimedZones(in: $0).contains(zone) }
                                         })
        }
    }

    /// The address for a new identity: a random loopback mailbox, or our iCloud user.
    func newAddress() async throws -> TransportAddress? {
        switch transportKind {
        case .loopback:
            return nil   // IdentityStore makes one
        case .cloudkit:
            guard let cloud, let address = CloudKitTransport.address(forUser: try await cloud.currentUser()) else {
                throw TransportError.accountUnavailable
            }
            return address
        }
    }

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        ContactStore.registerMigrations(in: &migrator)
        ConversationStore.registerMigrations(in: &migrator)
        SyncStore.registerMigrations(in: &migrator)
        return migrator
    }
}

/// A file in the app container that says this install has been set up. iOS keeps Keychain items
/// after the app is deleted but wipes the container, so a key without a marker means the app was
/// deleted and installed again (or this is the first launch of a build from before the marker).
struct InstallMarker: Sendable {
    let file: URL

    init(file: URL) { self.file = file }
    init(databaseURL: URL) { self.init(file: databaseURL.deletingLastPathComponent().appendingPathComponent("install-marker")) }

    /// Written when Welcome back is shown, so a relaunch before choosing still shows it (the
    /// database exists by then, which would otherwise look like an install from before the marker).
    var pendingFile: URL { file.appendingPathExtension("pending") }

    var exists: Bool { FileManager.default.fileExists(atPath: file.path) }
    var isPending: Bool { FileManager.default.fileExists(atPath: pendingFile.path) }

    func write() throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("1".utf8).write(to: file, options: .atomic)
        try remove(pendingFile)
    }

    func markPending() throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("1".utf8).write(to: pendingFile, options: .atomic)
    }

    func remove() throws {
        try remove(file)
        try remove(pendingFile)
    }

    private func remove(_ url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }
}

/// What the app shows at launch, from the install marker and whether a key is in the Keychain.
enum LaunchState: Equatable {
    /// No key: create one, or restore a backup.
    case onboarding
    /// A key survived from an earlier install: keep it, or restore the backup.
    case welcomeBack
    case ready

    init(hasMarker: Bool, hasKey: Bool) {
        switch (hasMarker, hasKey) {
        case (true, true): self = .ready
        case (false, true): self = .welcomeBack
        case (_, false): self = .onboarding
        }
    }
}

enum TransportKind: String, Sendable {
    case loopback
    case cloudkit

    /// CloudKit sends "New message" pushes; the loopback folder can't.
    var hasPushAlerts: Bool { self == .cloudkit }
}
