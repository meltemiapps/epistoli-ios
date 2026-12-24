import Foundation
import Observation
import SwiftUI
import UserNotifications
import EpistoliCore
import KeyExchange
import Messaging
import SealedStorage

/// One identity on this device. The first profile is everything a 1.0.0 install had, under the same
/// names; every further profile has its own Keychain items, Secure Enclave key, database and folder.
struct ProfileID: Hashable, Codable, Identifiable, Sendable {
    let raw: String
    var id: String { raw }

    static let first = ProfileID(raw: "first")
    var isFirst: Bool { self == .first }

    static func new() -> ProfileID { ProfileID(raw: String(MailboxID.random().hex.prefix(12))) }

    /// Appended to the names 1.0.0 used for preferences. Empty for the first profile.
    var suffix: String { isFirst ? "" : "." + raw }

    /// The Keychain service. The Secure Enclave key's tag is this plus ".wrapping-key".
    func service(base: String) -> String { isFirst ? base : base + ".profile." + raw }

    /// The database, transport state and background photo.
    func folder(support: URL) -> URL {
        isFirst ? support : support.appendingPathComponent("Profiles", isDirectory: true).appendingPathComponent(raw, isDirectory: true)
    }
}

/// The list of further profiles. It is a Keychain item, like the keys themselves, so that after a
/// reinstall every key still on the device can be found.
struct ProfileRegistry: Sendable {
    static let account = "profiles"
    let secrets: KeychainStore

    /// Throws when the Keychain can't be read, before the first unlock for example. That must
    /// never pass for "no further profiles": the next save would then lose them.
    func further() throws -> [ProfileID] {
        guard let data = try secrets.data(for: Self.account) else { return [] }
        return try JSONDecoder().decode([ProfileID].self, from: data)
    }

    func save(_ further: [ProfileID]) throws {
        if further.isEmpty { try secrets.delete(Self.account) } else { try secrets.set(try JSONEncoder().encode(further), for: Self.account) }
    }
}

/// All profiles of this device, each with its own model running, and the one on screen.
@MainActor @Observable
final class ProfileManager {
    struct Entry: Identifiable {
        let id: ProfileID
        let model: AppModel
        let appearance: Appearance
    }

    static let limit = 5
    static let activeKey = "profiles.active"

    private(set) var entries: [Entry] = []
    private(set) var activeID: ProfileID = .first
    /// The open window's navigation, for the Mac menus.
    @ObservationIgnored weak var router: Router?
    var notice: String?
    private let registry: ProfileRegistry
    /// The list has been read, so it may be written.
    private var knowsAll = false
    private let makeEnvironment: @Sendable (ProfileID) throws -> AppEnvironment
    private let makeAppearance: @MainActor (ProfileID) -> Appearance
    private let defaults: UserDefaults
    private let alerts: any AlertPosting
    /// Tests replace it: whether the app is in front.
    var isActive: @MainActor () -> Bool = { Platform.isActive }

    init(registry: ProfileRegistry, defaults: UserDefaults = .standard, alerts: any AlertPosting = UNUserNotificationCenter.current(),
         makeEnvironment: @escaping @Sendable (ProfileID) throws -> AppEnvironment,
         makeAppearance: @escaping @MainActor (ProfileID) -> Appearance = { Appearance(profile: $0) }) {
        self.registry = registry
        self.defaults = defaults
        self.alerts = alerts
        self.makeEnvironment = makeEnvironment
        self.makeAppearance = makeAppearance
        entries.append(entry(.first))
        try? loadFurther()
    }

    private func loadFurther() throws {
        guard !knowsAll else { return }
        for id in try registry.further() where !entries.contains(where: { $0.id == id }) { entries.append(entry(id)) }
        knowsAll = true
        if let saved = defaults.string(forKey: Self.activeKey), entries.contains(where: { $0.id.raw == saved }) {
            activeID = ProfileID(raw: saved)
        }
    }

    private func saveFurther() throws {
        guard knowsAll else { return }
        try registry.save(entries.map(\.id).filter { !$0.isFirst })
    }

    /// The app came to the front: open what couldn't be opened while the device was locked, and fetch.
    func becameActive() async {
        let before = entries.count
        try? loadFurther()
        for entry in entries { entry.model.retryIfFailed() }
        if entries.count > before { startReceiving() }
        await receiveAll()
    }

    static func live() -> ProfileManager {
        let base = Bundle.main.bundleIdentifier ?? "app"
        let registry = ProfileRegistry(secrets: KeychainStore(service: base))
        #if DEBUG || DEMO_DATA
        let standard = UserDefaults.standard
        if standard.bool(forKey: "uitest.reset") || DemoData.isRequested {
            // A clean start for UI tests and screenshots: no further profiles either.
            for id in (try? registry.further()) ?? [] { try? AppEnvironment.live(profile: id).eraseFromDevice() }
            try? registry.save([])
            standard.removeObject(forKey: activeKey)
        }
        #endif
        return ProfileManager(registry: registry, makeEnvironment: { try AppEnvironment.live(profile: $0) })
    }

    private func entry(_ id: ProfileID) -> Entry {
        let make = makeEnvironment
        let model = AppModel(environment: { try make(id) }, defaults: defaults, profile: id)
        model.siblings = { [weak self] in 
            self?.entries.compactMap { other in other.id == id ? nil : other.model.identity.map { Sibling(profile: other.id, identity: $0) } } ?? []
        }
        model.onReceive = { [weak self] report in self?.received(report, in: id) }
        model.onLeave = { [weak self] in self?.left(id) }
        model.onUnlinked = { [weak self] name in
            // The first profile's own first screen says so; a further one is simply gone.
            if !id.isFirst { self?.notice = "Another of your devices unlinked the profile “\(name)”, so its key and chats were erased from this device." }
        }
        return Entry(id: id, model: model, appearance: makeAppearance(id))
    }

    var active: Entry { entries.first { $0.id == activeID } ?? entries[0] }
    /// More than one profile: the switcher, the notices and named alerts appear.
    var hasSeveral: Bool { entries.count > 1 }
    var canAdd: Bool { entries.count < Self.limit }

    func name(of entry: Entry) -> String { entry.model.identity?.displayName ?? "New profile" }

    func activate(_ id: ProfileID) {
        guard entries.contains(where: { $0.id == id }) else { return }
        activeID = id
        defaults.set(id.raw, forKey: Self.activeKey)
    }

    /// Settings › Profiles › Add: an empty profile, opened at its own first screen.
    func add() throws {
        try loadFurther()
        guard canAdd else { return }
        // One unfinished profile at a time.
        if let unfinished = entries.first(where: { !$0.id.isFirst && $0.model.phase == .onboarding }) { return activate(unfinished.id) }
        let id = ProfileID.new()
        entries.append(entry(id))
        do { try saveFurther() } catch {
            entries.removeAll { $0.id == id }
            throw error
        }
        activate(id)
    }

    /// Leaves the first screen of a further profile that was never set up.
    func cancelNew(_ id: ProfileID) {
        guard let entry = entries.first(where: { $0.id == id }), !id.isFirst, entry.model.phase == .onboarding else { return }
        entry.model.discard()
        left(id)
    }

    /// A profile's key was erased here. A further profile then goes away altogether.
    private func left(_ id: ProfileID) {
        guard !id.isFirst else { return }
        entries.removeAll { $0.id == id }
        try? saveFurther()
        defaults.removeObject(forKey: Appearance.key(for: id))
        if activeID == id { activate(.first) }
    }

    // MARK: Fetching and alerts

    func startReceiving() { for entry in entries where entry.model.phase == .ready { entry.model.startReceiving() } }

    /// After a push, in background refresh, and when the app comes to the front.
    func receiveAll() async {
        await AppLifetime.shared.during("Fetching messages") { for entry in entries { await entry.model.receiveNow() } }
    }

    /// Back on screen, with the databases open again.
    func reload() { for entry in entries { entry.model.retryIfFailed(); entry.model.reload() } }

    /// iCloud's alert is the same for every profile ("New message"), because naming the profile in
    /// it would tell Apple. When the app was woken and has fetched, it says which profile it was.
    private func received(_ report: ReceiveReport, in id: ProfileID) {
        guard !isActive() else { return }
        if report.received > 0 {
            guard hasSeveral, let entry = entries.first(where: { $0.id == id }) else { return }
            alerts.replaceGenericAlerts(with: AlertText.newMessage(for: name(of: entry)), profile: id.raw)
        } else if report.fromOwnDevices > 0 {
            // The alert was only about a message we sent from another device.
            alerts.replaceGenericAlerts(with: nil, profile: id.raw)
        }
    }
}

enum AlertText {
    /// Says which profile, never who wrote or what.
    static func newMessage(for profile: String) -> String { "\(CloudKitTransport.alertBody) · \(profile)" }
}

/// The part of the notification centre that naming a profile needs, so tests can watch it.
protocol AlertPosting: Sendable {
    /// Removes iCloud's "New message" alerts, and shows `text` instead if there is one.
    func replaceGenericAlerts(with text: String?, profile: String)
}

extension UNUserNotificationCenter: AlertPosting {
    static let profileKey = "profile"

    func replaceGenericAlerts(with text: String?, profile: String) {
        getDeliveredNotifications { delivered in
            let generic = delivered.filter { $0.request.content.body == CloudKitTransport.alertBody }.map(\.request.identifier)
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: generic)
        }
        guard let text else { return }
        let content = UNMutableNotificationContent()
        content.body = text
        content.userInfo = [Self.profileKey: profile]
        // One alert per profile: a newer one replaces it. No sound: iCloud's alert already made one.
        add(UNNotificationRequest(identifier: "message." + profile, content: content, trigger: nil))
    }
}
