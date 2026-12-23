import XCTest

/// Linked devices and profiles, with a second device inside the app (`TestPeer`).
final class LinkAndProfileFlows: FlowCase {
    private func openLinkedDevices() {
        wait("chats.qr", 60)
        tap("chats.settings")
        tap("settings.devices")
        wait("devices.link")
    }

    private func linkTestDevice() {
        tap("devices.link")
        tap("peer.code")
        wait("linkdevice.approve")
        waitFor("the new device shows digits") { self.digits("peer.digits").count == 6 }
        XCTAssertEqual(digits("link.digits"), digits("peer.digits"), "both devices show the same number")
    }

    /// This device is the phone: link another, use the same code again, then unlink it.
    func testLinkingAnotherDevice() {
        launch("demo.data", "uitest.peer")
        openLinkedDevices()
        XCTAssertTrue(element("devices.none").exists)
        linkTestDevice()
        shot("link-approve")
        tap("linkdevice.approve")
        wait("linkdevice.done", 40)
        waitFor("the new device has everything") { self.text("peer.status").contains("linked: 5 contacts, 4 chats") }
        tap("linkdevice.finish")
        waitFor("two devices listed") { self.app.descendants(matching: .any).matching(identifier: "devices.unlink").count == 1 }
        shot("linked-devices")
        tap("devices.unlink")
        tap("devices.confirmUnlink")
        waitFor("unlinked") { self.text("devices.message").contains("is unlinked") }
        XCTAssertFalse(element("devices.unlink").exists)
    }

    /// The person says the numbers differ: nothing is sent.
    func testDigitsThatDontMatch() {
        launch("demo.data", "uitest.peer")
        openLinkedDevices()
        linkTestDevice()
        tap("linkdevice.refuse")
        XCTAssertTrue(text("linkdevice.error").contains("Nothing was sent"))
        waitFor("the new device stops") { self.text("peer.status").contains("stopped: interrupted") }
    }

    func testACodeThatIsntALinkingCode() {
        launch("demo.data")
        openLinkedDevices()
        tap("devices.link")
        type("HELLO", into: "linkdevice.field")
        tap("linkdevice.check")
        XCTAssertTrue(text("linkdevice.error").contains("isn't a linking code"))
    }

    /// A lost device: everything is unlinked and the key changes.
    func testChangingTheKey() {
        launch("demo.data", "uitest.peer")
        openLinkedDevices()
        linkTestDevice()
        tap("linkdevice.approve")
        wait("linkdevice.done", 40)
        tap("linkdevice.finish")
        tap("devices.changeKey")
        tap("devices.confirmChangeKey")
        waitFor("key changed") { self.text("devices.message").contains("Your key has changed") }
        shot("key-changed")
    }

    /// This device is the new one: link it, get a message written on the phone, then be unlinked.
    func testBeingLinkedFromTheFirstScreen() {
        launch("uitest.reset", "uitest.peer")
        wait("onboarding.create", 60)
        wait("onboarding.link")
        wait("onboarding.restore")
        shot("first-screen")
        tap("onboarding.link")
        wait("link.qr")
        shot("link-qr")
        tap("peer.scan")
        wait("link.digits", 40)
        waitFor("the phone shows digits") { self.digits("peer.digits").count == 6 }
        XCTAssertEqual(digits("link.digits"), digits("peer.digits"))
        shot("link-digits")
        tap("peer.approve")
        wait("chat.Alex", 60)
        wait("chat.Οικογένεια")
        // Both ways, on the chat the test phone writes in.
        let before = Int(text("peer.counts").prefix { $0.isNumber }) ?? 0
        tap("peer.write")
        waitFor("the phone's message arrives") {
            self.app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Written on the other device'")).count > 0
        }
        tap("chat.Alex")
        type("Written here", into: "chat.field")
        tap("chat.send")
        backToList()
        waitFor("the phone gets ours") { (Int(self.text("peer.counts").prefix { $0.isNumber }) ?? 0) >= before + 2 }
        tap("peer.unlink")
        wait("onboarding.unlinked", 40)
        XCTAssertFalse(element("chat.Alex").exists)
    }

    func testRestoreWithoutABackup() {
        launch("uitest.reset")
        wait("onboarding.restore", 60)
        tap("onboarding.restore")
        wait("onboarding.noBackup")
    }

    func testProfiles() {
        launch("demo.data")
        wait("chats.qr", 60)
        XCTAssertFalse(element("chats.profile").exists, "no switcher with one profile")
        tap("chats.settings")
        tap("settings.profiles")
        wait("profiles.notice")
        shot("profiles")
        // Changed their mind.
        tap("profiles.add")
        wait("onboarding.newProfile", 30)
        wait("profiles.notice")
        tap("onboarding.cancel")
        wait("chat.Alex", 30)
        // A second profile.
        tap("chats.settings")
        tap("settings.profiles")
        tap("profiles.add")
        wait("onboarding.newProfile", 30)
        type("Work", into: "onboarding.name")
        tap("onboarding.create")
        wait("chats.profile", 30)
        XCTAssertFalse(element("chat.Alex").exists, "the new profile has no chats")
        XCTAssertTrue(text("chats.profile").contains("Work"))
        shot("second-profile")
        // Back to the first with the switcher.
        tap("chats.profile")
        wait("switcher.Eleni")
        press(element("switcher.Eleni"))
        wait("chat.Alex", 30)
        shot("switcher")
    }

    /// The family group has one unread message; opening it reads it.
    func testUnreadMark() {
        launch("demo.data")
        wait("chat.Οικογένεια", 60)
        XCTAssertTrue(text("chat.Οικογένεια").contains("1 unread"))
        tap("chat.Οικογένεια")
        wait("chat.field")
        backToList()
        waitFor("read") { !self.text("chat.Οικογένεια").contains("unread") }
    }
}
