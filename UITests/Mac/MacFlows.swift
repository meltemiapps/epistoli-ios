import XCTest

/// What only the Mac app has: the window with its sidebar, keyboard shortcuts, and drag and drop.
final class MacFlows: FlowCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        launch("demo.data")
        wait("chat.Alex", 60)
    }

    func testKeyboard() {
        app.typeKey("k", modifierFlags: .command)
        wait("mycode.qr")
        app.typeKey(",", modifierFlags: .command)
        wait("settings.devices")
        app.typeKey("n", modifierFlags: .command)
        wait("group.name")
        app.typeKey(.downArrow, modifierFlags: [.command, .option])
        wait("chat.field")
        XCTAssertTrue(element("chat.Alex").exists, "the list stays beside the chat")
        // Return sends.
        press(element("chat.field"))
        element("chat.field").typeText("Sent with Return\r")
        waitFor("sent") { self.app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'bubble.mine' AND (value CONTAINS 'Sent with Return' OR label CONTAINS 'Sent with Return')")).count > 0 }
        app.typeKey("[", modifierFlags: .command)
        waitFor("back") { !self.element("chat.field").exists }
    }

    func testDragAFileIntoAChat() {
        press(element("chat.Alex"))
        let photo = element("attachment.theirs")
        XCTAssertTrue(photo.waitForExistence(timeout: 20))
        let before = app.descendants(matching: .any).matching(identifier: "attachment.mine").count
        photo.click(forDuration: 1, thenDragTo: element("chat.field"), withVelocity: .slow, thenHoldForDuration: 1)
        waitFor("the dropped photo is sent") { self.app.descendants(matching: .any).matching(identifier: "attachment.mine").count > before }
        XCTAssertFalse(element("chat.error").exists)
    }

    func testAttachPanel() {
        press(element("chat.Alex"))
        wait("chat.field")
        app.typeKey("o", modifierFlags: .command)
        waitFor("the open panel") { self.app.dialogs.count + self.app.sheets.count > 0 || self.app.buttons["Cancel"].exists }
        app.typeKey(.escape, modifierFlags: [])
    }
}
