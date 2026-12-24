import Foundation
import Observation
import EpistoliCore
import KeyExchange
import Messaging
import Security
import SealedCrypto
import SealedStorage

@MainActor @Observable
final class AppModel {
    enum Phase: Equatable {
        case failed(String)
        case onboarding
        /// The app was deleted and installed again, and the old key is still in the Keychain.
        case welcomeBack
        case ready
    }

    private(set) var phase: Phase
    private(set) var identity: Identity?
    private(set) var contacts: [Contact] = []
    private(set) var conversations: [Conversation] = []
    /// Bumped whenever messages change, so open chats reload.
    private(set) var revision = 0
    /// The last send that failed, shown in the chat.
    var sendError: String?
    /// Onboarding: sealed key backups in this iCloud account (see `lookForBackup`).
    fileprivate(set) var foundBackups: [Data] = []
    var foundBackup: Data? { foundBackups.first }
    /// Onboarding: the passphrase opened more than one backup, so the person chooses.
    fileprivate(set) var restoreChoices: [KeyBackupContents] = []
    /// Every device linked to this identity, this one included. Empty when there are none.
    fileprivate(set) var linkedDevices: [LinkedDevice] = []
    /// First screen: another device unlinked this one, so its key and chats were erased.
    private(set) var wasUnlinked = false
    fileprivate(set) var backupStatus: KeyBackupLedger.Status = .none
    /// Ask "Back up now?" (after a new contact or key).
    var offerBackup = false
    private(set) var env: AppEnvironment?
    let profile: ProfileID
    /// The other profiles on this device (`ProfileManager`).
    @ObservationIgnored var siblings: @MainActor () -> [Sibling] = { [] }
    @ObservationIgnored var onReceive: @MainActor (ReceiveReport) -> Void = { _ in }
    /// This profile's key was erased from this device.
    @ObservationIgnored var onLeave: @MainActor () -> Void = {}
    /// The same, because another device unlinked this one. The name of the profile it was.
    @ObservationIgnored var onUnlinked: @MainActor (String) -> Void = { _ in }
    fileprivate var engine: SyncEngine?
    private var pass: Task<Void, Never>?
    private var pushing: Task<Void, Never>?
    /// Opens the stores again after "Erase key from this device".
    private let makeEnvironment: () throws -> AppEnvironment
    /// Per-install preferences ("backup.offeredOnce"); tests pass their own.
    private let defaults: UserDefaults
    private var messenger: Messenger?
    /// Messages on their way out, which a key change waits for.
    private var sending = 0
    /// Our contacts no longer fit in the item linked devices read, so they aren't kept in step.
    private(set) var syncTooLarge = false
    private var receiving: Task<Void, Never>?
    /// Work that writes to the database runs inside `lifetime.during`, so that the app isn't suspended in the middle.
    @ObservationIgnored var lifetime = AppLifetime.shared
    /// What each chat showed last, for when the database is suspended.
    @ObservationIgnored private var lastMessages: [ConversationID: [ChatMessage]] = [:]

    init(environment: @escaping () throws -> AppEnvironment = { try AppEnvironment.live() }, defaults: UserDefaults = .standard,
         profile: ProfileID = .first) {
        makeEnvironment = environment
        self.profile = profile
        self.defaults = defaults
        phase = .onboarding
        open()
    }

    /// Opens the stores and decides the launch screen (`LaunchState`).
    private func open() {
        env = nil
        identity = nil
        contacts = []
        conversations = []
        foundBackups = []
        restoreChoices = []
        linkedDevices = []
        lastMessages = [:]
        do {
            var opened = try makeEnvironment()
            if try opened.sync.isInstalling() {
                // The app stopped while it was being linked. This copy has the key but no other
                // device can remove it, so start again.
                try opened.eraseFromDevice()
                opened = try makeEnvironment()
            }
            let identity = try opened.identities.load()
            // A key with the database already there is an install from before the marker existed,
            // not a reinstall: mark it, so updating the app doesn't ask "Welcome back".
            if identity != nil, opened.databaseExisted, !opened.installMarker.exists, !opened.installMarker.isPending {
                try opened.installMarker.write()
            }
            if let identity { try opened.sync.finishKeyChange(current: identity.fingerprint.hex) }
            env = opened
            self.identity = identity
            contacts = try opened.contacts.all()
            switch LaunchState(hasMarker: opened.installMarker.exists, hasKey: identity != nil) {
            case .onboarding: phase = .onboarding
            case .welcomeBack:
                try opened.installMarker.markPending()
                phase = .welcomeBack
            case .ready: phase = .ready
            }
        } catch {
            phase = .failed(String(describing: error))
        }
        makeMessenger()
        refreshBackupStatus()
    }

    /// The app came to the front. If the data couldn't be opened before, because the device was
    /// still locked for example, try again.
    func retryIfFailed() {
        guard case .failed = phase else { return }
        open()
        if phase == .ready { startReceiving() }
    }

    /// Onboarding or a restore finished: this install is set up.
    private func becomeReady() throws {
        try env?.installMarker.write()
        // Reinstalled with its key still here: the same linked device as before.
        if let env, let id = env.linkedDevice() { try env.sync.resume(as: id) }
        phase = .ready
        makeMessenger()
        startReceiving()
    }

    private func makeMessenger() {
        guard phase == .ready, let env, let identity, let transport = try? env.transport(for: identity) else {
            messenger = nil; engine = nil; return
        }
        messenger = Messenger(identity: identity, contacts: env.contacts, store: env.conversations, transport: transport,
                              previousKeys: (try? env.identities.previousKeys()) ?? [])
        engine = SyncEngine(identity: identity, contacts: env.contacts, conversations: env.conversations, store: env.sync, cloud: env.items)
        reloadDevices()
        reloadConversations()
        if let cloud = transport as? CloudKitTransport {
            // "New message" pushes; only a hint to fetch, so a failure here just means fewer alerts.
            Task.detached { try? await cloud.subscribeToAlerts() }
        }
    }

    var transportKind: TransportKind { env?.transportKind ?? .loopback }

    /// Asks for alert permission the first time a chat is opened (CloudKit only).
    @ObservationIgnored lazy var alerts = AlertPermission(canPush: transportKind.hasPushAlerts)

    // MARK: Identity

    /// With CloudKit, the address is our iCloud user, so this needs iCloud to be signed in.
    func createIdentity(name: String) async throws {
        try await lifetime.during("Creating the key") { try await createIdentityNow(name: name) }
    }

    private func createIdentityNow(name: String) async throws {
        guard let env else { return }
        if let main = try await env.newAddress() {
            // A further profile gets a random address, so it has nothing in common with the first.
            let taken = siblings().contains { $0.identity.address == main }
            identity = try env.identities.create(displayName: name, address: profile.isFirst && !taken ? main : .newProfile())
        } else {
            identity = try env.identities.create(displayName: name)
        }
        try becomeReady()
    }

    /// Welcome back › Use the key on this device: the same key and fingerprint, but the contacts
    /// and chats were deleted with the app. The backup ledger is from the earlier install and
    /// describes contacts this install doesn't have, so it is cleared: otherwise Settings would
    /// say "contacts changed since" the old backup date when nothing was changed, only deleted.
    func useExistingKey() throws {
        guard let env, phase == .welcomeBack else { return }
        try env.ledger.clear()
        refreshBackupStatus()
        try becomeReady()
    }

    /// Where the key that wraps the database key and the identity key actually lives, read back
    /// from the Keychain. Shown in Settings; on a device it must say Secure Enclave (Checkpoint E).
    var keyProtection: String {
        guard let env else { return "Unavailable" }
        #if DEBUG || DEMO_DATA
        // Store screenshots are taken on simulators, which have no Secure Enclave: show what the
        // same build reports on an iPhone or iPad (Checkpoint E).
        if DemoData.isRequested { return "Secure Enclave" }
        #endif
        do {
            let token = try SecureEnclaveKeyWrapper.storedKeyTokenID(tag: env.wrapperTag)
            return token == (kSecAttrTokenIDSecureEnclave as String) ? "Secure Enclave" : "Software key (simulator only)"
        } catch {
            return "Unknown (\(error))"
        }
    }

    func myCode() throws -> String {
        guard let identity else { throw IdentityError.emptyName }
        return try ContactCodec.code(for: identity)
    }

    #if DEBUG
    /// Debug builds only: a new key for the same name and address, as a new phone would have.
    func simulateNewPhone() throws {
        guard let env, let identity else { return }
        self.identity = try env.identities.replaceKey(of: identity)
        makeMessenger()
    }
    #endif

    // MARK: Contacts

    /// What accepting `offer` would do, without saving anything.
    func preview(_ offer: OfferedKey) -> Result<(contact: Contact, outcome: KeyOfferOutcome), KeyOfferError> {
        guard let identity else { return .failure(.ownCode) }
        let existing = contacts.first { $0.address == offer.address }
        let sameKey = contacts.first { $0.currentKey.fingerprint == offer.fingerprint }
        return Result { () throws(KeyOfferError) in
            try ContactRules.apply(offer, to: existing, contactWithSameKey: sameKey,
                                   ownFingerprint: identity.fingerprint.hex, ownAddress: identity.address, now: Date())
        }
    }

    /// Saves `offer`. A new contact gets `name` (the scanner may change the suggested one).
    @discardableResult
    func accept(_ offer: OfferedKey, name: String? = nil) throws -> Contact {
        guard let env, let identity else { throw KeyOfferError.ownCode }
        let result = try env.contacts.offer(offer, from: identity)
        if result.outcome == .added, let name, name != result.contact.displayName {
            try env.contacts.rename(result.contact.id, to: name)
        }
        try reloadContacts()
        contactsChanged(prompt: result.outcome != .unchanged)
        // A new or changed key may make set-aside messages readable.
        if let messenger { Task.detached { try? await messenger.retryRejected() } }
        return contacts.first { $0.id == result.contact.id } ?? result.contact
    }

    func rename(_ contact: Contact, to name: String) throws {
        try env?.contacts.rename(contact.id, to: name)
        try reloadContacts()
        contactsChanged(prompt: false)
    }

    /// Blocks or unblocks: a blocked contact's messages and invitations are dropped without
    /// telling them. Their key, history and chats stay.
    func setBlocked(_ contact: Contact, _ blocked: Bool) throws {
        try env?.contacts.setBlocked(contact.id, blocked)
        try reloadContacts()
        contactsChanged(prompt: false)
    }

    /// Removes the contact and the one-to-one chat with them. Groups they're in stay.
    func delete(_ contact: Contact) throws {
        guard let env, let identity else { return }
        if let chat = ConversationID.direct(identity.address, contact.address) { try env.conversations.delete(chat) }
        try env.contacts.delete(contact.id)
        try reloadContacts()
        reloadConversations()
        contactsChanged(prompt: false)
    }

    func contact(id: UUID) -> Contact? { contacts.first { $0.id == id } }

    /// The one-to-one chat with `contact`, if it exists already.
    func directChatID(with contact: Contact) -> ConversationID? {
        guard let identity, let id = ConversationID.direct(identity.address, contact.address) else { return nil }
        return conversation(id) == nil ? nil : id
    }

    func contact(address: TransportAddress) -> Contact? { contacts.first { $0.address == address } }

    private func reloadContacts() throws {
        guard let env else { return }
        contacts = try env.contacts.all()
    }

    // MARK: Chats

    /// Fetches on launch and then while the app is open: every second from the loopback folder,
    /// every 30 seconds from CloudKit. CloudKit also fetches on a push ("New message" is only a
    /// hint), in background refresh and on pull-to-refresh.
    func startReceiving() {
        guard receiving == nil else { return }
        let interval: Duration = transportKind == .cloudkit ? .seconds(30) : .seconds(1)
        receiving = Task { [weak self] in
            while !Task.isCancelled {
                // In the background only a push or background refresh fetches: this would keep an
                // iPhone awake. A Mac app goes on receiving behind other windows.
                #if os(iOS)
                if self?.lifetime.isBackground == false { await self?.receiveNow() }
                #else
                await self?.receiveNow()
                #endif
                try? await Task.sleep(for: interval)
            }
        }
    }

    ///
    /// One pass at a time. A call during a pass gets a pass of its own afterwards: the push that
    /// caused it may be about something the running pass has already gone by.
    func receiveNow() async {
        await lifetime.during("Fetching messages") {
            let previous = pass
            let next = Task { await previous?.value; await self.receivePass() }
            pass = next
            await next.value
        }
    }

    private func receivePass() async {
        guard let env, let messenger, let engine else { return }
        let store = env.sync, identities = env.identities
        let (report, synced) = await Task.detached { () -> (ReceiveReport?, SyncReport?) in
            var report = try? await messenger.receive()
            let synced = try? await engine.sync()
            if synced?.contactsChanged == true, synced?.unlinked != true {
                // Another device added someone or took their new key: set-aside messages may open now.
                try? await messenger.retryRejected()
                if let more = try? await messenger.receive() {
                    report = report ?? ReceiveReport()
                    report?.received += more.received
                    report?.joined += more.joined
                    report?.fromOwnDevices += more.fromOwnDevices
                }
            }
            if synced?.unlinked != true {
                await messenger.deliverAnnouncements(from: store, previousKeys: (try? identities.previousKeys()) ?? [])
            }
            return (report, synced)
        }.value
        // Erased, restored or changed its key meanwhile: this pass is about an earlier state.
        guard self.engine === engine else { return }
        if synced?.unlinked == true { return leaveBecauseUnlinked() }
        if let synced { syncTooLarge = synced.tooLarge }
        let received = report.map { $0.received > 0 || $0.joined > 0 || $0.fromOwnDevices > 0 } ?? false
        if received || synced?.changed == true {
            try? reloadContacts()   // a group can introduce new members
            reloadConversations()
            reloadDevices()
            refreshBackupStatus()
        }
        if let report { onReceive(report) }
    }

    /// The app is back on screen. What a pass stored just before the databases were suspended may
    /// not have been shown yet.
    func reload() {
        guard env != nil else { return }
        try? reloadContacts()
        reloadConversations()
        reloadDevices()
        refreshBackupStatus()
    }

    /// The chat is on screen: everything in it has been read, here and on linked devices.
    func markRead(_ id: ConversationID) {
        guard let env, conversation(id)?.unread ?? 0 > 0, (try? env.conversations.markRead(id)) == true else { return }
        reloadConversations()
        pushSoon()
    }

    /// Tells linked devices about a change here within a second or two, rather than on the next pass.
    fileprivate func pushSoon() {
        guard linkedDevices.count > 1, let engine else { return }
        pushing?.cancel()
        pushing = Task {
            await lifetime.during("Updating linked devices") {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                await Task.detached { try? await engine.push() }.value
            }
        }
    }

    var unreadTotal: Int { conversations.reduce(0) { $0 + $1.unread } }

    private func reloadConversations() {
        if let env {
            if let found = try? env.conversations.conversations() { conversations = found }
        } else { conversations = [] }
        revision += 1
    }

    /// The list on the first screen: every chat, then contacts we haven't written to yet.
    var chatRows: [ChatRow] {
        guard let identity else { return [] }
        let chats = conversations.map(ChatRow.conversation)
        let started = Set(conversations.map(\.id))
        let others = contacts.filter { contact in
            ConversationID.direct(identity.address, contact.address).map { !started.contains($0) } ?? false
        }
        return chats + others.map(ChatRow.contact)
    }

    func conversation(_ id: ConversationID) -> Conversation? { conversations.first { $0.id == id } }

    func messages(in id: ConversationID) -> [ChatMessage] {
        _ = revision
        guard let env else { return [] }
        if let found = try? env.conversations.messages(in: id) { lastMessages[id] = found }
        return lastMessages[id] ?? []
    }

    func attachmentData(of message: ChatMessage) -> Data? {
        try? env?.conversations.attachmentData(of: message.id)
    }

    /// `false` for a file that stayed on the phone when this device was linked.
    func hasAttachment(_ message: ChatMessage) -> Bool {
        guard let env else { return false }
        return (try? env.conversations.hasAttachmentData(of: message.id)) ?? true   // the database is suspended: it can't be told
    }

    /// The chat's name: the contact's name for a direct chat, the title for a group.
    func title(of conversation: Conversation) -> String {
        if conversation.kind == .group { return conversation.title ?? "Group" }
        return conversation.members.first.flatMap(contact(address:))?.displayName ?? "Former contact"
    }

    func name(of address: TransportAddress) -> String {
        if address == identity?.address { return "You" }
        return contact(address: address)?.displayName ?? "Someone"
    }

    /// Members whose key changed and hasn't been scanned in person: the chat shows a banner for
    /// each and warns before sending.
    func keyChangedMembers(of conversation: Conversation) -> [Contact] {
        conversation.members.compactMap(contact(address:)).filter(\.needsKeyChangeWarning)
    }

    func openChat(with contact: Contact) throws -> ConversationID {
        guard let messenger else { throw MessagingError.noRecipients }
        let chat = try messenger.directConversation(with: contact)
        reloadConversations()
        return chat.id
    }

    func createGroup(title: String, members: [Contact]) throws -> ConversationID {
        guard let messenger else { throw MessagingError.noRecipients }
        let group = try messenger.createGroup(title: title, members: members)
        reloadConversations()
        pushSoon()
        return group.id
    }

    func send(text: String, in id: ConversationID) async {
        await perform { try await $0.send(text: text, in: id) }
    }

    func send(attachment: OutgoingAttachment, in id: ConversationID) async {
        await perform { try await $0.send(attachment: attachment, in: id) }
    }

    func setPGP(_ on: Bool, in id: ConversationID) async {
        await perform { try await $0.setPGP(on, in: id) }
    }

    /// Encrypting can take a moment for a large attachment, so it runs off the main thread.
    private func perform(_ action: @escaping @Sendable (Messenger) async throws -> ChatMessage) async {
        guard let messenger else {
            sendError = "Couldn't send: messaging hasn't started yet. Try again in a moment."
            return
        }
        sending += 1
        defer { sending -= 1 }
        let result: Result<ChatMessage, any Error> = await lifetime.during("Sending") {
            await Task.detached {
                do { return .success(try await action(messenger)) } catch { return .failure(error) }
            }.value
        }
        if case .failure(let error) = result { sendError = Self.describe(error) } else { sendError = nil }
        reloadConversations()
    }

    /// A photo or file that couldn't be read or attached, in words for the chat's error line.
    static func describe(attachmentError error: any Error, what: String) -> String {
        if let failure = error as? AttachmentImport.Failure { return failure.errorDescription ?? "Couldn't attach \(what)." }
        if error is MessagingError { return describe(error) }
        return "Couldn't attach \(what): \(error.localizedDescription)"
    }

    static func describe(_ error: any Error) -> String {
        switch error as? MessagingError {
        case .attachmentTooLarge: "That file is too large. Attachments can be up to \(AttachmentLimits.maxBytes / 1_048_576) MB."
        case .noRecipients: "No one in this chat can receive messages: they're no longer your contacts."
        case .groupTooLarge: "Groups can have up to \(ConversationLimits.maxGroupMembers) people, including you."
        case .emptyMessage, .unknownConversation, nil:
            switch error as? TransportError {
            case .accountUnavailable: "Sign in to iCloud in Settings to send and receive messages."
            case .noMailbox: "Add everyone in this chat by their code first: scan it in person, or paste it."
            default: "Couldn't send: \(error.localizedDescription)"
            }
        }
    }
}

// MARK: Key backup

extension AppModel {
    /// The backup as it would be made now, or `nil` before onboarding.
    private func currentBackupContents() throws -> KeyBackupContents? {
        guard let env, let identity else { return nil }
        return KeyBackupContents(identity: identity, contacts: try env.contacts.all())
    }

    func refreshBackupStatus() {
        let contents: KeyBackupContents?
        do { contents = try currentBackupContents() } catch where DatabaseSuspension.isSuspension(error) { return } catch { contents = nil }
        guard let env, let contents else { backupStatus = .none; return }
        backupStatus = env.ledger.status(of: contents)
    }

    /// After contacts change: update the status, and after a new contact or key, offer to back up
    /// (each time when a backup exists; once ever when there is none yet).
    fileprivate func contactsChanged(prompt: Bool) {
        refreshBackupStatus()
        pushSoon()
        guard prompt else { return }
        switch backupStatus {
        case .outOfDate: offerBackup = true
        case .none:
            if !defaults.bool(forKey: offeredKey) {
                defaults.set(true, forKey: offeredKey)
                offerBackup = true
            }
        case .upToDate: break
        }
    }

    /// Onboarding: looks for a backup made with this iCloud account (or, on simulators, in the
    /// shared loopback folder).
    func lookForBackup() async {
        guard let env, identity == nil else { return }
        let here = siblings()
        let found = await Task.detached { try? await env.restorableBackups(excluding: here) }.value ?? []
        // The person may have linked or created a key while this was looking.
        if identity == nil { foundBackups = found }
    }

    /// The sealed backup in iCloud. Throws `KeyBackupError.noBackup` if there is none.
    func fetchBackup() async throws -> Data {
        guard let env, let identity else { throw KeyBackupError.noBackup }
        let store = env.backupStore(for: identity)
        guard let sealed = try await Task.detached(operation: { try await store.fetch() }).value else { throw KeyBackupError.noBackup }
        return sealed
    }

    /// Opens a backup with its passphrase. Argon2 takes about a second, so it runs off the main thread.
    func openBackup(_ sealed: Data, passphrase: String) async throws -> KeyBackupContents {
        try await Task.detached { try KeyBackup.open(sealed, passphrase: passphrase) }.value
    }

    /// Whether restoring `contents` would replace this phone's key with a different one, so
    /// contacts would see a key change. `false` when there is no key yet.
    func restoreChangesKey(_ contents: KeyBackupContents) -> Bool {
        guard let identity else { return false }
        let restored = try? SealedCrypto.publicKey(of: PGPPrivateKey(data: contents.privateKey)).fingerprint
        return restored != identity.fingerprint
    }

    /// Restores opened backup contents: same key, mailbox, address and contacts as when it was
    /// made. The key is wrapped by this phone's Secure Enclave key. Contacts here are replaced;
    /// chats stay. Afterwards the backup is up to date, dated when it was made.
    func restore(_ contents: KeyBackupContents) throws {
        guard let env else { throw KeyBackupError.noBackup }
        try refuseIfOnThisDevice(contents.address)
        let changesKey = identity != nil && restoreChangesKey(contents)
        stopMessaging()
        // If the restore fails, keep messaging with whatever key is in place.
        defer { if phase == .ready, messenger == nil { makeMessenger(); startReceiving() } }
        identity = try KeyBackup.restore(contents, identities: env.identities, contacts: env.contacts)
        // Another identity: the devices linked to the old one have nothing to do with it.
        if changesKey { try env.sync.reset() }
        try reloadContacts()
        if let restored = try currentBackupContents() { try env.ledger.record(restored, at: contents.createdAt) }
        foundBackups = []
        restoreChoices = []
        refreshBackupStatus()
        reloadConversations()
        try becomeReady()
    }

    /// Onboarding: restores the backup found by `lookForBackup`. An account can hold several, one
    /// for each profile; if the passphrase opens more than one, `restoreChoices` lists them.
    func restoreBackup(passphrase: String) async throws {
        guard !foundBackups.isEmpty else { throw KeyBackupError.noBackup }
        var opened: [KeyBackupContents] = [], failure: (any Error)?
        for sealed in foundBackups {
            do { opened.append(try await openBackup(sealed, passphrase: passphrase)) } catch { failure = failure ?? error }
        }
        switch opened.count {
        case 0: throw failure ?? KeyBackupError.noBackup
        case 1: try restore(opened[0])
        default: restoreChoices = opened
        }
    }

    func cancelRestoreChoice() { restoreChoices = [] }

    /// One identity can't be two profiles on one device.
    fileprivate func refuseIfOnThisDevice(_ address: String) throws {
        if siblings().contains(where: { $0.identity.address.rawValue == address }) { throw ProfileError.alreadyOnThisDevice }
    }

    /// Settings › Erase key from this device: only while the backup is up to date, so the key and
    /// contacts can be restored. Deletes the key, the Secure Enclave wrapping key, the database
    /// and the install marker, then starts again at onboarding.
    func eraseFromDevice() throws {
        guard let env else { return }
        guard case .upToDate = backupStatus else { throw EraseError.backupNotUpToDate }
        try erase(env)
    }

    private func erase(_ env: AppEnvironment) throws {
        stopMessaging()
        try env.eraseFromDevice()
        defaults.removeObject(forKey: offeredKey)   // as on a new install
        self.env = nil
        if profile.isFirst { open() }
        onLeave()
    }

    /// A further profile that was never set up.
    func discard() {
        stopMessaging()
        try? env?.eraseFromDevice()
        env = nil
    }

    /// Another device removed this one from the list: nothing of the profile may stay here.
    fileprivate func leaveBecauseUnlinked() {
        guard let env else { return }
        let name = identity?.displayName ?? ""
        do {
            try erase(env)
            wasUnlinked = true
            onUnlinked(name)
        } catch {
            phase = .failed("This device was unlinked, but its data couldn't be erased: \(error.localizedDescription)")
        }
    }

    enum EraseError: Error { case backupNotUpToDate }

    nonisolated static let offeredOnceKey = "backup.offeredOnce"
    private var offeredKey: String { Self.offeredOnceKey + profile.suffix }

    private func stopMessaging() {
        receiving?.cancel()
        receiving = nil
        pushing?.cancel()
        engine?.halt()
        messenger = nil
        engine = nil
    }

    /// `stopMessaging`, and waits for whatever was under way with the present key.
    private func finishMessaging() async {
        let last = engine
        stopMessaging()
        while let running = pass {
            await running.value
            if pass == running { pass = nil }
        }
        while sending > 0 { try? await Task.sleep(for: .milliseconds(50)) }
        await last?.stop()
    }

    func skipRestore() { foundBackups = []; restoreChoices = [] }

    /// Seals the identity and contacts with `passphrase` and replaces the backup in iCloud.
    /// - Parameters:
    ///   - checkingExisting: "Back up now" with the existing passphrase: it must open the backup
    ///     already in iCloud, so a typo can't silently change the passphrase.
    ///   - replacing: a new passphrase was asked for. Otherwise a backup made by another linked
    ///     device isn't replaced: this device doesn't know about it.
    func backUp(passphrase: String, checkingExisting: Bool, replacing: Bool = false) async throws {
        try await lifetime.during("Backing up") { try await backUpNow(passphrase: passphrase, checkingExisting: checkingExisting, replacing: replacing) }
    }

    private func backUpNow(passphrase: String, checkingExisting: Bool, replacing: Bool) async throws {
        guard let env, let identity, let contents = try currentBackupContents() else { return }
        let store = env.backupStore(for: identity), isShared = currentDevices.count > 1
        try await Task.detached {
            if isShared, !checkingExisting, !replacing, try await store.fetch() != nil { throw ProfileError.backedUpElsewhere }
            if checkingExisting {
                guard let existing = try await store.fetch() else { throw KeyBackupError.noBackup }
                _ = try KeyBackup.open(existing, passphrase: passphrase)
            }
            try await store.save(try KeyBackup.seal(contents, passphrase: passphrase))
        }.value
        try env.ledger.record(contents)
        offerBackup = false
        refreshBackupStatus()
    }

    func deleteBackup() async throws {
        guard let env, let identity else { return }
        let store = env.backupStore(for: identity)
        try await Task.detached { try await store.delete() }.value
        try env.ledger.clear()
        refreshBackupStatus()
    }

    static func describe(backupError error: any Error) -> String {
        if let error = error as? ProfileError { return error.localizedDescription }
        return describe(keyBackupError: error)
    }

    private static func describe(keyBackupError error: any Error) -> String {
        switch error as? KeyBackupError {
        case .wrongPassphraseOrDamaged: "That passphrase doesn't open the backup. Check each word against your written copy."
        case .passphraseTooShort: "Use at least \(Passphrase.minimumLength) characters, or the six suggested words."
        case .unsupportedVersion: "This backup was made by a newer version. Update the app from the App Store, then try again."
        case .damaged: "The backup is damaged and can't be restored."
        case .tooLarge: "The backup is too large to store in iCloud."
        case .noBackup: "There's no backup in your iCloud yet."
        case nil:
            (error as? TransportError) == .accountUnavailable
                ? "Sign in to iCloud in the Settings app first: the backup is kept in your own iCloud."
                : "Couldn't reach iCloud: \(error.localizedDescription)"
        }
    }
}

enum ProfileError: Error, LocalizedError {
    case alreadyOnThisDevice
    case backedUpElsewhere
    var errorDescription: String? {
        switch self {
        case .alreadyOnThisDevice: "This key is already on this device, as another of your profiles."
        case .backedUpElsewhere: "Another of your devices has already made a backup. Enter its passphrase to update it, or choose a new one."
        }
    }
}

// MARK: Linked devices

extension AppModel {
    var thisDevice: UUID? { try? env?.sync.thisDevice() }

    /// Linked devices that haven't been removed, this one first.
    var currentDevices: [LinkedDevice] {
        let me = thisDevice
        return linkedDevices.filter { !$0.isRemoved }.sorted { ($0.id == me ? 0 : 1, $0.linkedAt) < ($1.id == me ? 0 : 1, $1.linkedAt) }
    }

    fileprivate func reloadDevices() {
        guard let env else { linkedDevices = []; return }
        if let found = try? env.sync.devices() { linkedDevices = found }
    }

    /// First screen › Link to my phone: makes the QR code.
    func startLink() async throws -> NewDeviceLink {
        guard let env else { throw LinkError.interrupted }
        var name = Platform.deviceName, kind = Platform.deviceKind
        let items = env.items
        #if DEBUG || DEMO_DATA
        if profile == TestPeer.profile { (name, kind) = TestPeer.device }
        #endif
        return try await Task.detached { [name, kind] in try await NewDeviceLink(deviceName: name, kind: kind, store: items) }.value
    }

    /// The phone approved: puts the key, contacts and messages in place, the key wrapped by this
    /// device's own Secure Enclave key.
    func finish(_ link: NewDeviceLink, _ package: LinkPackage) async throws {
        try await lifetime.during("Linking") { try await finishNow(link, package) }
    }

    private func finishNow(_ link: NewDeviceLink, _ package: LinkPackage) async throws {
        guard let env, identity == nil else { throw LinkError.interrupted }
        try refuseIfOnThisDevice(package.identity.address)
        do {
            try env.setLinkedDevice(link.device)
            identity = try package.install(as: link.device, identities: env.identities, contacts: env.contacts,
                                           conversations: env.conversations, store: env.sync)
        } catch {
            // Nothing half-finished may stay: no other device could remove it.
            try env.eraseFromDevice()
            open()
            throw error
        }
        if let backup = package.backup, let contents = try currentBackupContents() {
            try env.ledger.record(contents, at: backup.date)
            if !backup.isCurrent { try env.ledger.invalidate() }
        }
        await link.cancel()
        wasUnlinked = false
        try reloadContacts()
        refreshBackupStatus()
        try becomeReady()
    }

    /// Settings › Linked devices › Link a device: checks the scanned code and answers it.
    /// Cancelling the task tells the new device to stop waiting.
    func scan(linkCode text: String) async throws -> PhoneLink {
        try await lifetime.during("Linking") { try await scanNow(linkCode: text) }
    }

    private func scanNow(linkCode text: String) async throws -> PhoneLink {
        guard let env else { throw LinkError.interrupted }
        let link = try await PhoneLink.start(scanned: text, store: env.items, used: env.sync).wait(every: .milliseconds(700), limit: 60)
        if Task.isCancelled { await Task { await link.cancel() }.value; throw CancellationError() }
        return link
    }

    /// Sends the key. Returns whether the new device has said that everything is in place; if it
    /// hasn't after half a minute, it is in the list all the same and can be unlinked.
    @discardableResult
    func approve(_ link: PhoneLink, tries: Int = 40) async throws -> Bool {
        try await lifetime.during("Linking") { try await approveNow(link, tries: tries) }
    }

    private func approveNow(_ link: PhoneLink, tries: Int) async throws -> Bool {
        guard let env, let identity else { throw LinkError.interrupted }
        let name = Platform.deviceName, kind = Platform.deviceKind, places = await messenger?.places()
        let backup: LinkPackage.Backup? = switch backupStatus {
        case .none: nil
        case .upToDate(let date): .init(date: date, isCurrent: true)
        case .outOfDate(let date): .init(date: date, isCurrent: false)
        }
        defer { reloadDevices() }
        try env.setLinkedDevice(env.sync.thisDevice())
        try await Task.detached {
            try await link.approve(confirmed: link.digits, identity: identity, contacts: env.contacts, conversations: env.conversations,
                                   devices: env.sync, thisName: name, thisKind: kind,
                                   places: places, backup: backup)
        }.value
        await receiveNow()
        for _ in 0..<tries {
            guard let engine else { return false }
            if (try? await engine.hasStarted(link.device)) == true { return true }
            try? await Task.sleep(for: .milliseconds(750))
        }
        return false
    }

    /// Asks the device to erase this profile. It does so when it next reaches iCloud.
    func unlink(_ device: LinkedDevice) async throws {
        try await lifetime.during("Unlinking") { try await unlinkNow(device) }
    }

    private func unlinkNow(_ device: LinkedDevice) async throws {
        guard let engine else { return }
        try await Task.detached { try await engine.unlink(device.id) }.value
        reloadDevices()
    }

    /// For a lost or stolen device: a new key that it never gets. Every other device is unlinked
    /// and has to be linked again; contacts are told, and see a key change. It happens here at once,
    /// even without a connection: iCloud, the other devices and the contacts hear of it when they can.
    func unlinkAllAndChangeKey() async throws {
        try await lifetime.during("Changing the key") { try await unlinkAllAndChangeKeyNow() }
    }

    private func unlinkAllAndChangeKeyNow() async throws {
        guard let env, let identity, let engine, let messenger else { return }
        await finishMessaging()
        guard self.env?.databaseURL == env.databaseURL, self.identity?.fingerprint == identity.fingerprint else { return }   // unlinked meanwhile
        defer { makeMessenger(); startReceiving() }
        // Everything to be sent is stored before the key changes, so a crash in between can't lose
        // it; none of it is sent while the old key is still in use.
        try env.sync.queueAnnouncements(messenger.keyChangeAudience(), signer: identity.fingerprint.hex)
        try env.sync.add(engine.removalOfOthers())
        // The backup holds the old key: from here on it never counts as up to date.
        try env.ledger.invalidate()
        try env.sync.beginKeyChange(from: identity.fingerprint.hex)
        self.identity = try env.identities.rotateKey(of: identity)
        try env.sync.reset()
        try env.setLinkedDevice(nil)
        refreshBackupStatus()
    }

    static func describe(linkError error: any Error) -> String {
        if let error = error as? ProfileError { return error.localizedDescription }
        return switch error as? LinkError {
        case .notALinkCode: "That isn't a linking code. On the new device, choose “Link to my phone” and scan the code it shows."
        case .unsupportedVersion: "This code was made by a different version. Update the app on both devices and try again."
        case .expired: "This code has expired. Show a new code on the new device. If it happens again, check that both devices show the right time."
        case .alreadyUsed: "This code has been used already. Each code works once: show a new one on the new device."
        case .differentAccount: "The two devices use different Apple IDs. Linking works only between devices signed in to the same Apple ID. Sign in to the same one on both, then show a new code."
        case .interrupted: "Linking was stopped, and nothing was sent. Start again with a new code."
        case .noAnswer: "The new device didn't answer. Keep its code on the screen, check that both devices are online, then show a new code."
        case .notSent: "The connection failed while your key was being sent, so linking was undone. If the new device did get it, it erases it when it's next online. Start again with a new code."
        case .tooLarge: "Your contacts take up too much room to send to another device, so nothing was sent. Delete contacts you don't need, then start again with a new code."
        case .damaged: "The code or the answer to it is damaged. Start again with a new code."
        case nil:
            (error as? TransportError) == .accountUnavailable
                ? "Sign in to iCloud in Settings first, with the same Apple ID as your phone."
                : "Couldn't reach iCloud: \(error.localizedDescription)"
        }
    }
}

/// A row on the chats list.
enum ChatRow: Identifiable {
    case conversation(Conversation)
    /// A contact with no chat yet.
    case contact(Contact)

    var id: String {
        switch self {
        case .conversation(let c): c.id.rawValue
        case .contact(let c): c.id.uuidString
        }
    }
}
