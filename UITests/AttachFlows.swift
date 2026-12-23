import XCTest

/// Attach flows from the attach sheet: Photos, Files and iCloud Drive, in a 1:1 chat and in a
/// group, with the fictional demo data (`-demo.data YES`, loopback transport, nothing leaves the
/// simulator). Before these run, `scripts/uitest_seed.sh <udid> <dir>` puts a HEIC photo in the
/// simulator's library and `epistoli-uitest.txt` in Files › On My iPhone.
///
/// Rows are tapped near their left edge, where a thumb lands on a full-width row, not on the
/// centred label: that's where build 6 ignored taps (bug A).
final class AttachFlows: XCTestCase {
    private var app: XCUIApplication!
    static let fileName = "epistoli-uitest"

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-demo.data", "YES"]
        app.launch()
        XCTAssertTrue(element("chats.qr").waitForExistence(timeout: 60), "chats list")
    }

    private func element(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func open(chat: String) {
        let row = element("chat.\(chat)")
        XCTAssertTrue(row.waitForExistence(timeout: 20), "chat row \(chat)")
        row.tap()
        XCTAssertTrue(element("chat.field").waitForExistence(timeout: 20), "chat \(chat) open")
    }

    private var sent: Int { app.descendants(matching: .any).matching(identifier: "attachment.mine").count }

    /// Opens the attach sheet and taps a row near its left edge.
    private func choose(_ source: String) {
        element("chat.attach").tap()
        let row = element("attach.\(source)")
        XCTAssertTrue(row.waitForExistence(timeout: 5), "attach sheet row \(source)")
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.5)).tap()
        let sheet = element("attach.sheet")
        let gone = NSPredicate(format: "exists == false")
        XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: gone, evaluatedWith: sheet)], timeout: 5), .completed,
                       "the attach sheet stayed after tapping \(source): the tap did nothing")
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func waitForSent(_ before: Int, _ what: String) {
        let more = NSPredicate { _, _ in self.sent > before }
        XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: more, evaluatedWith: nil)], timeout: 30), .completed,
                       "\(what) wasn't sent; error: \(element("chat.error").exists ? element("chat.error").label : "none")")
        XCTAssertFalse(element("chat.error").exists, "send error: \(element("chat.error").label)")
    }

    // MARK: Pickers

    private func pickPhoto() {
        // The system Photos picker runs out of process but its grid is reachable from the app.
        // Match its grid cells, not the chat's own photo bubbles behind it.
        let image = Self.pickerPhoto(in: app)
        XCTAssertTrue(image.waitForExistence(timeout: 20), "Photos picker grid")
        Self.press(image)
        let add = app.buttons["Add"]
        if add.waitForExistence(timeout: 2) { Self.press(add) }
    }

    /// System pickers are drawn by another process: XCTest sees their elements but calls them
    /// not hittable, so tap the middle of the element's frame instead.
    static func press(_ element: XCUIElement) {
        element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    static func pickerPhoto(in app: XCUIApplication) -> XCUIElement {
        let grid = app.images.matching(identifier: "PXGGridLayout-Info").firstMatch
        if grid.waitForExistence(timeout: 15) { return grid }
        return app.images.matching(NSPredicate(format: "label BEGINSWITH 'Photo,'")).firstMatch
    }

    private func pickFile() {
        // The Files picker opens where it was last; go to Browse › On My iPhone only if needed.
        let file = app.cells.matching(NSPredicate(format: "identifier BEGINSWITH %@", Self.fileName)).firstMatch
        if !file.waitForExistence(timeout: 8) {
            let browse = app.tabBars.buttons["Browse"]
            if browse.waitForExistence(timeout: 5) { Self.press(browse); sleep(1); Self.press(browse) }
            let onMyDevice = app.cells.matching(NSPredicate(format: "label BEGINSWITH 'On My'")).firstMatch
            if onMyDevice.waitForExistence(timeout: 10) { Self.press(onMyDevice) }
        }
        XCTAssertTrue(file.waitForExistence(timeout: 20), "\(Self.fileName) in the Files picker")
        // A tap while the list is still sliding in is ignored, so let it settle, and try once more.
        // In icon view the middle of the cell is the file's name, which doesn't take taps; its picture does.
        for _ in 0..<2 {
            sleep(2)
            guard file.exists else { return }
            file.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)).tap()
            let open = app.buttons["Open"]
            if open.waitForExistence(timeout: 2) { Self.press(open) }
            if file.waitForNonExistence(timeout: 4) { return }
        }
    }

    private func attachPhoto(in chat: String) {
        open(chat: chat)
        let before = sent
        choose("photos")
        pickPhoto()
        waitForSent(before, "photo")
        shot("\(chat)-photos-sent")
    }

    private func attachFiles(in chat: String) throws {
        // Files opens a file by its ID, which the system refuses on an external disk ("can't resolve
        // fid … Operation not permitted" in the simulator's log): the tap is taken, nothing happens.
        let home = ProcessInfo.processInfo.environment["SIMULATOR_SHARED_RESOURCES_DIRECTORY"] ?? ""
        try XCTSkipIf(home.hasPrefix("/Volumes/"), "Files can't hand over a file on a simulator kept on an external disk")
        open(chat: chat)
        for (source, what) in [("files", "file from Files"), ("iCloudDrive", "file from the iCloud Drive button")] {
            let before = sent
            choose(source)
            pickFile()
            waitForSent(before, what)
            shot("\(chat)-\(source)-sent")
        }
    }

    // MARK: Tests

    /// Bug A: a tap on a row away from its label must still choose that source.
    func test0_RowTapAnywhereChoosesSource() {
        open(chat: "Alex")
        for source in ["photos", "files", "iCloudDrive"] {
            choose(source)
            // Close whatever picker opened, then try the next row.
            let cancel = app.buttons["Cancel"].firstMatch
            if cancel.waitForExistence(timeout: 10) { cancel.tap() }
            sleep(1)
        }
    }

    func test1_PhotoInDirectChat() { attachPhoto(in: "Alex") }
    func test1_PhotoInGroup() { attachPhoto(in: "Οικογένεια") }

    func test2_FilesInDirectChat() throws { try attachFiles(in: "Alex") }
    func test2_FilesInGroup() throws { try attachFiles(in: "Οικογένεια") }

    /// The sheet's Cancel closes it without opening anything.
    func test3_CancelClosesSheet() {
        open(chat: "Alex")
        element("chat.attach").tap()
        XCTAssertTrue(element("attach.cancel").waitForExistence(timeout: 5))
        element("attach.cancel").coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.5)).tap()
        XCTAssertTrue(element("attach.sheet").waitForNonExistence(timeout: 5))
    }
}
