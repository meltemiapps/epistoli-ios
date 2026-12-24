import SwiftUI

@main
struct EpistoliApp: App {
    #if os(macOS)
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    #else
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    #endif
    @Environment(\.scenePhase) private var scenePhase
    @State private var profiles: ProfileManager

    init() {
        BrandGuard.verify()
        _profiles = State(initialValue: .live())
    }

    var body: some Scene {
        #if os(macOS)
        Window(Brand.displayName, id: "main") {
            content.frame(minWidth: 760, minHeight: 520)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1080, height: 720)
        .commands { MacCommands(profiles: profiles) }
        #else
        WindowGroup { content }
        #endif
    }

    private var content: some View {
        RootView()
            .environment(profiles)
            .onReceive(NotificationCenter.default.publisher(for: AppDelegate.fetchRequested)) { _ in
                Task { await profiles.receiveAll() }
            }
            .onReceive(NotificationCenter.default.publisher(for: AppLifetime.returned)) { _ in profiles.reload() }
            .onReceive(NotificationCenter.default.publisher(for: AppDelegate.profileRequested)) { note in
                if let raw = note.object as? String { profiles.activate(ProfileID(raw: raw)) }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { Task { await profiles.becameActive() } }
                #if os(iOS)
                if phase == .background, profiles.active.model.transportKind == .cloudkit { AppDelegate.scheduleRefresh() }
                #endif
            }
    }
}

#if os(macOS)
/// The Mac menus and their keyboard shortcuts. They act on the front window's chats.
struct MacCommands: Commands {
    let profiles: ProfileManager
    private var router: Router? { profiles.router }
    private var model: AppModel { profiles.active.model }
    private var isReady: Bool { model.phase == .ready }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Group…") { router?.path = [.newGroup] }.keyboardShortcut("n").disabled(!isReady || model.contacts.isEmpty)
            Button("Add Contact…") { router?.path = [.addContact(.myCode)] }.keyboardShortcut("k").disabled(!isReady)
        }
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { router?.path = [.settings] }.keyboardShortcut(",").disabled(!isReady)
        }
        CommandMenu("Chats") {
            Button("Check for New Messages") { Task { await profiles.receiveAll() } }.keyboardShortcut("r")
            Button("Attach File…") { NotificationCenter.default.post(name: ChatView.attachRequested, object: nil) }
                .keyboardShortcut("o")   // ⌘⇧A would be taken by Select All while typing
                .disabled(!isReady)
            Divider()
            Button("Back") { if router?.path.isEmpty == false { router?.path.removeLast() } }.keyboardShortcut("[").disabled(!isReady)
            Button("Next Chat") { step(1) }.keyboardShortcut(.downArrow, modifiers: [.command, .option]).disabled(!isReady)
            Button("Previous Chat") { step(-1) }.keyboardShortcut(.upArrow, modifiers: [.command, .option]).disabled(!isReady)
        }
        CommandMenu("Profile") {
            ForEach(Array(profiles.entries.enumerated()), id: \.element.id) { index, entry in
                Button(profiles.name(of: entry)) { profiles.activate(entry.id) }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: [.command, .control])
            }
            Divider()
            Button("Manage Profiles…") { router?.path = [.settings, .profiles] }.disabled(!isReady)
            Button("Linked Devices…") { router?.path = [.settings, .linkedDevices] }.disabled(!isReady)
        }
    }

    private func step(_ by: Int) {
        let chats = model.conversations.map(\.id)
        guard let router, !chats.isEmpty else { return }
        var index = by > 0 ? 0 : chats.count - 1
        if case .chat(let id)? = router.path.last, let current = chats.firstIndex(of: id) { index = (current + by + chats.count) % chats.count }
        router.show(chat: chats[index])
    }
}
#endif
