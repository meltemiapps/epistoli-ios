#if os(macOS)
import AppKit
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import Epistoli

/// A real window of the Mac app, found and pressed through its accessibility tree from inside the
/// app. Unlike an XCUITest (UITests/Mac) this needs no "automation mode", which macOS only turns on
/// with the person's password. Everything runs on the loopback folder in the app's own container.
@MainActor
final class MacWindow {
    let window: NSWindow

    /// A new window with its own fresh state. `flags` are launch arguments, as the UI tests pass them.
    init(_ flags: String...) throws {
        // Closed only once the new one is there: the app quits with its last window.
        let old = NSApp.windows.filter { $0.canBecomeMain && $0.contentView != nil }
        defer { old.forEach { $0.close() } }
        UserDefaults.standard.setVolatileDomain(Dictionary(uniqueKeysWithValues: flags.map { ($0, "YES") } + [("appearance.background", "aegean")]),
                                                forName: UserDefaults.argumentDomain)
        window = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 1100, height: 820),
                          styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: RootView().environment(ProfileManager.live()).environment(\.scenePhase, .active))
        show()
    }

    /// The window the app opened itself, with its menus.
    init(app: Void) throws {
        window = try #require(NSApp.windows.first { $0.canBecomeMain && $0.contentView != nil })
        show()
    }

    private func show() {
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    func close() {
        if let sheet = window.attachedSheet { window.endSheet(sheet) }
    }

    // MARK: Finding

    private func get(_ o: NSObject, _ name: String) -> Any? {
        let selector = Selector((name))
        return o.responds(to: selector) ? o.perform(selector)?.takeUnretainedValue() : nil
    }

    func elements() -> [NSObject] {
        var found: [NSObject] = [], queue: [Any] = [window.attachedSheet, window].compactMap { $0 }, seen = Set<ObjectIdentifier>()
        while !queue.isEmpty, found.count < 6000 {
            guard let next = queue.removeFirst() as? NSObject, seen.insert(ObjectIdentifier(next)).inserted else { continue }
            found.append(next)
            queue += get(next, "accessibilityChildren") as? [Any] ?? []
        }
        return found
    }

    func id(_ o: NSObject) -> String { get(o, "accessibilityIdentifier") as? String ?? "" }
    func words(_ o: NSObject) -> String {
        [get(o, "accessibilityLabel"), get(o, "accessibilityTitle"), get(o, "accessibilityValue")].compactMap { $0 as? String }.joined(separator: " ")
    }
    func all(_ id: String) -> [NSObject] { elements().filter { self.id($0) == id } }
    func has(_ id: String) -> Bool { !all(id).isEmpty }
    func text(_ id: String) -> String { all(id).map(words).joined(separator: " ") }
    func shows(_ text: String) -> Bool { elements().contains { words($0).contains(text) } }
    func digits(_ id: String) -> String { String(text(id).filter(\.isNumber).prefix(6)) }

    func until(_ what: String, _ seconds: Double = 30, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(150))
        }
        let seen = elements().map { id($0) + "=" + words($0) }.filter { $0 != "=" }.joined(separator: " | ")
        try #require(Bool(false), "never happened: \(what). On screen: \(seen.prefix(1800))", sourceLocation: sourceLocation)
    }

    // MARK: Acting

    func press(_ id: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await until("\(id) is there", sourceLocation: sourceLocation) { has(id) }
        let target = try #require(all(id).first { $0.responds(to: Selector(("accessibilityPerformPress"))) }, sourceLocation: sourceLocation)
        _ = target.perform(Selector(("accessibilityPerformPress")))
        try await Task.sleep(for: .milliseconds(500))
    }

    /// A button in a confirmation: dialogs are sheets here, and don't keep identifiers.
    func confirm(_ title: String) async throws {
        try await until("the \(title) button") { window.attachedSheet != nil && button(title) != nil }
        button(title)?.performClick(nil)
        try await Task.sleep(for: .milliseconds(500))
    }

    private func button(_ title: String) -> NSButton? {
        func find(_ view: NSView) -> NSButton? { (view as? NSButton).flatMap { $0.title == title ? $0 : nil } ?? view.subviews.lazy.compactMap(find).first }
        return window.attachedSheet?.contentView.flatMap(find)
    }

    /// Types with the field editor, as the keyboard does. `\r` is the Return key.
    func type(_ text: String, into id: String) async throws {
        try await until("\(id) is there") { has(id) }
        let fields: [NSView] = all(id).compactMap { ($0 as? NSView) ?? ($0 as? NSCell)?.controlView }
        let field = try #require(fields.first)
        #expect(window.makeFirstResponder(field))
        try await Task.sleep(for: .milliseconds(200))
        let editor = try #require(window.firstResponder as? NSTextView)
        editor.insertText(text.replacingOccurrences(of: "\r", with: ""), replacementRange: editor.selectedRange())
        try await Task.sleep(for: .milliseconds(300))
        if text.hasSuffix("\r") { editor.insertNewline(nil) }
    }

    /// A menu shortcut, through the app's real menu bar.
    func shortcut(_ key: String, _ flags: NSEvent.ModifierFlags) async throws {
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key,
                                                  isARepeat: false, keyCode: 0))
        #expect(NSApp.mainMenu?.performKeyEquivalent(with: event) == true, "no menu item took \(key)")
        try await Task.sleep(for: .milliseconds(700))
    }
}

@MainActor @Suite(.serialized, .enabled(if: !DemoData.isRequested)) struct MacWindowTests {
    private func openLinkedDevices(_ w: MacWindow) async throws {
        try await w.press("chats.settings")
        try await w.press("settings.devices")
        try await w.until("linked devices") { w.has("devices.link") }
    }

    private func linkTestDevice(_ w: MacWindow) async throws {
        try await w.press("devices.link")
        try await w.press("peer.code")
        try await w.until("both show digits") { w.digits("link.digits").count == 6 && w.digits("peer.digits").count == 6 }
        #expect(w.digits("link.digits") == w.digits("peer.digits"))
    }

    @Test func linkingAnotherDevice() async throws {
        let w = try MacWindow("demo.data", "uitest.peer"); defer { w.close() }
        try await openLinkedDevices(w)
        try await linkTestDevice(w)
        try await w.press("linkdevice.approve")
        try await w.until("the new device has everything", 40) { w.text("peer.status").contains("linked: 5 contacts, 4 chats") }
        try await w.press("linkdevice.finish")
        try await w.press("devices.unlink")
        try await w.confirm("Unlink")
        try await w.until("unlinked") { w.text("devices.message").contains("is unlinked") && !w.has("devices.unlink") }
    }

    @Test func digitsThatDontMatch() async throws {
        let w = try MacWindow("demo.data", "uitest.peer"); defer { w.close() }
        try await openLinkedDevices(w)
        try await linkTestDevice(w)
        try await w.press("linkdevice.refuse")
        try await w.until("nothing was sent") { w.text("linkdevice.error").contains("Nothing was sent") }
        try await w.until("the new device stops") { w.text("peer.status").contains("stopped: interrupted") }
    }

    @Test func changingTheKey() async throws {
        let w = try MacWindow("demo.data", "uitest.peer"); defer { w.close() }
        try await openLinkedDevices(w)
        try await linkTestDevice(w)
        try await w.press("linkdevice.approve")
        try await w.press("linkdevice.finish")
        try await w.press("devices.changeKey")
        try await w.confirm("Unlink all and change my key")
        try await w.until("key changed") { w.text("devices.message").contains("Your key has changed") }
    }

    /// The usual case: this Mac is new, the phone has everything.
    @Test func beingLinkedFromTheFirstScreen() async throws {
        let w = try MacWindow("uitest.reset", "uitest.peer"); defer { w.close() }
        try await w.until("three choices") { w.has("onboarding.create") && w.has("onboarding.link") && w.has("onboarding.restore") }
        try await w.press("onboarding.link")
        try await w.until("a QR code") { w.has("link.qr") }
        try await w.press("peer.scan")
        try await w.until("both show digits", 40) { w.digits("link.digits").count == 6 && w.digits("peer.digits").count == 6 }
        #expect(w.digits("link.digits") == w.digits("peer.digits"))
        try await w.press("peer.approve")
        try await w.until("the chats are here (\(w.text("peer.status")) / \(w.text("link.error")))", 60) { w.has("chat.Alex") && w.has("chat.Οικογένεια") }
        try await w.press("peer.write")
        try await w.until("the phone's message") { w.shows("Written on the other device") }
        let before = Int(w.text("peer.counts").prefix { $0.isNumber }) ?? 0
        try await w.press("chat.Alex")
        try await w.type("Written on the Mac\r", into: "chat.field")
        try await w.until("the phone gets ours") { (Int(w.text("peer.counts").prefix { $0.isNumber }) ?? 0) > before }
        try await w.press("peer.unlink")
        try await w.until("this Mac is unlinked and empty", 40) { w.has("onboarding.unlinked") && !w.has("chat.Alex") }
    }

    @Test func profiles() async throws {
        let w = try MacWindow("demo.data"); defer { w.close() }
        try await w.press("chats.settings")
        #expect(!w.has("chats.profile"))
        try await w.press("settings.profiles")
        try await w.until("the shared Apple ID notice") { w.has("profiles.notice") }
        try await w.press("profiles.add")
        try await w.until("new profile") { w.has("onboarding.newProfile") && w.has("profiles.notice") }
        try await w.press("onboarding.cancel")
        try await w.until("back") { w.has("chat.Alex") }
        try await w.press("chats.settings")
        try await w.press("settings.profiles")
        try await w.press("profiles.add")
        try await w.type("Work", into: "onboarding.name")
        try await w.press("onboarding.create")
        try await w.until("the second profile, empty") { w.text("chats.profile").contains("Work") && !w.has("chat.Alex") }
    }

    @Test func unreadMarkAndDroppingAFile() async throws {
        let w = try MacWindow("demo.data"); defer { w.close() }
        try await w.until("unread") { w.text("chat.Οικογένεια").contains("1 unread") }
        try await w.press("chat.Οικογένεια")
        try await w.until("read") { !w.text("chat.Οικογένεια").contains("unread") }

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("boat list.txt")
        try Data("ropes, fenders".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let before = w.all("attachment.mine").count
        let drag = try DraggedFile(file, over: w.window)
        let view = try #require(w.window.contentView)
        var target: NSView?
        func search(_ v: NSView) { if target == nil, !v.registeredDraggedTypes.isEmpty, v.draggingEntered(drag) != [] { target = v }; v.subviews.forEach(search) }
        search(view)
        let destination = try #require(target, "nothing accepts the file")
        #expect(destination.draggingUpdated(drag) != [])
        #expect(destination.prepareForDragOperation(drag) && destination.performDragOperation(drag))
        destination.concludeDragOperation(drag)
        try await w.until("the dropped file is sent") { w.all("attachment.mine").count > before && w.shows("boat list") }
        #expect(!w.has("chat.error"))
    }
}

/// The app's own window and menu bar: scheme EpistoliMacMenus launches it with `-demo.data YES`.
@MainActor @Suite(.serialized, .enabled(if: DemoData.isRequested)) struct MacMenuTests {
    @Test func keyboard() async throws {
        let w = try MacWindow(app: ())
        try await w.until("chats") { w.has("chat.Alex") }
        // Glass takes light or dark from here, whatever the Mac's own setting is.
        #expect(w.window.effectiveAppearance.name == .darkAqua)
        try await w.shortcut("k", .command)
        try await w.until("my code") { w.has("mycode.qr") }
        try await w.shortcut(",", .command)
        try await w.until("settings") { w.has("settings.devices") }
        try await w.shortcut("n", .command)
        try await w.until("new group") { w.has("group.name") }
        let down = String(UnicodeScalar(NSDownArrowFunctionKey)!)
        try await w.shortcut(down, [.command, .option, .function, .numericPad])
        try await w.until("a chat, with the list beside it") { w.has("chat.field") && w.has("chat.Alex") }
        try await w.type("Sent with Return\r", into: "chat.field")
        try await w.until("sent") { w.all("bubble.mine").contains { w.words($0).contains("Sent with Return") } }
        nonisolated(unsafe) var asked = false
        let watch = NotificationCenter.default.addObserver(forName: ChatView.attachRequested, object: nil, queue: nil) { _ in asked = true }
        defer { NotificationCenter.default.removeObserver(watch) }
        try await w.shortcut("o", .command)
        #expect(asked)
        try await w.until("the open panel") { w.window.attachedSheet is NSOpenPanel || NSApp.windows.contains { $0 is NSOpenPanel && $0.isVisible } }
        NSApp.windows.compactMap { $0 as? NSOpenPanel }.forEach { $0.cancel(nil) }
        try await w.until("the panel is gone") { w.window.attachedSheet == nil }
        try await w.shortcut("[", .command)
        try await w.until("back") { !w.has("chat.field") }
    }
}

/// App Store screenshots of the Mac app (scripts/mac_screenshots.sh): 1440 × 900, taken by the app
/// of its own window, with the fictional demo data.
@MainActor @Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["MAC_SCREENSHOTS"] != nil)) struct MacStoreScreenshots {
    private func shot(_ w: MacWindow, _ name: String) async throws {
        try await Task.sleep(for: .seconds(2))
        typealias Capture = @convention(c) (CGRect, UInt32, CGWindowID, UInt32) -> Unmanaged<CGImage>?
        let symbol = try #require(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage"))
        // This window only (8), without its shadow (1), at the best resolution (8).
        let image = try #require(unsafeBitCast(symbol, to: Capture.self)(.null, 8, CGWindowID(w.window.windowNumber), 1 | 8)).takeRetainedValue()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("mac-screenshots", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let png = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        try png.write(to: folder.appendingPathComponent(name + ".png"))
        print("MACSHOT", folder.appendingPathComponent(name + ".png").path, image.width, image.height)
    }

    private func open(_ flags: String...) throws -> MacWindow {
        let w = try flags.count == 1 ? MacWindow(flags[0]) : MacWindow(flags[0], flags[1], "store.shots")
        w.window.titlebarAppearsTransparent = true
        w.window.titleVisibility = .hidden
        w.window.setContentSize(CGSize(width: 1440, height: 900))
        return w
    }

    @Test func all() async throws {
        var w = try open("demo.data")
        try await w.press("chat.Οικογένεια")
        try await shot(w, "01-chats")
        try await w.press("chat.Alex")
        try await shot(w, "02-conversation")
        try await w.press("chats.qr")
        try await shot(w, "03-my-code")
        try await w.press("chats.settings")
        try await shot(w, "04-settings-backup")
        w = try open("uitest.reset")
        try await w.press("onboarding.link")
        try await w.until("a QR code") { w.has("link.qr") }
        try await shot(w, "05-link")
        w = try open("demo.data", "uitest.peer")
        try await w.press("chats.settings")
        try await w.press("settings.devices")
        try await w.press("devices.link")
        try await w.press("peer.code")
        try await w.press("linkdevice.approve")
        try await w.press("linkdevice.finish")
        try await w.until("the list") { w.has("devices.unlink") }
        try await shot(w, "06-linked-devices")
        w = try open("demo.data")
        try await w.press("chats.settings")
        try await w.press("settings.profiles")
        try await w.press("profiles.add")
        try await w.type("Eleni at work", into: "onboarding.name")
        try await w.press("onboarding.create")
        try await w.press("chats.settings")
        try await w.press("settings.profiles")
        try await shot(w, "07-profiles")
    }
}

/// What AppKit tells a view about a file held over it.
private final class DraggedFile: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    let draggingDestinationWindow: NSWindow?
    let draggingSourceOperationMask: NSDragOperation = .copy
    let draggingLocation: NSPoint
    var draggedImageLocation: NSPoint { draggingLocation }
    let draggedImage: NSImage? = nil
    let draggingSource: Any? = nil
    let draggingSequenceNumber = 1
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    let springLoadingHighlight: NSSpringLoadingHighlight = .none
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {
        var stop = ObjCBool(false)
        for (index, object) in (draggingPasteboard.readObjects(forClasses: classes.filter { $0 is any NSPasteboardReading.Type }, options: searchOptions) ?? []).enumerated() {
            if let writer = object as? any NSPasteboardWriting { block(NSDraggingItem(pasteboardWriter: writer), index, &stop) }
        }
    }

    @MainActor init(_ url: URL, over window: NSWindow) throws {
        draggingPasteboard = NSPasteboard(name: .init("epistoli-test-\(UUID().uuidString)"))
        draggingPasteboard.clearContents()
        draggingPasteboard.writeObjects([url as NSURL])
        draggingDestinationWindow = window
        draggingLocation = NSPoint(x: window.frame.width * 0.7, y: window.frame.height * 0.5)
    }
}
#endif
