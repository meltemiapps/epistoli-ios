import XCTest

/// The upgrade from 1.0.0 on a real install. The same file runs twice (scripts/upgrade_test.sh):
/// built with the 1.0.0 sources it starts with the demo data and records what the app shows; built
/// with this version, which installs over the first, the app must show the same without any flag.
final class UpgradeCheck: XCTestCase {
    func testWhatTheAppShows() throws {
        continueAfterFailure = false
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["UPGRADE_RECORD"] else { throw XCTSkip("run by scripts/upgrade_test.sh") }
        let app = XCUIApplication()
        if environment["UPGRADE_SEED"] == "YES" { app.launchArguments = ["-demo.data", "YES"] }
        app.launch()
        func element(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

        XCTAssertTrue(element("chats.qr").waitForExistence(timeout: 60), "no chats list: the key or database wasn't found")
        let rows = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'chat.'"))
        var seen = Set<String>()
        for i in 0..<rows.count { seen.insert(rows.element(boundBy: i).identifier) }
        element("chat.Alex").tap()
        XCTAssertTrue(element("chat.field").waitForExistence(timeout: 20))
        let bubbles = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'bubble.' OR identifier BEGINSWITH 'attachment.'")).count
        element("header.back").tap()
        element("chats.settings").tap()
        let fingerprint = element("fingerprint")
        XCTAssertTrue(fingerprint.waitForExistence(timeout: 20))
        let record = (seen.sorted() + ["\(bubbles) in Alex's chat", fingerprint.label]).joined(separator: "\n")
        if environment["UPGRADE_SEED"] == "YES" {
            try record.write(toFile: path, atomically: true, encoding: .utf8)
        } else {
            XCTAssertEqual(record, try String(contentsOfFile: path, encoding: .utf8))
        }
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.lifetime = .keepAlways
        add(shot)
    }
}
