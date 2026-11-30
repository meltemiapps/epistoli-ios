import XCTest

/// Settings › Backup › Erase key from this device, then restore from onboarding; then a simulated
/// reinstall (the Keychain kept, the container wiped) and Welcome back › Restore from iCloud
/// backup. Self-contained on one simulator, on the loopback transport: run it with
/// `TRANSPORT_KIND=loopback` (see docs/CLOUDKIT.md, "Device test plan", steps 18–23). Not part of CI.
final class EraseRestoreDemo: XCTestCase {
    private var app: XCUIApplication!
    private var root: URL!

    override func setUpWithError() throws {
        continueAfterFailure = false
        root = FileManager.default.temporaryDirectory.appendingPathComponent("erase-restore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func launch(_ flag: String) {
        app = XCUIApplication()
        app.launchArguments += ["-loopback.root", root.path, "-\(flag)", "YES"]
        app.launch()
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func element(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func scrollTo(_ id: String, timeout: TimeInterval = 10) {
        let e = element(id)
        XCTAssertTrue(e.waitForExistence(timeout: timeout), "missing \(id)")
        var tries = 0
        while !e.isHittable && tries < 6 { app.swipeUp(); tries += 1 }
    }

    private func tap(_ id: String, timeout: TimeInterval = 10) {
        scrollTo(id, timeout: timeout)
        element(id).tap()
    }

    private func type(_ text: String, into id: String) {
        tap(id)
        element(id).typeText(text)
    }

    private func waitForText(_ text: String, timeout: TimeInterval = 20) {
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
                        .waitForExistence(timeout: timeout), "never saw \"\(text)\"")
    }

    private func fingerprint() -> String {
        let e = element("fingerprint")
        XCTAssertTrue(e.waitForExistence(timeout: 10))
        return e.label
    }

    private func openSettings() {
        tap("chats.settings", timeout: 30)
        XCTAssertTrue(element("settings.backup.status").waitForExistence(timeout: 10))
    }

    private func restore(with passphrase: String) {
        type(passphrase, into: "restore.passphrase")
        tap("restore.go")
    }

    func testEraseThenRestore() throws {
        // A new key, backed up with the six suggested words.
        launch("uitest.reset")
        type("Maria", into: "onboarding.name")
        tap("onboarding.create")
        openSettings()
        let print = fingerprint()
        scrollTo("settings.backup.erase")
        XCTAssertFalse(element("settings.backup.erase").isEnabled, "erase must wait for an up-to-date backup")
        shot("erase-disabled-before-backup")
        tap("settings.backup.create")
        let passphrase = element("backup.words").label
        XCTAssertEqual(passphrase.split(separator: " ").count, 6)
        scrollTo("backup.wroteItDown")
        let toggle = app.switches["backup.wroteItDown"].firstMatch
        let knob = toggle.switches.firstMatch
        (knob.exists ? knob : toggle).tap()
        tap("backup.save")
        // Check your words: typed again, in capitals (iOS autocapitalisation must not matter).
        XCTAssertTrue(element("backup.check").waitForExistence(timeout: 10))
        XCTAssertFalse(element("backup.done").exists, "backed up before the words were checked")
        element("backup.check").tap()
        element("backup.check").typeText(passphrase.uppercased())
        tap("backup.checkSave")
        XCTAssertTrue(element("backup.done").waitForExistence(timeout: 60))
        tap("header.back")
        waitForText("Backed up")

        // Erase: first confirmation, then typing ERASE.
        tap("settings.backup.erase")
        XCTAssertTrue(app.buttons["Continue"].firstMatch.waitForExistence(timeout: 5))
        shot("erase-first-confirmation")
        app.buttons["Continue"].firstMatch.tap()
        XCTAssertTrue(element("erase.go").waitForExistence(timeout: 10))
        XCTAssertFalse(element("erase.go").isEnabled)
        type("ERAS", into: "erase.field")
        XCTAssertFalse(element("erase.go").isEnabled, "only the whole word enables Erase")
        element("erase.field").typeText("E")
        XCTAssertTrue(element("erase.go").isEnabled)
        shot("erase-typed")
        tap("erase.go")

        // Back at onboarding, which offers the backup; a wrong passphrase is refused.
        XCTAssertTrue(element("restore.passphrase").waitForExistence(timeout: 30), "onboarding didn't offer the backup after erasing")
        shot("onboarding-after-erase")
        restore(with: "wrong horse battery staple")
        XCTAssertTrue(element("restore.error").waitForExistence(timeout: 60))
        element("restore.passphrase").tap()
        element("restore.passphrase").typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 40))
        restore(with: passphrase.capitalized.replacingOccurrences(of: " ", with: "  "))   // capitals and double spaces
        openSettings()
        XCTAssertEqual(fingerprint(), print, "the restore brought back a different key")
        scrollTo("settings.backup.status")
        waitForText("Backed up")
        XCTAssertFalse(element("settings.backup.status").label.contains("Out of date"))
        shot("settings-after-restore")

        // A reinstall: the key survives in the Keychain, so Welcome back shows its fingerprint.
        app.terminate()
        launch("uitest.reinstall")
        XCTAssertTrue(element("welcome.title").waitForExistence(timeout: 30), "no Welcome back after a reinstall")
        XCTAssertEqual(fingerprint(), print)
        XCTAssertTrue(element("welcome.useKey").exists)
        shot("welcome-back")
        tap("welcome.restore")
        restore(with: passphrase)
        openSettings()
        XCTAssertEqual(fingerprint(), print)
        scrollTo("settings.backup.status")
        waitForText("Backed up")
        shot("settings-after-welcome-back-restore")

        // Settings › Restore from backup… with the same key: no key-change warning, still up to date.
        tap("settings.backup.restore")
        restore(with: passphrase.replacingOccurrences(of: " ", with: "-"))   // hyphens between the words
        XCTAssertTrue(element("restore.done").waitForExistence(timeout: 60))
        XCTAssertFalse(element("restore.confirmKeyChange").exists)
        tap("restore.finish")
        scrollTo("settings.backup.status")
        waitForText("Backed up")
        shot("settings-after-settings-restore")
    }
}
