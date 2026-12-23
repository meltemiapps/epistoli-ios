import XCTest

/// App Store screenshots: seven screens with the fictional people from `DemoData` (Debug builds only,
/// launched with `-demo.data YES`). Run by scripts/store_screenshots.sh on one simulator at a time;
/// the screenshots are attachments named 01-… to 07-…. Not part of CI.
final class StoreScreenshots: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
    }

    private func launch(_ arguments: [String]) {
        app = XCUIApplication()
        app.launchArguments = arguments + ["-appearance.background", "aegean"]
        app.launch()
    }

    private func shot(_ name: String) {
        sleep(2)   // let glass, thumbnails and scrolling settle
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func element(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func wait(_ id: String, timeout: TimeInterval = 20) {
        XCTAssertTrue(element(id).waitForExistence(timeout: timeout), "missing \(id)")
    }

    private func tap(_ id: String) {
        wait(id)
        element(id).tap()
    }

    /// Back to the chats list on iPhone. On iPad the list stays beside the page, so the next
    /// sidebar button simply opens its page in the detail pane.
    private func back() {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        let back = element("header.back")
        if back.exists, back.isHittable { back.tap() }
        sleep(1)
    }

    func testStoreScreens() throws {
        launch(["-demo.data", "YES"])
        wait("chats.qr", timeout: 60)   // the demo backup is sealed with Argon2 at launch
        wait("chat.Alex")
        // On iPad the list shares the screen with the detail pane: open the family group so the
        // shot shows a conversation beside the list, not "No chat selected".
        if UIDevice.current.userInterfaceIdiom == .pad {
            tap("chat.Οικογένεια")
            wait("chat.field")
        }
        shot("01-chats")

        tap("chat.Alex")
        wait("chat.field")
        shot("02-conversation")
        back()

        tap("chats.qr")
        wait("mycode.qr")
        shot("03-my-code")
        back()

        tap("chats.settings")
        wait("settings.backup.status")
        let status = element("settings.backup.status")
        var tries = 0
        while !status.isHittable && tries < 4 { app.swipeUp(); tries += 1 }
        XCTAssertTrue(status.label.contains("Backed up"), "backup status: \(status.label)")
        shot("04-settings-backup")

        // With a second device of the same person inside the app (TestPeer).
        app.terminate()
        launch(["-demo.data", "YES", "-uitest.peer", "YES", "-store.shots", "YES"])
        wait("chats.qr", timeout: 60)
        tap("chats.settings")
        tap("settings.devices")
        tap("devices.link")
        tap("peer.code")
        tap("linkdevice.approve")
        wait("linkdevice.done", timeout: 40)
        tap("linkdevice.finish")
        wait("devices.unlink")
        shot("06-linked-devices")
        app.terminate()

        launch(["-demo.data", "YES"])
        wait("chats.qr", timeout: 60)
        tap("chats.settings")
        tap("settings.profiles")
        tap("profiles.add")
        tap("onboarding.name")
        element("onboarding.name").typeText("Eleni at work")
        tap("onboarding.create")
        wait("chats.profile")
        tap("chats.settings")
        tap("settings.profiles")
        wait("profiles.notice")
        shot("07-profiles")

        app.terminate()
        launch(["-demo.data", "YES"])
        wait("chats.qr", timeout: 60)
        // As after deleting and installing the app again: the key is still in the Keychain.
        app.terminate()
        launch(["-uitest.reinstall", "YES"])
        wait("welcome.title")
        shot("05-welcome-back")
    }
}
