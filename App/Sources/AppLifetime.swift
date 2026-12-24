import Foundation
import SealedStorage
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Asks the system not to suspend the app while something is under way.
@MainActor protocol WorkAssertions {
    /// Returns what ends the request, or `nil` if the system won't give any more time. `expired` is
    /// called when time has run out: the work must let go of its locks before it returns.
    func begin(_ name: String, expired: @escaping @MainActor () -> Void) -> (@MainActor () -> Void)?
}

/// Whether the app is in the background, and what still has to finish there.
///
/// The system terminates an app that is suspended while it holds a file lock (0xDEAD10CC). So every
/// piece of work that writes to a database runs inside `during`, which asks the system for time, and
/// the databases are suspended (`DatabaseSuspension`) as soon as the app is in the background with
/// no such work left, or when the time runs out. They resume when the app comes back, or when a push
/// or background refresh starts new work.
@MainActor
final class AppLifetime {
    static let shared = AppLifetime()
    /// The databases are open again and the app is on screen: what is shown may be out of date.
    nonisolated static let returned = Notification.Name("AppLifetime.returned")

    private(set) var isBackground = false
    private let assertions: any WorkAssertions
    /// How long the databases stay open after leaving the screen, for the system's picture of the app.
    private let grace: Duration
    private var next = 0
    /// Work the system has given time for.
    private var underway: [Int: @MainActor () -> Void] = [:]
    private var observers: [any NSObjectProtocol] = []
    private var suspension: DatabaseSuspension { .shared }

    init(assertions: any WorkAssertions = SystemAssertions(), grace: Duration = .seconds(2)) {
        self.assertions = assertions
        self.grace = grace
    }

    func during<T>(_ name: String, _ body: () async throws -> T) async rethrows -> T {
        let work = begin(name)
        defer { end(work) }
        return try await body()
    }

    private func begin(_ name: String) -> Int {
        next += 1
        let id = next
        if let end = assertions.begin(name, expired: { [weak self] in self?.expire(id) }) {
            underway[id] = end
            if isBackground { suspension.resume() }
        }
        return id
    }

    private func end(_ id: Int) {
        guard let release = underway.removeValue(forKey: id) else { return }
        suspendIfIdle()
        release()
    }

    /// Time is up: every transaction is rolled back, and whatever needs it is done again later.
    private func expire(_ id: Int) {
        if isBackground { suspension.suspend() }
        underway.removeValue(forKey: id)?()
    }

    private func suspendIfIdle() { if isBackground, underway.isEmpty { suspension.suspend() } }

    func enteredBackground() {
        guard !isBackground else { return }
        isBackground = true
        // Asked for at once: the app may be suspended as soon as this returns.
        let work = begin("Leaving the screen")
        guard underway[work] != nil else { return suspendIfIdle() }
        Task { try? await Task.sleep(for: grace); end(work) }
    }

    func returnedToScreen() {
        guard isBackground else { return }
        isBackground = false
        suspension.resume()
        NotificationCenter.default.post(name: Self.returned, object: nil)
    }

    /// Follows the app's own notifications. Not in unit tests, which open databases of their own.
    func start() {
        guard observers.isEmpty, ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        #if os(iOS)
        on(UIApplication.didEnterBackgroundNotification) { $0.enteredBackground() }
        on(UIApplication.willEnterForegroundNotification) { $0.returnedToScreen() }
        on(UIApplication.didBecomeActiveNotification) { $0.returnedToScreen() }
        // Started by a push or for background refresh, or on the way to the screen.
        if UIApplication.shared.applicationState == .background { enteredBackground() }
        #else
        // A window behind others is still on screen and is still drawn from the database.
        for name in [NSApplication.didChangeOcclusionStateNotification, NSApplication.didBecomeActiveNotification,
                     NSApplication.didResignActiveNotification, NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
            on(name) { NSApp.isActive || NSApp.occlusionState.contains(.visible) ? $0.returnedToScreen() : $0.enteredBackground() }
        }
        #endif
    }

    private func on(_ name: Notification.Name, _ action: @escaping @MainActor (AppLifetime) -> Void) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
            // The system posts these on the main thread, and the app may be suspended soon after.
            MainActor.assumeIsolated { if let self { action(self) } }
        })
    }
}

struct SystemAssertions: WorkAssertions {
    #if os(iOS)
    func begin(_ name: String, expired: @escaping @MainActor () -> Void) -> (@MainActor () -> Void)? {
        let app = UIApplication.shared
        let task = app.beginBackgroundTask(withName: name) { MainActor.assumeIsolated { expired() } }
        guard task != .invalid else { return nil }
        // Known only once time was asked for. Nothing new starts when hardly any is left.
        if app.applicationState == .background, app.backgroundTimeRemaining < 4 { app.endBackgroundTask(task); return nil }
        return { app.endBackgroundTask(task) }
    }
    #else
    /// Keeps the Mac from putting the app to sleep (App Nap) or ending it in the middle of something.
    func begin(_ name: String, expired: @escaping @MainActor () -> Void) -> (@MainActor () -> Void)? {
        let token = ProcessInfo.processInfo.beginActivity(options: [.background, .suddenTerminationDisabled, .automaticTerminationDisabled], reason: name)
        return { ProcessInfo.processInfo.endActivity(token) }
    }
    #endif
}
