import Foundation
import Testing
import EpistoliCore
import KeyExchange
import Messaging
import SealedCrypto
import SealedStorage
@testable import Epistoli

/// Several devices and profiles on one loopback folder, with the real Keychain and wrapping keys.
@MainActor
private final class Bench {
    let id = "tests.link." + UUID().uuidString
    let folder: URL
    let defaults: UserDefaults
    private var erased: [() -> Void] = []

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defaults = UserDefaults(suiteName: id)!
        defaults.set(true, forKey: AppModel.offeredOnceKey)
    }

    nonisolated func environment(_ device: String, _ profile: ProfileID = .first) throws -> AppEnvironment {
        let support = folder.appendingPathComponent(device, isDirectory: true)
        let own = profile.folder(support: support)
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
        let service = profile.service(base: id + "." + device)
        return try .make(service: service, wrapperTag: service + ".wrapping-key", databaseURL: own.appendingPathComponent("store.sqlite"),
                         loopbackRoot: folder.appendingPathComponent("cloud", isDirectory: true), profile: profile, support: support)
    }

    func model(_ device: String) -> AppModel {
        let model = AppModel(environment: { [self] in try environment(device) }, defaults: defaults)
        erased.append { try? model.env?.eraseFromDevice() }
        return model
    }

    func manager(_ device: String, alerts: any AlertPosting = AlertLog()) -> ProfileManager {
        let manager = ProfileManager(registry: ProfileRegistry(secrets: KeychainStore(service: id + "." + device)), defaults: defaults, alerts: alerts,
                                     makeEnvironment: { [self] in try environment(device, $0) },
                                     makeAppearance: { [self] in Appearance(defaults: defaults, photoURL: nil, key: Appearance.key(for: $0)) })
        erased.append { for entry in manager.entries { try? entry.model.env?.eraseFromDevice() }; try? ProfileRegistry(secrets: KeychainStore(service: self.id + "." + device)).save([]) }
        return manager
    }

    func finish() {
        erased.forEach { $0() }
        defaults.removePersistentDomain(forName: id)
        try? FileManager.default.removeItem(at: folder)
    }

    /// Each knows the other from their code, scanned in person.
    func introduce(_ a: AppModel, _ b: AppModel) throws {
        _ = try a.accept(ContactCodec.read(b.myCode(), source: .scannedInPerson))
        _ = try b.accept(ContactCodec.read(a.myCode(), source: .scannedInPerson))
    }

    /// Both sides at once: the phone waits until the new device has seen its answer.
    func scan(_ link: NewDeviceLink, on phone: AppModel) async throws -> PhoneLink {
        async let scanned = phone.scan(linkCode: link.code.text)
        while try await link.check() == .waiting { try await Task.sleep(for: .milliseconds(50)) }
        return try await scanned
    }

    func link(_ new: AppModel, to phone: AppModel) async throws {
        let link = try await new.startLink()
        let scanned = try await scan(link, on: phone)
        guard case .compare(let digits) = try await link.check() else { Issue.record("no digits"); return }
        #expect(digits == scanned.digits)
        try await phone.approve(scanned, tries: 0)
        guard case .received(let package) = try await link.check() else { Issue.record("no package"); return }
        try await new.finish(link, package)
    }
}

private final class AlertLog: AlertPosting, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String?] = []
    var posted: [String?] { lock.withLock { entries } }
    func replaceGenericAlerts(with text: String?, profile: String) { lock.withLock { entries.append(text) } }
}

private func texts(_ model: AppModel, _ id: ConversationID) -> [String] {
    MainActor.assumeIsolated { model.messages(in: id).compactMap { if case .text(let t) = $0.content { t } else { nil } } }
}

@MainActor @Suite(.serialized) struct LinkedDeviceAppTests {
    @Test func linkWriteReadAndUnlink() async throws {
        let bench = try Bench(); defer { bench.finish() }
        let phone = bench.model("phone"), mac = bench.model("mac"), friend = bench.model("friend")
        try await phone.createIdentity(name: "Μαρία"); try await friend.createIdentity(name: "Νίκος")
        try bench.introduce(phone, friend)
        try await bench.link(mac, to: phone)
        #expect(mac.phase == .ready && mac.identity?.fingerprint == phone.identity?.fingerprint)
        #expect(mac.contacts.map(\.displayName) == ["Νίκος"] && mac.currentDevices.count == 2)

        let chat = try mac.openChat(with: mac.contacts[0])
        await mac.send(text: "from the Mac", in: chat)
        #expect(mac.sendError == nil)
        await phone.receiveNow(); await friend.receiveNow()
        #expect(texts(phone, chat) == ["from the Mac"] && texts(friend, chat) == ["from the Mac"])
        await friend.send(text: "hello both", in: chat)
        await phone.receiveNow(); await mac.receiveNow()
        #expect(phone.unreadTotal == 1 && mac.unreadTotal == 1)
        phone.markRead(chat)
        await phone.receiveNow(); await mac.receiveNow()
        #expect(mac.unreadTotal == 0)

        try await phone.unlink(#require(phone.currentDevices.last))
        await mac.receiveNow()
        #expect(mac.phase == .onboarding && mac.wasUnlinked && mac.contacts.isEmpty && mac.conversations.isEmpty)
        #expect(try mac.env?.identities.load() == nil)
        #expect(phone.phase == .ready && phone.currentDevices.count == 1)
    }

    @Test func changingTheKey() async throws {
        let bench = try Bench(); defer { bench.finish() }
        let phone = bench.model("phone"), mac = bench.model("mac"), friend = bench.model("friend")
        try await phone.createIdentity(name: "Μαρία"); try await friend.createIdentity(name: "Νίκος")
        try bench.introduce(phone, friend)
        let chat = try phone.openChat(with: phone.contacts[0])
        await phone.send(text: "before", in: chat); await friend.receiveNow()
        try await bench.link(mac, to: phone)
        let old = phone.identity?.fingerprint
        try await phone.backUp(passphrase: "harbor velvet candle ripple pebble lantern", checkingExisting: false)

        try await phone.unlinkAllAndChangeKey()
        #expect(phone.identity?.fingerprint != old && phone.currentDevices.isEmpty)
        // The old backup holds the old key.
        guard case .outOfDate = phone.backupStatus else { Issue.record("backup still called up to date"); return }
        await phone.receiveNow(); await friend.receiveNow()
        #expect(friend.contacts[0].needsKeyChangeWarning)
        #expect(friend.contacts[0].currentKey.fingerprint == phone.identity?.fingerprint.hex)
        await phone.send(text: "after", in: chat); await friend.receiveNow(); await mac.receiveNow()
        #expect(texts(friend, chat) == ["before", "after"])
        #expect(mac.phase == .onboarding)
        // The old key survives a relaunch, for reading messages that crossed.
        #expect(try bench.environment("phone").identities.previousKeys().count == 1)
    }

    /// The app was deleted and installed again, and the key was still in the Keychain: the device
    /// keeps its place in the list, so it can still be unlinked.
    @Test func aReinstalledDeviceCanStillBeUnlinked() async throws {
        let bench = try Bench(); defer { bench.finish() }
        let phone = bench.model("phone"), mac = bench.model("mac"), friend = bench.model("friend")
        try await phone.createIdentity(name: "Μαρία"); try await friend.createIdentity(name: "Νίκος")
        try bench.introduce(phone, friend)
        try await bench.link(mac, to: phone)
        await mac.receiveNow(); await phone.receiveNow()
        let id = try #require(mac.thisDevice), env = try #require(mac.env)
        await mac.receiveNow()
        try env.database.close()
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: env.databaseURL.path + suffix) }
        try env.installMarker.remove()

        let again = bench.model("mac")
        #expect(again.phase == .welcomeBack && again.contacts.isEmpty)
        try again.useExistingKey()
        await again.receiveNow()
        #expect(again.thisDevice == id && again.currentDevices.count == 2 && again.contacts.map(\.displayName) == ["Νίκος"])
        try await phone.unlink(#require(phone.currentDevices.first { $0.id == id }))
        await again.receiveNow()
        #expect(again.phase == .onboarding && again.wasUnlinked)
        #expect(again.env?.linkedDevice() == nil)
    }

    @Test func theSameKeyCantBeTwoProfiles() async throws {
        let bench = try Bench(); defer { bench.finish() }
        let phone = bench.model("phone"), mac = bench.manager("mac")
        try await phone.createIdentity(name: "Μαρία")
        try await bench.link(mac.active.model, to: phone)
        try mac.add()
        let link = try await mac.active.model.startLink()
        try await phone.approve(bench.scan(link, on: phone), tries: 0)
        guard case .received(let package) = try await link.check() else { Issue.record("no package"); return }
        await #expect(throws: ProfileError.self) { try await mac.active.model.finish(link, package) }
        #expect(mac.active.model.phase == .onboarding)
    }

    /// The app was stopped while a link was being put in place, or while a device was being erased.
    @Test func whatStoppedHalfwayIsMadeGood() async throws {
        let bench = try Bench(); defer { bench.finish() }
        let mac = bench.model("mac")
        try await mac.createIdentity(name: "Μαρία")
        let env = try #require(mac.env)
        try await env.database.write { try $0.execute(sql: "INSERT INTO syncValue (name, value) VALUES ('installing', x'01')") }
        let again = bench.model("mac")
        #expect(again.phase == .onboarding)
        #expect(try again.env?.identities.load() == nil)

        try await again.createIdentity(name: "Μαρία")
        let folder = try #require(again.env).databaseURL.deletingLastPathComponent()
        try Data("1".utf8).write(to: folder.appendingPathComponent("erasing"))
        let third = bench.model("mac")
        #expect(third.phase == .onboarding && !FileManager.default.fileExists(atPath: folder.appendingPathComponent("erasing").path))
        #expect(try third.env?.identities.load() == nil)
        try await third.createIdentity(name: "Μαρία")
        #expect(third.phase == .ready)
    }

    /// Someone the phone added by code wrote before the Mac knew them; the Mac learns of a contact's
    /// new key only from the phone.
    @Test func aKeyScannedOnThePhoneOpensMessagesOnTheMac() async throws {
        let bench = try Bench(); defer { bench.finish() }
        let phone = bench.model("phone"), mac = bench.model("mac"), friend = bench.model("friend")
        try await phone.createIdentity(name: "Μαρία"); try await friend.createIdentity(name: "Νίκος")
        try bench.introduce(phone, friend)
        try await bench.link(mac, to: phone)
        let chat = try friend.openChat(with: friend.contacts[0])
        try friend.simulateNewPhone()
        await friend.send(text: "from my new phone", in: chat)
        await phone.receiveNow(); await mac.receiveNow()
        #expect(texts(phone, chat).isEmpty && texts(mac, chat).isEmpty)
        _ = try phone.accept(ContactCodec.read(friend.myCode(), source: .scannedInPerson))
        try await Task.sleep(for: .milliseconds(300))   // the retry runs by itself
        await phone.receiveNow(); await mac.receiveNow()
        #expect(texts(phone, chat) == ["from my new phone"] && texts(mac, chat) == ["from my new phone"])
    }

    @Test func aBackupIsSharedByLinkedDevices() async throws {
        let bench = try Bench(); defer { bench.finish() }
        let phone = bench.model("phone"), mac = bench.model("mac"), ipad = bench.model("ipad")
        let words = "harbor velvet candle ripple pebble lantern"
        try await phone.createIdentity(name: "Μαρία")
        try await bench.link(mac, to: phone)
        #expect(mac.backupStatus == .none)
        try await phone.backUp(passphrase: words, checkingExisting: false)
        // The Mac doesn't know, and must not replace it by surprise.
        await #expect(throws: ProfileError.backedUpElsewhere) { try await mac.backUp(passphrase: "another one entirely", checkingExisting: false) }
        try await mac.backUp(passphrase: words, checkingExisting: true)
        guard case .upToDate = mac.backupStatus else { Issue.record("not backed up"); return }
        try await bench.link(ipad, to: phone)
        guard case .upToDate = ipad.backupStatus else { Issue.record("the backup didn't come along"); return }
    }

    @Test func everyLinkErrorIsExplained() {
        for error in [LinkError.notALinkCode, .unsupportedVersion, .expired, .alreadyUsed, .differentAccount, .interrupted, .noAnswer, .notSent, .tooLarge, .damaged] {
            #expect(!AppModel.describe(linkError: error).isEmpty)
        }
        #expect(AppModel.describe(linkError: LinkError.differentAccount).contains("different Apple IDs"))
    }
}

@MainActor @Suite(.serialized) struct ProfileAppTests {
    @Test func profilesShareNothingOnTheDevice() async throws {
        let bench = try Bench(); defer { bench.finish() }
        let manager = bench.manager("phone")
        try await manager.active.model.createIdentity(name: "Home")
        #expect(!manager.hasSeveral)
        try manager.add()
        let work = manager.active
        #expect(!work.id.isFirst && work.model.phase == .onboarding)
        // A second tap doesn't make a second empty profile.
        manager.activate(.first); try manager.add()
        #expect(manager.entries.count == 2 && manager.activeID == work.id)
        try await work.model.createIdentity(name: "Work")

        let home = manager.entries[0]
        let a = try #require(home.model.env), b = try #require(work.model.env)
        #expect(a.wrapperTag != b.wrapperTag && a.databaseURL != b.databaseURL && a.cloudState != b.cloudState)
        #expect(try a.secrets.data(for: IdentityStore.keyAccount) != b.secrets.data(for: IdentityStore.keyAccount))
        #expect(home.model.identity?.fingerprint != work.model.identity?.fingerprint)
        #expect(home.model.identity?.mailbox != work.model.identity?.mailbox && home.model.identity?.address != work.model.identity?.address)

        let friend = bench.model("friend")
        try await friend.createIdentity(name: "Νίκος")
        try bench.introduce(work.model, friend)
        #expect(home.model.contacts.isEmpty && work.model.contacts.count == 1)
        work.appearance.select(.olive)
        #expect(home.appearance.choice == .preset(.aegean) && work.appearance.choice == .preset(.olive))

        // Everything is found again at the next launch, including which one was open.
        let relaunched = bench.manager("phone")
        #expect(relaunched.entries.map(\.id) == manager.entries.map(\.id) && relaunched.activeID == work.id)
        #expect(relaunched.active.model.identity?.displayName == "Work" && relaunched.active.appearance.choice == .preset(.olive))
    }

    @Test func eachBackupRestoresItsOwnProfile() async throws {
        let bench = try Bench(); defer { bench.finish() }
        let manager = bench.manager("phone"), words = "harbor velvet candle ripple pebble lantern"
        try await manager.active.model.createIdentity(name: "Home")
        try manager.add()
        try await manager.active.model.createIdentity(name: "Work")
        for entry in manager.entries { try await entry.model.backUp(passphrase: words, checkingExisting: false) }

        // A new device finds both; one passphrase opens both, so it asks.
        let new = bench.manager("new")
        await new.active.model.lookForBackup()
        #expect(new.active.model.foundBackups.count == 2)
        try await new.active.model.restoreBackup(passphrase: words)
        #expect(Set(new.active.model.restoreChoices.map(\.displayName)) == ["Home", "Work"])
        try new.active.model.restore(#require(new.active.model.restoreChoices.first { $0.displayName == "Home" }))
        // The second profile is offered only the one that isn't here yet.
        try new.add()
        await new.active.model.lookForBackup()
        #expect(new.active.model.foundBackups.count == 1)
        try await new.active.model.restoreBackup(passphrase: words)
        #expect(new.active.model.identity?.displayName == "Work")
        #expect(new.active.model.identity?.fingerprint == manager.entries[1].model.identity?.fingerprint)
    }

    @Test func erasingOneLeavesTheOther() async throws {
        let bench = try Bench(); defer { bench.finish() }
        let manager = bench.manager("phone")
        try await manager.active.model.createIdentity(name: "Home")
        let fingerprint = manager.active.model.identity?.fingerprint
        try manager.add()
        let work = manager.active
        try await work.model.createIdentity(name: "Work")
        let folder = try #require(work.model.env).databaseURL.deletingLastPathComponent()
        try await work.model.backUp(passphrase: "harbor velvet candle ripple pebble lantern", checkingExisting: false)
        try work.model.eraseFromDevice()
        #expect(manager.entries.count == 1 && manager.activeID == .first)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(manager.active.model.identity?.fingerprint == fingerprint)
        #expect(try bench.environment("phone").identities.load()?.fingerprint == fingerprint)
    }

    @Test func cancellingANewProfileLeavesNothing() async throws {
        let bench = try Bench(); defer { bench.finish() }
        let manager = bench.manager("phone")
        try await manager.active.model.createIdentity(name: "Home")
        try manager.add()
        let new = manager.activeID
        let folder = try #require(manager.active.model.env).databaseURL.deletingLastPathComponent()
        manager.cancelNew(new)
        #expect(manager.entries.count == 1 && !FileManager.default.fileExists(atPath: folder.path))
        manager.cancelNew(.first)   // never the first one
        #expect(manager.active.model.phase == .ready)
    }

    /// A list that can't be read is not an empty list.
    @Test func anUnreadableListIsNeverOverwritten() async throws {
        let bench = try Bench(); defer { bench.finish() }
        let manager = bench.manager("phone")
        try await manager.active.model.createIdentity(name: "Home")
        try manager.add()
        try await manager.active.model.createIdentity(name: "Work")
        let secrets = KeychainStore(service: bench.id + ".phone"), good = try #require(try secrets.data(for: ProfileRegistry.account))
        try secrets.set(Data("?".utf8), for: ProfileRegistry.account)
        let later = bench.manager("phone")
        #expect(later.entries.count == 1)
        #expect(throws: (any Error).self) { try later.add() }
        #expect(try secrets.data(for: ProfileRegistry.account) == Data("?".utf8))
        // Readable again when the app comes to the front.
        try secrets.set(good, for: ProfileRegistry.account)
        await later.becameActive()
        #expect(later.entries.count == 2 && later.active.model.identity?.displayName == "Work")
    }

    @Test func alertsNameTheProfileOnlyWhenThereAreSeveral() async throws {
        let bench = try Bench(); defer { bench.finish() }
        let log = AlertLog(), manager = bench.manager("phone", alerts: log), friend = bench.model("friend")
        manager.isActive = { false }
        try await friend.createIdentity(name: "Νίκος")
        try await manager.active.model.createIdentity(name: "Home")
        try bench.introduce(manager.active.model, friend)
        let home = try friend.openChat(with: friend.contacts[0])
        await friend.send(text: "one", in: home)
        await manager.receiveAll()
        #expect(log.posted.isEmpty)   // iCloud's own "New message" is enough

        try manager.add()
        try await manager.active.model.createIdentity(name: "Work")
        try bench.introduce(manager.active.model, friend)
        let work = try friend.openChat(with: #require(friend.contacts.first { $0.displayName == "Work" }))
        await friend.send(text: "two", in: work)
        await manager.receiveAll()
        #expect(log.posted == ["New message · Work"])
        manager.isActive = { true }
        await friend.send(text: "three", in: home)
        await manager.receiveAll()
        #expect(log.posted.count == 1)
        #expect(!log.posted.contains { $0?.contains("Νίκος") == true || $0?.contains("two") == true })
    }
}

/// An install of 1.0.0 (its own database, keys under its own Keychain names) opened by this version.
@MainActor @Suite struct UpgradeAppTests {
    @Test func everythingIsStillThere() throws {
        let bundle = Bundle(for: BundleToken.self)
        let fixtures = try #require(bundle.url(forResource: "Fixtures", withExtension: nil))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("upgrade-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for suffix in ["", "-wal"] {
            try FileManager.default.copyItem(at: fixtures.appendingPathComponent("store-1.0.0.sqlite" + suffix), to: folder.appendingPathComponent("store.sqlite" + suffix))
        }
        let meta = try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: fixtures.appendingPathComponent("store-1.0.0.plist")), format: nil) as? [String: Any])
        func data(_ key: String) throws -> Data { try #require(meta[key] as? Data) }

        let service = "tests.upgrade." + UUID().uuidString, tag = service + ".wrapping-key"
        let secrets = KeychainStore(service: service), wrapper = try SecureEnclaveKeyWrapper(tag: tag)
        // The names as 1.0.0 had them, written out so that a rename breaks this test.
        try secrets.set(wrapper.wrap(data("privateKey")), for: "identity-key.wrapped")
        try secrets.set(data("profile"), for: "identity-profile")
        try secrets.set(wrapper.wrap(data("databaseKey")), for: "database-key.wrapped")
        try secrets.set(data("ledger"), for: "key-backup.state")
        try Data("1".utf8).write(to: folder.appendingPathComponent("install-marker"))

        let model = AppModel(environment: {
            try .make(service: service, wrapperTag: tag, databaseURL: folder.appendingPathComponent("store.sqlite"),
                      loopbackRoot: folder.appendingPathComponent("cloud"))
        }, defaults: UserDefaults(suiteName: service)!)
        defer { try? model.env?.eraseFromDevice(); try? FileManager.default.removeItem(at: folder) }
        #expect(model.phase == .ready)
        #expect(model.identity?.fingerprint.hex == meta["fingerprint"] as? String)
        #expect(try model.identity?.privateKey.data == data("privateKey"))
        #expect(model.contacts.count == 4 && model.conversations.count == 2 && model.unreadTotal == 0)
        #expect(model.conversations.reduce(0) { $0 + model.messages(in: $1.id).count } == 7)
        #expect(model.linkedDevices.isEmpty && !model.offerBackup)
        guard case .upToDate = model.backupStatus else { Issue.record("the 1.0.0 backup is called out of date"); return }
    }

    @Test func theFirstProfileKeepsTheOldNames() {
        #expect(ProfileID.first.service(base: "x") == "x" && ProfileID.first.suffix.isEmpty)
        #expect(ProfileID.first.folder(support: URL(fileURLWithPath: "/s")) == URL(fileURLWithPath: "/s"))
        #expect(Appearance.key(for: .first) == "appearance.background")
    }
}

private final class BundleToken {}
