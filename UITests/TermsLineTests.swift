import XCTest

/// Bug C: "By continuing you agree to the Terms" (with "Terms" a link) on every first-run screen:
/// create key, "A backup of your key was found", and Welcome back.
final class TermsLineTests: XCTestCase {
    private var app: XCUIApplication!
    private var root: String!

    override func setUp() {
        continueAfterFailure = false
        // A loopback folder of this test's own (the simulator's apps can read the runner's temp folder).
        root = (NSTemporaryDirectory() as NSString).appendingPathComponent("terms-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(atPath: root) }

    private func launch(_ arguments: [String]) {
        app?.terminate()
        app = XCUIApplication()
        app.launchArguments = arguments + ["-loopback.root", root]
        app.launch()
    }

    private func element(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func expectTerms(_ id: String, on screen: String) {
        let terms = element(id)
        XCTAssertTrue(terms.waitForExistence(timeout: 30), "no Terms line on \(screen)")
        XCTAssertTrue(terms.label.contains("By continuing you agree to the Terms"), "\(screen): \(terms.label)")
        let link = terms.links["Terms"]
        // The link must belong to this line: either its child, or drawn inside its frame.
        let anyLink = app.links["Terms"].firstMatch
        let inLine = link.exists || (anyLink.exists && terms.frame.insetBy(dx: -2, dy: -2).contains(anyLink.frame))
        XCTAssertTrue(inLine, "\(screen): \"Terms\" in the Terms line isn't a link")
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "terms-\(screen)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testCreateKey() {
        launch(["-uitest.reset", "YES"])
        XCTAssertTrue(element("onboarding.create").waitForExistence(timeout: 30))
        expectTerms("onboarding.terms", on: "create-key")
    }

    func testBackupFound() {
        // The demo data seals a backup into the loopback folder; a reset phone then finds it.
        launch(["-demo.data", "YES"])
        XCTAssertTrue(element("chats.qr").waitForExistence(timeout: 60))
        launch(["-uitest.reset", "YES"])
        XCTAssertTrue(element("restore.go").waitForExistence(timeout: 30), "\"A backup of your key was found\" not shown")
        expectTerms("onboarding.terms", on: "backup-found")
    }

    func testWelcomeBack() {
        launch(["-demo.data", "YES"])
        XCTAssertTrue(element("chats.qr").waitForExistence(timeout: 60))
        launch(["-uitest.reinstall", "YES"])
        XCTAssertTrue(element("welcome.title").waitForExistence(timeout: 30))
        expectTerms("welcome.terms", on: "welcome-back")
    }
}
