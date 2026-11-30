import Foundation
import Testing
import EpistoliCore
import KeyExchange
import SealedCrypto
import SealedStorage
@testable import Epistoli

/// What the app shows at launch (install marker × key in the Keychain), and the flows around a
/// reinstall: Welcome back, restore from Settings, and Erase key from this device.
@Suite struct LaunchStateTableTests {
    @Test(arguments: [
        (true, true, LaunchState.ready),
        (false, true, LaunchState.welcomeBack),
        (false, false, LaunchState.onboarding),
        (true, false, LaunchState.onboarding),
    ])
    func launchState(hasMarker: Bool, hasKey: Bool, expected: LaunchState) {
        #expect(LaunchState(hasMarker: hasMarker, hasKey: hasKey) == expected)
    }
}

@MainActor @Suite(.serialized) struct ReinstallTests {
    /// One app install on the simulator. `reinstall()` deletes what deleting the app deletes (the
    /// container: database, CloudKit state, install marker) and keeps the Keychain, as iOS does.
    @MainActor private final class Device {
        let service: String
        let tag: String
        let directory: URL
        let backupRoot: URL
        private(set) var model: AppModel!
        /// One install's preferences, kept across launches like the real app's.
        private lazy var defaults = UserDefaults(suiteName: service)!

        init() throws {
            let id = UUID().uuidString
            service = "tests.reinstall.\(id)"
            tag = "tests.reinstall.wrap.\(id)"
            let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            directory = support.appendingPathComponent("tests-\(id)", isDirectory: true)
            backupRoot = FileManager.default.temporaryDirectory.appendingPathComponent("reinstall-backup-\(id)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            launch()
        }

        func makeEnvironment() throws -> AppEnvironment {
            try AppEnvironment.make(service: service, wrapperTag: tag, databaseURL: directory.appendingPathComponent("store.sqlite"),
                                    loopbackRoot: backupRoot)
        }

        var env: AppEnvironment { get throws { try makeEnvironment() } }
        var secrets: KeychainStore { KeychainStore(service: service) }
        var marker: InstallMarker { InstallMarker(file: directory.appendingPathComponent("install-marker")) }

        func launch() {
            model = AppModel(environment: { [unowned self] in try self.makeEnvironment() }, defaults: defaults)
        }

        func reinstall() throws {
            model = nil
            try FileManager.default.removeItem(at: directory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defaults.removePersistentDomain(forName: service)   // deleted with the app too
            launch()
        }

        func tearDown() {
            for account in [IdentityStore.keyAccount, IdentityStore.profileAccount, DatabaseKeyProvider.account, KeyBackupLedger.account] {
                try? secrets.delete(account)
            }
            SecureEnclaveKeyWrapper.deleteKey(tag: tag)
            defaults.removePersistentDomain(forName: service)
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: backupRoot)
        }

        /// Creates a key, adds a contact and backs up. Returns the passphrase.
        @discardableResult
        func setUpWithBackup() async throws -> String {
            try await model.createIdentity(name: "Μαρία")
            return try await setUpWithBackupOnExistingKey()
        }

        /// Adds a contact to the existing key and backs up. Returns the passphrase.
        func setUpWithBackupOnExistingKey() async throws -> String {
            let friend = try IdentityStore(store: MemorySecretStore(), wrapper: try SecureEnclaveKeyWrapper.ephemeral()).create(displayName: "Νίκος")
            try model.accept(try ContactCodec.read(try ContactCodec.code(for: friend), source: .scannedInPerson))
            let words = Passphrase.generate()
            try await model.backUp(passphrase: words, checkingExisting: false)
            return words
        }
    }

    private func isUpToDate(_ status: KeyBackupLedger.Status) -> Bool {
        if case .upToDate = status { true } else { false }
    }

    @Test func freshInstallOnboardsAndCreatingAKeyWritesTheMarker() async throws {
        let device = try Device()
        defer { device.tearDown() }
        #expect(device.model.phase == .onboarding)
        #expect(!device.marker.exists)
        try await device.model.createIdentity(name: "Μαρία")
        #expect(device.marker.exists)
        device.launch()
        #expect(device.model.phase == .ready)
    }

    @Test func reinstallWithTheKeyStillInTheKeychainWelcomesBack() async throws {
        let device = try Device()
        defer { device.tearDown() }
        try await device.setUpWithBackup()
        let fingerprint = try #require(device.model.identity).fingerprint

        try device.reinstall()
        #expect(device.model.phase == .welcomeBack)
        #expect(device.model.identity?.fingerprint == fingerprint, "Welcome back shows the existing fingerprint")
        #expect(device.model.contacts.isEmpty)
        #expect(!device.marker.exists, "the marker is written only after a choice")

        // Launching again before choosing still asks.
        device.launch()
        #expect(device.model.phase == .welcomeBack)

        try device.model.useExistingKey()
        #expect(device.model.phase == .ready)
        #expect(device.marker.exists)
        #expect(device.model.identity?.fingerprint == fingerprint)
        // The old install's ledger described contacts that are gone; "contacts changed since" its
        // date would be wrong. It's cleared instead.
        #expect(device.model.backupStatus == .none)
        device.launch()
        #expect(device.model.phase == .ready)
        #expect(device.model.backupStatus == .none)
    }

    @Test func reinstallThenRestoreFromWelcomeBack() async throws {
        let device = try Device()
        defer { device.tearDown() }
        let words = try await device.setUpWithBackup()
        let fingerprint = try #require(device.model.identity).fingerprint
        let contactIDs = device.model.contacts.map(\.id)

        try device.reinstall()
        #expect(device.model.phase == .welcomeBack)
        let contents = try await device.model.openBackup(try await device.model.fetchBackup(), passphrase: words)
        #expect(!device.model.restoreChangesKey(contents), "same key: no key-change warning")
        try device.model.restore(contents)
        #expect(device.model.phase == .ready)
        #expect(device.marker.exists)
        #expect(device.model.identity?.fingerprint == fingerprint)
        #expect(device.model.contacts.map(\.id) == contactIDs)
        #expect(device.model.backupStatus == .upToDate(contents.createdAt), "dated when the backup was made")
    }

    @Test func markerWithoutAKeyOnboards() async throws {
        let device = try Device()
        defer { device.tearDown() }
        try await device.model.createIdentity(name: "Μαρία")
        for account in [IdentityStore.keyAccount, IdentityStore.profileAccount] { try device.secrets.delete(account) }
        device.launch()
        #expect(device.marker.exists)
        #expect(device.model.phase == .onboarding)
    }

    /// Build 1.0.0 (2) and earlier wrote no marker. Updating keeps the database, so it isn't a reinstall.
    @Test func updatingFromABuildWithoutTheMarkerDoesNotWelcomeBack() throws {
        let device = try Device()
        defer { device.tearDown() }
        _ = try device.env.identities.create(displayName: "Μαρία")
        #expect(!device.marker.exists)
        device.launch()
        #expect(device.model.phase == .ready)
        #expect(device.marker.exists)
    }

    @Test func restoreFromSettingsWarnsOfADifferentKeyAndEndsUpToDate() async throws {
        let device = try Device()
        defer { device.tearDown() }
        let words = try await device.setUpWithBackup()
        let backedUp = try #require(device.model.identity).fingerprint
        try device.model.simulateNewPhone()
        #expect(device.model.identity?.fingerprint != backedUp)

        let contents = try await device.model.openBackup(try await device.model.fetchBackup(), passphrase: words)
        #expect(device.model.restoreChangesKey(contents), "the backup's key differs: warn before replacing")
        try device.model.restore(contents)
        #expect(device.model.identity?.fingerprint == backedUp)
        #expect(isUpToDate(device.model.backupStatus), "status \(device.model.backupStatus)")
        device.launch()
        #expect(isUpToDate(device.model.backupStatus), "still up to date after a relaunch: \(device.model.backupStatus)")
    }

    @Test func eraseNeedsAnUpToDateBackupThenWipesTheDeviceAndRestores() async throws {
        let device = try Device()
        defer { device.tearDown() }
        try await device.model.createIdentity(name: "Μαρία")
        #expect(throws: AppModel.EraseError.self) { try device.model.eraseFromDevice() }
        #expect(device.model.phase == .ready)

        let words = try await device.setUpWithBackupOnExistingKey()
        let fingerprint = try #require(device.model.identity).fingerprint
        let wrappedKey = try #require(try device.secrets.data(for: IdentityStore.keyAccount))
        let databaseKey = try #require(try device.secrets.data(for: DatabaseKeyProvider.account))
        let contactIDs = device.model.contacts.map(\.id)

        try device.model.eraseFromDevice()
        #expect(device.model.phase == .onboarding)
        #expect(device.model.identity == nil && device.model.contacts.isEmpty)
        #expect(device.model.backupStatus == .none)
        #expect(!device.marker.exists)
        for account in [IdentityStore.keyAccount, IdentityStore.profileAccount, KeyBackupLedger.account] {
            #expect(try device.secrets.data(for: account) == nil, "\(account) is still in the Keychain")
        }
        // The database was deleted and opened again with a new key; the old wrapping key is gone.
        #expect(try device.secrets.data(for: DatabaseKeyProvider.account) != databaseKey)
        #expect(throws: (any Error).self) { try SecureEnclaveKeyWrapper(tag: device.tag).unwrap(wrappedKey) }

        // Onboarding offers the backup, which brings everything back.
        await device.model.lookForBackup()
        #expect(device.model.foundBackup != nil)
        try await device.model.restoreBackup(passphrase: words)
        #expect(device.model.phase == .ready)
        #expect(device.model.identity?.fingerprint == fingerprint)
        #expect(device.model.contacts.map(\.id) == contactIDs)
        #expect(isUpToDate(device.model.backupStatus))
    }
}
