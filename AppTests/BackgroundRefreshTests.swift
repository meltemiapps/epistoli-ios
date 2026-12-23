#if os(iOS)
import Foundation
import BackgroundTasks
import Testing
@testable import Epistoli

/// Regression for the TestFlight crash in builds 4–6: the background refresh handler ran on a
/// background queue while being main-actor isolated, and Swift's isolation check trapped
/// (EXC_BREAKPOINT in dispatch_assert_queue from BGTaskScheduler's _runTask).
@Suite(.serialized)
struct BackgroundRefreshTests {
    final class FakeTask: RefreshTask, @unchecked Sendable {
        private let lock = NSLock()
        private var results: [Bool] = []
        var expirationHandler: (() -> Void)?
        func setTaskCompleted(success: Bool) { lock.lock(); results.append(success); lock.unlock() }
        var completions: [Bool] { lock.lock(); defer { lock.unlock() }; return results }
    }

    final class FakeScheduler: RefreshTaskScheduling, @unchecked Sendable {
        var identifier: String?
        var queue: DispatchQueue?
        var handler: (@Sendable (any RefreshTask) -> Void)?
        func register(forTaskWithIdentifier identifier: String, using queue: DispatchQueue?,
                      launchHandler: @escaping @Sendable (any RefreshTask) -> Void) -> Bool {
            self.identifier = identifier; self.queue = queue; handler = launchHandler
            return true
        }
    }

    private func waitUntil(_ condition: () -> Bool, timeout: Duration = .seconds(5)) async {
        let end = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    @Test func registersOnTheMainQueue() {
        let scheduler = FakeScheduler()
        BackgroundRefresh.register(with: scheduler)
        #expect(scheduler.identifier == AppDelegate.refreshTaskID)
        #expect(scheduler.queue === DispatchQueue.main)
        #expect(scheduler.handler != nil)
    }

    /// Exactly what BGTaskScheduler does with `using: nil`: call the handler on a background
    /// queue. Build 6 trapped here; now it posts a fetch request and completes the task.
    @Test func handlerRunsSafelyOffTheMainThread() async {
        let scheduler = FakeScheduler()
        BackgroundRefresh.register(with: scheduler, fetchWindow: .milliseconds(50))
        let task = FakeTask()
        let posted = Counter()
        let observer = NotificationCenter.default.addObserver(forName: AppDelegate.fetchRequested, object: nil, queue: nil) { _ in
            posted.increment()
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let handler = scheduler.handler!
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .background).async {
                #expect(!Thread.isMainThread)
                handler(task)
                done.resume()
            }
        }
        await waitUntil { task.completions == [true] && posted.value >= 1 }
        #expect(task.completions == [true])
        #expect(posted.value >= 1)
    }

    /// On the queue it's registered with (main), and when the system expires the task first:
    /// completed once, as failed.
    @Test func expiryCompletesOnce() async {
        let scheduler = FakeScheduler()
        BackgroundRefresh.register(with: scheduler, fetchWindow: .milliseconds(300))
        let task = FakeTask()
        let handler = scheduler.handler!
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { handler(task); task.expirationHandler?(); done.resume() }
        }
        try? await Task.sleep(for: .milliseconds(500))
        #expect(task.completions == [false])
    }

    /// The closure BackgroundTasks actually calls, run the way it runs it: on a background queue,
    /// with a real BGAppRefreshTask. Builds 4–6 trapped right here.
    @Test func systemClosureRunsOffTheMainThread() async throws {
        let taskClass = try #require(NSClassFromString("BGAppRefreshTask") as? NSObject.Type)
        let task = try #require(taskClass.init() as? BGTask)
        let expected = ObjectIdentifier(task)
        let seen = Counter()
        let system = BGTaskScheduler.systemLaunchHandler { received in
            if ObjectIdentifier(received) == expected { seen.increment() }
        }
        // BGTask isn't Sendable; BackgroundTasks hands it across queues just like this.
        nonisolated(unsafe) let handedOver = task
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .background).async {
                #expect(!Thread.isMainThread)
                system(handedOver)
                done.resume()
            }
        }
        #expect(seen.value == 1)
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() { lock.lock(); count += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    }
}
#endif
