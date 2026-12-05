import XCTest

/// Soak (bug B): cycles the chats list, a 1:1 chat, the group, the attach sheet and a photo send,
/// Settings and Backup, and background/foreground, for SOAK_MINUTES (default 15). The app runs
/// with the demo data on loopback, its receive loop polling, `-soak.refresh YES` running the
/// background-refresh handler off the main thread every 15 s, and the host script sending
/// simulated pushes. Any crash ends the test: the app must stay in the foreground throughout.
///
/// Seed the simulator first with `scripts/uitest_seed.sh`. Inputs (TEST_RUNNER_<NAME> → <NAME>):
/// SOAK_MINUTES.
final class SoakTest: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
    }

    private func element(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    private func alive(_ step: String, _ cycle: Int) {
        XCTAssertEqual(app.state, .runningForeground, "cycle \(cycle), \(step): the app isn't running (crashed?)")
    }

    private func tap(_ id: String, _ cycle: Int, timeout: TimeInterval = 20) {
        let e = element(id)
        XCTAssertTrue(e.waitForExistence(timeout: timeout), "cycle \(cycle): missing \(id)")
        e.tap()
    }

    private func back() {
        guard !isPad else { return }
        let back = element("header.back")
        if back.waitForExistence(timeout: 3), back.isHittable { back.tap() }
        _ = element("chats.qr").waitForExistence(timeout: 10)
    }

    private func sendPhoto(_ cycle: Int) {
        tap("chat.attach", cycle)
        let row = element("attach.photos")
        XCTAssertTrue(row.waitForExistence(timeout: 5), "cycle \(cycle): attach sheet")
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.5)).tap()
        let image = AttachFlows.pickerPhoto(in: app)
        XCTAssertTrue(image.waitForExistence(timeout: 20), "cycle \(cycle): Photos picker")
        let before = app.descendants(matching: .any).matching(identifier: "attachment.mine").count
        AttachFlows.press(image)
        let add = app.buttons["Add"]
        if add.waitForExistence(timeout: 2) { AttachFlows.press(add) }
        let more = NSPredicate { _, _ in self.app.descendants(matching: .any).matching(identifier: "attachment.mine").count > before }
        XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: more, evaluatedWith: nil)], timeout: 30), .completed,
                       "cycle \(cycle): photo not sent")
    }

    private func sendText(_ text: String, _ cycle: Int) {
        let field = element("chat.field")
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText(text)
        tap("chat.send", cycle)
    }

    func testSoak() {
        let minutes = Double(ProcessInfo.processInfo.environment["SOAK_MINUTES"] ?? "") ?? 15
        app = XCUIApplication()
        app.launchArguments = ["-demo.data", "YES", "-soak.refresh", "YES"]
        app.launch()
        XCTAssertTrue(element("chats.qr").waitForExistence(timeout: 60))
        let end = Date().addingTimeInterval(minutes * 60)
        var cycle = 0
        while Date() < end {
            cycle += 1
            alive("start", cycle)

            tap("chat.Alex", cycle)
            XCTAssertTrue(element("chat.field").waitForExistence(timeout: 20))
            if cycle % 3 == 1 { sendPhoto(cycle) } else { sendText("Soak \(cycle)", cycle) }
            alive("1:1 chat", cycle)
            back()

            tap("chat.Οικογένεια", cycle)
            XCTAssertTrue(element("chat.field").waitForExistence(timeout: 20))
            sendText("Group \(cycle)", cycle)
            tap("chat.attach", cycle)
            tap("attach.cancel", cycle)
            alive("group", cycle)
            back()

            tap("chats.settings", cycle)
            let status = element("settings.backup.status")
            XCTAssertTrue(status.waitForExistence(timeout: 20))
            var tries = 0
            while !status.isHittable && tries < 4 { app.swipeUp(); tries += 1 }
            app.swipeDown(); app.swipeDown()
            alive("settings/backup", cycle)
            back()

            XCUIDevice.shared.press(.home)
            sleep(cycle % 4 == 0 ? 20 : 3)
            app.activate()
            XCTAssertTrue(element("chats.qr").waitForExistence(timeout: 20), "cycle \(cycle): back in the foreground")
            alive("foreground", cycle)
        }
        let attachment = XCTAttachment(string: "soak: \(cycle) cycles in \(Int(minutes)) minutes, no crash")
        attachment.name = "soak-summary"
        attachment.lifetime = .keepAlways
        add(attachment)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "soak-end"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
