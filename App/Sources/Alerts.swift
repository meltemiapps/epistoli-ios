#if os(iOS)
import BackgroundTasks
import UIKit
#else
import AppKit
#endif
import OSLog
import SwiftUI
#if DEBUG || DEMO_DATA
import SealedStorage
import KeyExchange
import Messaging
#endif
import UserNotifications

/// The part of UNUserNotificationCenter the app uses, so tests can count the prompts.
protocol AlertAuthorizing: Sendable {
    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool
}

extension UNUserNotificationCenter: AlertAuthorizing {}

/// "New message" alerts. They never say who wrote or what: CloudKit sends the fixed text
/// `CloudKitTransport.alertBody`, and the app adds nothing to it.
///
/// Permission is asked once, the first time a chat is opened, never at launch or during
/// onboarding, and only when the transport can push (CloudKit; the loopback folder can't).
@MainActor
final class AlertPermission {
    static let askedKey = "alerts.asked"

    private let center: any AlertAuthorizing
    private let defaults: UserDefaults
    private let canPush: Bool
    private let register: @MainActor () -> Void

    init(center: any AlertAuthorizing = UNUserNotificationCenter.current(), defaults: UserDefaults = .standard,
         canPush: Bool, register: @escaping @MainActor () -> Void = { Platform.registerForPushes() }) {
        self.center = center
        self.defaults = defaults
        self.canPush = canPush
        self.register = register
    }

    var hasAsked: Bool { defaults.bool(forKey: Self.askedKey) }

    /// Call when a chat appears. Asks the first time only; returns whether it asked.
    @discardableResult
    func chatOpened() async -> Bool {
        guard canPush, !hasAsked else { return false }
        defaults.set(true, forKey: Self.askedKey)
        let granted = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        if granted { register() }
        return true
    }
}

/// Push and background-refresh entry points. Both only trigger a fetch.
@MainActor
final class AppDelegate: NSObject, UNUserNotificationCenterDelegate {
    nonisolated static let fetchRequested = Notification.Name("fetchRequested")
    /// An alert that names a profile was opened; the object is the profile's ID.
    nonisolated static let profileRequested = Notification.Name("profileRequested")

    nonisolated static var refreshTaskID: String { (Bundle.main.bundleIdentifier ?? "app") + ".refresh" }

    private func launched() {
        AppLifetime.shared.start()
        UNUserNotificationCenter.current().delegate = self
        // Alerts were allowed earlier: register again, as Apple asks apps to do at every launch.
        if UserDefaults.standard.bool(forKey: AlertPermission.askedKey) { Platform.registerForPushes() }
        #if DEBUG || DEMO_DATA
        if UserDefaults.standard.bool(forKey: "soak.refresh") { SoakRefresh.start() }
        #endif
    }

    /// In the app the chats update by themselves: no banner on top.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        // Our own alert that names a profile, posted while the app was in the background.
        if notification.request.content.userInfo[UNUserNotificationCenter.profileKey] != nil { return await Platform.isActive ? [] : [.banner, .list] }
        await MainActor.run { NotificationCenter.default.post(name: Self.fetchRequested, object: nil) }
        return []
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let profile = response.notification.request.content.userInfo[UNUserNotificationCenter.profileKey] as? String else { return }
        await MainActor.run { NotificationCenter.default.post(name: Self.profileRequested, object: profile) }
    }
}

#if os(macOS)
extension AppDelegate: NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // The app is dark whatever the Mac's setting, and glass goes by the window, not by SwiftUI:
        // without this it turns pale, and white text on it hard to read, on a Mac in light mode.
        NSApp.appearance = NSAppearance(named: .darkAqua)
        launched()
    }

    /// A CloudKit push: fetch. The alert itself (if any) is shown by the system.
    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        NotificationCenter.default.post(name: Self.fetchRequested, object: nil)
    }
}
#else
extension AppDelegate: UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        BackgroundRefresh.register(with: BGTaskScheduler.shared)
        launched()
        return true
    }

    /// A CloudKit push: fetch. The alert itself (if any) is shown by the system.
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async
        -> UIBackgroundFetchResult {
        await MainActor.run { NotificationCenter.default.post(name: Self.fetchRequested, object: nil) }
        try? await Task.sleep(for: .seconds(10))
        return .newData
    }

    nonisolated static func scheduleRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: refreshTaskID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }
}
#endif

#if os(iOS)
// MARK: Background refresh

/// A background task as the refresh handler uses it (BGTask, or a stand-in in tests).
protocol RefreshTask: AnyObject {
    func setTaskCompleted(success: Bool)
    var expirationHandler: (() -> Void)? { get set }
}

extension BGTask: RefreshTask {}

/// The part of BGTaskScheduler the app uses, so tests can see how the handler is registered.
protocol RefreshTaskScheduling {
    @discardableResult
    func register(forTaskWithIdentifier identifier: String, using queue: DispatchQueue?,
                  launchHandler: @escaping @Sendable (any RefreshTask) -> Void) -> Bool
}

extension BGTaskScheduler: RefreshTaskScheduling {
    @discardableResult
    func register(forTaskWithIdentifier identifier: String, using queue: DispatchQueue?,
                  launchHandler: @escaping @Sendable (any RefreshTask) -> Void) -> Bool {
        register(forTaskWithIdentifier: identifier, using: queue, launchHandler: Self.systemLaunchHandler(launchHandler))
    }

    /// The closure BackgroundTasks itself calls, on whatever queue it likes. Nonisolated, so it
    /// can't carry main-actor isolation into the system's queue again (bug B).
    nonisolated static func systemLaunchHandler(_ handler: @escaping @Sendable (any RefreshTask) -> Void)
        -> @Sendable (BGTask) -> Void {
        { task in handler(task) }
    }
}

/// The background app refresh: schedule the next one and ask for a fetch.
///
/// Builds 1–6 registered a closure written inside `AppDelegate` (main-actor isolated, because
/// UIApplicationDelegate is) with `using: nil`, so BackgroundTasks called it on a background
/// queue and Swift's runtime isolation check stopped the app (EXC_BREAKPOINT in
/// dispatch_assert_queue, every TestFlight crash report for builds 4–6). The handler is now
/// nonisolated, registered on the main queue, and hops to the main actor itself.
enum BackgroundRefresh {
    nonisolated static func register(with scheduler: some RefreshTaskScheduling, fetchWindow: Duration = .seconds(20)) {
        scheduler.register(forTaskWithIdentifier: AppDelegate.refreshTaskID, using: .main) { task in
            handle(task, fetchWindow: fetchWindow)
        }
    }

    /// Safe to call on any thread: nothing here touches main-actor state before the hop.
    /// `fetchWindow`: how long a fetch gets before the task is reported finished.
    nonisolated static func handle(_ task: any RefreshTask, fetchWindow: Duration = .seconds(20)) {
        let box = TaskBox(task)
        task.expirationHandler = { box.complete(false) }
        Task { @MainActor in
            AppDelegate.scheduleRefresh()
            NotificationCenter.default.post(name: AppDelegate.fetchRequested, object: nil)
            // The fetch runs on the model's receive task; give it a moment, then finish.
            try? await Task.sleep(for: fetchWindow)
            box.complete(true)
        }
    }

    /// Completes the task once, from whichever of expiry and the fetch window comes first.
    private final class TaskBox: @unchecked Sendable {
        private let lock = NSLock()
        private var task: (any RefreshTask)?
        init(_ task: any RefreshTask) { self.task = task }
        func complete(_ success: Bool) {
            lock.lock(); let task = self.task; self.task = nil; lock.unlock()
            task?.setTaskCompleted(success: success)
        }
    }
}

#if DEBUG || DEMO_DATA
/// Soak test only (`-soak.refresh YES`, Debug or DEMO_DATA builds, never the shipping archive).
/// Every 15 seconds:
/// - on a device, has BackgroundTasks launch the real task through Apple's debugging hook
///   (`_simulateLaunchForTaskWithIdentifier:`); simulators can't schedule BGTasks, so there it
///   does nothing;
/// - everywhere, calls the handler `BackgroundRefresh.register` registers, from a background
///   queue, as BackgroundTasks does.
/// Each refresh is counted in the `soak.refreshCount` default, so the host can check it ran.
enum SoakRefresh {
    private final class FakeTask: RefreshTask, @unchecked Sendable {
        var expirationHandler: (() -> Void)?
        func setTaskCompleted(success: Bool) {}
    }

    private final class Capture: RefreshTaskScheduling, @unchecked Sendable {
        var handler: (@Sendable (any RefreshTask) -> Void)?
        func register(forTaskWithIdentifier identifier: String, using queue: DispatchQueue?,
                      launchHandler: @escaping @Sendable (any RefreshTask) -> Void) -> Bool {
            handler = launchHandler
            return true
        }
    }

    @MainActor static func start() {
        UserDefaults.standard.set(0, forKey: "soak.refreshCount")
        NotificationCenter.default.addObserver(forName: AppDelegate.fetchRequested, object: nil, queue: .main) { _ in
            let defaults = UserDefaults.standard
            let count = defaults.integer(forKey: "soak.refreshCount") + 1
            defaults.set(count, forKey: "soak.refreshCount")
            Logger(subsystem: Bundle.main.bundleIdentifier ?? "app", category: "soak").notice("soak refresh \(count, privacy: .public)")
        }
        let capture = Capture()
        BackgroundRefresh.register(with: capture)
        guard let handler = capture.handler else { return }
        let launch = NSSelectorFromString("_simulateLaunchForTaskWithIdentifier:")
        Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { _ in
            let scheduler = BGTaskScheduler.shared
            if scheduler.responds(to: launch) {
                AppDelegate.scheduleRefresh()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { _ = scheduler.perform(launch, with: AppDelegate.refreshTaskID) }
            }
            DispatchQueue.global(qos: .background).async { handler(FakeTask()) }
        }
    }
}
#endif
#endif

#if os(macOS) && (DEBUG || DEMO_DATA)
/// Soak test only: asks for a fetch every 15 seconds, as pushes would.
enum SoakRefresh {
    @MainActor static func start() {
        UserDefaults.standard.set(0, forKey: "soak.refreshCount")
        Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { _ in
            let defaults = UserDefaults.standard
            defaults.set(defaults.integer(forKey: "soak.refreshCount") + 1, forKey: "soak.refreshCount")
            NotificationCenter.default.post(name: AppDelegate.fetchRequested, object: nil)
        }
    }
}
#endif

#if DEBUG || DEMO_DATA
/// Soak test only: sends a message every two seconds and looks for a file lock every second. Prints,
/// each 15 seconds, what was sent, what is in the database, and how often a lock stayed.
/// Release builds need `OTHER_SWIFT_FLAGS="$(inherited) -DDEMO_DATA"`, for `FileLockProbe` too.
@MainActor
enum SoakSender {
    private static var looks = 0, midWrite = 0, held = 0

    static func send(from model: AppModel) {
        guard UserDefaults.standard.bool(forKey: "soak.refresh"), let env = model.env else { return }
        let start = Date(), file = env.databaseURL
        Task {
            while true {
                try? await Task.sleep(for: .seconds(1))
                looks += 1
                var found = 0
                for _ in 0..<5 where FileLockProbe.isLocked(file) { found += 1; try? await Task.sleep(for: .milliseconds(100)) }
                if found == 5 { held += 1 } else if found > 0 { midWrite += 1 }
            }
        }
        Task {
            var sent = 0
            guard let chat = model.conversations.first?.id else { return }
            while true {
                try? await Task.sleep(for: .seconds(2))
                await model.send(text: "soak \(sent)", in: chat)
                sent += 1
                guard sent % 7 == 0 else { continue }
                let stored = try? await AppLifetime.shared.during("Counting") {
                    try env.conversations.messages(in: chat).filter { if case .text(let text) = $0.content { text.hasPrefix("soak ") } else { false } }.count
                }
                let background = AppLifetime.shared.isBackground, suspended = DatabaseSuspension.shared.isSuspended
                print("SOAK t=\(Int(-start.timeIntervalSinceNow)) background=\(background) suspended=\(suspended) sent=\(sent) stored=\(stored ?? -1) looks=\(looks) midwrite=\(midWrite) held=\(held)")
                fflush(stdout)
            }
        }
    }
}
#endif
