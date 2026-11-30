import XCTest

/// Checkpoint F: key backup, restore on a reset phone, block and report (scripts/checkpoint_f.sh
/// runs these after ChatDemo's onboarding and contact steps). Not part of CI.
///
/// Inputs (xcodebuild passes TEST_RUNNER_<NAME> as <NAME>):
///   LOOPBACK_ROOT  the folder both simulators share (the backup is kept there on simulators)
///   BG             background preset
///   PEER           the other person's name
///   PASSPHRASE     the backup passphrase (restore steps)
///   TEXT / EXPECT  a message to send / to wait for
///   TAG            screenshot name prefix
/// Outputs go to the simulator's pasteboard: the passphrase after f1, fingerprints after f1 and f3.
final class BackupDemo: XCTestCase {
    private var app: XCUIApplication!
    private var env: [String: String] { ProcessInfo.processInfo.environment }
    private var tag: String { env["TAG"] ?? "step" }
    private var count = 0

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        if let root = env["LOOPBACK_ROOT"] { app.launchArguments += ["-loopback.root", root] }
        if let bg = env["BG"] { app.launchArguments += ["-appearance.background", bg] }
        app.launch()
    }

    private func shot(_ name: String) {
        count += 1
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = String(format: "%@-%02d-%@", tag, count, name)
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func element(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func tap(_ id: String, timeout: TimeInterval = 10) {
        let e = element(id)
        XCTAssertTrue(e.waitForExistence(timeout: timeout), "missing \(id)")
        if !e.isHittable { app.swipeUp() }
        e.tap()
    }

    private func scrollTo(_ id: String) {
        let e = element(id)
        XCTAssertTrue(e.waitForExistence(timeout: 10), "missing \(id)")
        var tries = 0
        while !e.isHittable && tries < 6 { app.swipeUp(); tries += 1 }
    }

    private func waitForText(_ text: String, timeout: TimeInterval = 60) {
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
                        .waitForExistence(timeout: timeout), "never saw \"\(text)\"")
    }

    private func fingerprint() -> String {
        let e = element("fingerprint")
        XCTAssertTrue(e.waitForExistence(timeout: 10))
        return e.label
    }

    private func openSettings() {
        tap("chats.settings", timeout: 15)
        XCTAssertTrue(element("settings.backup.status").waitForExistence(timeout: 10))
    }

    // MARK: Steps

    /// Settings: not backed up; back up with the six suggested words.
    func testF1_BackUp() throws {
        openSettings()
        scrollTo("settings.backup.status")
        shot("settings-not-backed-up")
        let print = fingerprint()
        tap("settings.backup.create")
        let words = element("backup.words")
        XCTAssertTrue(words.waitForExistence(timeout: 10))
        let passphrase = words.label
        XCTAssertEqual(passphrase.split(separator: " ").count, 6)
        shot("choose-words")
        app.buttons["My own"].firstMatch.tap()
        XCTAssertTrue(element("backup.own").waitForExistence(timeout: 5))
        shot("choose-own")
        app.buttons["Suggested words"].firstMatch.tap()
        XCTAssertEqual(element("backup.words").label, passphrase)
        scrollTo("backup.wroteItDown")
        let toggle = app.switches["backup.wroteItDown"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        let knob = toggle.switches.firstMatch
        (knob.exists ? knob : toggle).tap()
        XCTAssertTrue(element("backup.save").isEnabled, "the toggle didn't switch on")
        shot("warning-ticked")
        tap("backup.save")
        // Check your words: typed again, in capitals (iOS autocapitalisation must not matter).
        XCTAssertTrue(element("backup.check").waitForExistence(timeout: 10))
        XCTAssertFalse(element("backup.done").exists, "backed up before the words were checked")
        element("backup.check").tap()
        element("backup.check").typeText(passphrase.uppercased())
        shot("check-your-words")
        tap("backup.checkSave")
        XCTAssertTrue(element("backup.done").waitForExistence(timeout: 60))
        shot("backed-up")
        tap("header.back")
        scrollTo("settings.backup.status")
        waitForText("Backed up")
        shot("settings-backed-up")
        UIPasteboard.general.string = "\(passphrase)\n\(print)"
    }

    /// A reset phone: onboarding finds the backup; a wrong passphrase is refused; the right one
    /// restores the same key and contacts.
    func testF2_Restore() throws {
        let field = element("restore.passphrase")
        XCTAssertTrue(field.waitForExistence(timeout: 30), "onboarding didn't offer the backup")
        shot("restore-offered")
        field.tap()
        field.typeText("wrong horse battery staple")
        tap("restore.go")
        XCTAssertTrue(element("restore.error").waitForExistence(timeout: 60))
        shot("wrong-passphrase")
        field.tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 40))
        field.typeText(try XCTUnwrap(env["PASSPHRASE"]))
        tap("restore.go")
        XCTAssertTrue(element("chats.settings").waitForExistence(timeout: 60), "restore didn't finish")
        sleep(1)
        shot("restored-list")
    }

    /// After the restore: same fingerprint in Settings, and the backup is up to date.
    func testF3_SameKey() throws {
        openSettings()
        let print = fingerprint()
        scrollTo("settings.backup.status")
        shot("settings-after-restore")
        UIPasteboard.general.string = print
    }

    /// The peer's phone: the restored contact's chat has no key-change banner; a new message arrives.
    func testF4_NoKeyChange() throws {
        let peer = try XCTUnwrap(env["PEER"])
        tap("chat.\(peer)", timeout: 15)
        XCTAssertTrue(element("chat.field").waitForExistence(timeout: 10))
        if let expect = env["EXPECT"] { waitForText(expect) }
        XCTAssertFalse(element("banner.keychange").exists, "key-change banner after a restore")
        if let text = env["TEXT"] {
            let field = element("chat.field")
            field.tap()
            field.typeText(text)
            tap("chat.send")
            waitForText(text, timeout: 10)
            app.swipeDown()
        }
        shot("chat-no-banner")
    }

    /// Block from the contact page, then the chat menu and Report.
    func testF5_BlockAndReport() throws {
        let peer = try XCTUnwrap(env["PEER"])
        tap("chat.\(peer)", timeout: 15)
        tap("chat.menu")
        sleep(1)
        shot("chat-menu")
        app.buttons["View \(peer)"].firstMatch.tap()
        scrollTo("contact.block")
        shot("contact-page")
        tap("contact.block")
        tap("contact.confirmBlock", timeout: 5)
        XCTAssertTrue(element("contact.blockedNote").waitForExistence(timeout: 5))
        app.swipeDown()
        shot("contact-blocked")
        scrollTo("contact.report")
        tap("contact.report")
        XCTAssertTrue(element("report.write").waitForExistence(timeout: 5))
        shot("report-sheet")
        tap("report.includeMessages")
        sleep(1)
        shot("report-include-messages")
        app.buttons["Cancel"].firstMatch.tap()
        tap("header.back")
        XCTAssertTrue(element("chat.blocked").waitForExistence(timeout: 10))
        shot("chat-blocked")
    }

    /// The blocked person's message never arrives.
    func testF6_BlockedStaysQuiet() throws {
        let peer = try XCTUnwrap(env["PEER"])
        tap("chat.\(peer)", timeout: 15)
        XCTAssertTrue(element("chat.blocked").waitForExistence(timeout: 10))
        sleep(8)   // several receive passes
        let blocked = try XCTUnwrap(env["EXPECT"])
        XCTAssertFalse(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", blocked)).firstMatch.exists,
                       "a blocked contact's message was shown")
        shot("blocked-nothing-arrived")
    }
}
