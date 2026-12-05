import Foundation
import EpistoliCore
import GRDB
import KeyExchange
import Messaging
import SealedStorage

/// The app's stores, wired to the real Keychain, Secure Enclave and SQLCipher database.
///
/// One Secure Enclave P-256 key (a software key on the simulator) wraps both the database key and
/// the identity private key. Both wrapped secrets are Keychain items, `WhenUnlockedThisDeviceOnly`.
struct AppEnvironment: Sendable {
    let identities: IdentityStore
    let contacts: ContactStore
    let conversations: ConversationStore
    let transportKind: TransportKind
    /// The loopback folder (section 4).
    let loopbackRoot: URL
    /// CloudKit (section 5): the container and the transport's local state folder.
    let cloud: (any CloudDatabase)?
    let cloudState: URL
    /// The sealed key backup: the iCloud private database, or the loopback folder on simulators.
    let backups: any KeyBackupStore
    /// When this phone last backed up, and what the backup held (public information only).
    let ledger: KeyBackupLedger
    let database: any DatabaseWriter
    let databaseURL: URL
    let secrets: KeychainStore
    let wrapperTag: String
    /// Says this app container has been set up. Unlike the Keychain, it is deleted with the app.
    let installMarker: InstallMarker
    /// The database file was already there when the app opened it, so the container wasn't wiped.
    let databaseExisted: Bool

    /// The real configuration. The Keychain service and key tag derive from the bundle identifier,
    /// so no brand string is hard-coded here.
    static func live() throws -> AppEnvironment {
        let service = Bundle.main.bundleIdentifier ?? "app"
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
        let kind = TransportKind(rawValue: Bundle.main.object(forInfoDictionaryKey: "TransportKind") as? String ?? "") ?? .loopback
        let container = Bundle.main.object(forInfoDictionaryKey: "CloudKitContainer") as? String ?? ""
        let useCloud = kind == .cloudkit && !container.isEmpty
        let databaseURL = support.appendingPathComponent("store.sqlite")
        let cloudState = support.appendingPathComponent("CloudKit", isDirectory: true)
        #if DEBUG || DEMO_DATA
        // UI tests (EraseRestoreDemo): `-uitest.reset YES` starts with no key at all;
        // `-uitest.reinstall YES` deletes what deleting the app deletes and keeps the Keychain.
        if UserDefaults.standard.bool(forKey: "uitest.reset") {
            try make(service: service, wrapperTag: service + ".wrapping-key", databaseURL: databaseURL,
                     loopbackRoot: support, cloudState: cloudState).eraseFromDevice()
        } else if UserDefaults.standard.bool(forKey: "uitest.reinstall") {
            for suffix in ["", "-wal", "-shm"] {
                try? FileManager.default.removeItem(atPath: databaseURL.path + suffix)
            }
            try? FileManager.default.removeItem(at: support.appendingPathComponent("install-marker"))
            try? FileManager.default.removeItem(at: cloudState)
        }
        // App Store screenshots (DemoData): `-demo.data YES` starts again with fictional people,
        // on a private loopback folder whatever TRANSPORT_KIND says, so nothing reaches iCloud.
        if DemoData.isRequested {
            // `-loopback.root` (UI tests) keeps the demo backup where a later launch can find it.
            let demoRoot = loopbackRoot(default: support.appendingPathComponent("DemoLoopback", isDirectory: true))
            try make(service: service, wrapperTag: service + ".wrapping-key", databaseURL: databaseURL,
                     loopbackRoot: demoRoot, cloudState: cloudState).eraseFromDevice()
            try? FileManager.default.removeItem(at: demoRoot)
            let demo = try make(service: service, wrapperTag: service + ".wrapping-key", databaseURL: databaseURL,
                                loopbackRoot: demoRoot, cloudState: cloudState)
            try DemoData.seed(into: demo)
            return demo
        }
        #endif
        return try make(service: service, wrapperTag: service + ".wrapping-key",
                        databaseURL: databaseURL,
                        loopbackRoot: loopbackRoot(default: support.appendingPathComponent("Loopback", isDirectory: true)),
                        transportKind: kind,
                        cloud: useCloud ? CloudKitDatabase(containerIdentifier: container) : nil,
                        cloudState: cloudState,
                        backups: useCloud ? CloudKitKeyBackupStore(containerIdentifier: container) : nil)
    }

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
                     cloudState: URL? = nil, backups: (any KeyBackupStore)? = nil) throws -> AppEnvironment {
        let secrets = KeychainStore(service: service)
        let databaseExisted = FileManager.default.fileExists(atPath: databaseURL.path)
        let wrapper = try SecureEnclaveKeyWrapper(tag: wrapperTag)
        let key = try DatabaseKeyProvider(store: secrets, wrapper: wrapper).key()
        let database = try SealedDatabase.open(at: databaseURL, key: key, migrator: migrator)
        return AppEnvironment(identities: IdentityStore(store: secrets, wrapper: wrapper),
                              contacts: ContactStore(db: database), conversations: ConversationStore(db: database),
                              transportKind: transportKind, loopbackRoot: loopbackRoot, cloud: cloud,
                              cloudState: cloudState ?? databaseURL.deletingLastPathComponent().appendingPathComponent("CloudKit"),
                              backups: backups ?? FolderKeyBackupStore(folder: loopbackRoot.appendingPathComponent("backup", isDirectory: true)),
                              ledger: KeyBackupLedger(store: secrets),
                              database: database, databaseURL: databaseURL,
                              secrets: secrets, wrapperTag: wrapperTag,
                              installMarker: InstallMarker(file: databaseURL.deletingLastPathComponent().appendingPathComponent("install-marker")),
                              databaseExisted: databaseExisted)
    }

    /// Erases everything this app keeps on the device: the identity key and profile, the database
    /// key and the database, the backup ledger, the Secure Enclave wrapping key, the CloudKit
    /// state and the install marker. The backup in iCloud (or the loopback folder) is kept.
    func eraseFromDevice() throws {
        try database.close()
        for account in [IdentityStore.keyAccount, IdentityStore.profileAccount, DatabaseKeyProvider.account, KeyBackupLedger.account] {
            try secrets.delete(account)
        }
        SecureEnclaveKeyWrapper.deleteKey(tag: wrapperTag)
        let files = FileManager.default
        for suffix in ["", "-wal", "-shm"] {
            let url = URL(fileURLWithPath: databaseURL.path + suffix)
            if files.fileExists(atPath: url.path) { try files.removeItem(at: url) }
        }
        if files.fileExists(atPath: cloudState.path) { try files.removeItem(at: cloudState) }
        try installMarker.remove()
    }

    /// The transport for our identity: its address, and on CloudKit its mailbox ID for invitations.
    func transport(for identity: Identity) throws -> any Transport {
        switch transportKind {
        case .loopback:
            return LoopbackTransport(root: loopbackRoot, owner: identity.address)
        case .cloudkit:
            guard let cloud else { throw TransportError.accountUnavailable }
            return try CloudKitTransport(database: cloud, me: identity.address, mailbox: identity.mailbox, folder: cloudState)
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
        return migrator
    }
}

/// A file in the app container that says this install has been set up. iOS keeps Keychain items
/// after the app is deleted but wipes the container, so a key without a marker means the app was
/// deleted and installed again (or this is the first launch of a build from before the marker).
struct InstallMarker: Sendable {
    let file: URL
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
