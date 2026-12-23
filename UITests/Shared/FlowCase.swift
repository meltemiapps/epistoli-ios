import XCTest

/// Helpers for UI tests that run on iPhone, iPad and Mac alike, on the loopback transport.
class FlowCase: XCTestCase {
    var app: XCUIApplication!
    private var root: URL!

    override func setUpWithError() throws {
        continueAfterFailure = false
        root = FileManager.default.temporaryDirectory.appendingPathComponent("flows-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        app?.terminate()
        try? FileManager.default.removeItem(at: root)
    }

    /// `-<flag> YES` for each flag. The Mac app is sandboxed, so there it keeps its own folder.
    func launch(_ flags: String...) {
        app = XCUIApplication()
        app.launchArguments = flags.flatMap { ["-" + $0, "YES"] } + ["-appearance.background", "aegean"]
        #if os(iOS)
        app.launchArguments += ["-loopback.root", root.path]
        #endif
        app.launch()
    }

    func element(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    func press(_ e: XCUIElement) {
        #if os(macOS)
        e.click()
        #else
        e.tap()
        #endif
    }

    func wait(_ id: String, _ timeout: TimeInterval = 20, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element(id).waitForExistence(timeout: timeout), "missing \(id)", file: file, line: line)
    }

    func scrollTo(_ id: String, file: StaticString = #filePath, line: UInt = #line) {
        wait(id, file: file, line: line)
        let e = element(id)
        for _ in 0..<8 where !e.isHittable {
            #if os(macOS)
            app.scrollViews.allElementsBoundByIndex.last?.scroll(byDeltaX: 0, deltaY: -160)
            #else
            app.swipeUp(velocity: .slow)
            #endif
        }
    }

    func tap(_ id: String, file: StaticString = #filePath, line: UInt = #line) {
        scrollTo(id, file: file, line: line)
        press(element(id))
    }

    func type(_ text: String, into id: String) {
        tap(id)
        element(id).typeText(text)
    }

    /// The words of an element, whichever way the platform reports them.
    func text(_ id: String) -> String {
        let e = element(id)
        guard e.waitForExistence(timeout: 20) else { return "" }
        return e.label.isEmpty ? (e.value as? String ?? "") : e.label + " " + (e.value as? String ?? "")
    }

    func digits(_ id: String) -> String { String(text(id).filter(\.isNumber).prefix(6)) }

    func waitFor(_ what: String, _ timeout: TimeInterval = 30, file: StaticString = #filePath, line: UInt = #line, _ condition: @escaping () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end { if condition() { return }; usleep(300_000) }
        XCTFail("never happened: \(what)", file: file, line: line)
    }

    /// Back to the chats list where the list isn't beside the page.
    func backToList() {
        #if os(iOS)
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        for _ in 0..<5 {
            let back = element("header.back")
            guard back.exists else { return }
            for _ in 0..<4 where !back.isHittable { app.swipeDown() }
            back.tap()
            usleep(700_000)
        }
        #endif
    }

    func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
