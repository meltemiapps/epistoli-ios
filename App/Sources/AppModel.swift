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
    /// Onboarding: a sealed key backup exists for this account (see `lookForBackup`).
    fileprivate(set) var foundBackup: Data?
    fileprivate(set) var backupStatus: KeyBackupLedger.Status = .none
    /// Ask "Back up now?" (after a new contact or key).
    var offerBackup = false
    private var env: AppEnvironment?
    /// Opens the stores again after "Erase key from this device".
    private let makeEnvironment: () throws -> AppEnvironment
    /// Per-install preferences ("backup.offeredOnce"); tests pass their own.
    private let defaults: UserDefaults
    private var messenger: Messenger?
    private var receiving: Task<Void, Never>?

    init(environment: @escaping () throws -> AppEnvironment = AppEnvironment.live, defaults: UserDefaults = .standard) {
        makeEnvironment = environment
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
        foundBackup = nil
        do {
            let opened = try makeEnvironment()
            let identity = try opened.identities.load()
            // A key with the database already there is an install from before the marker existed,
            // not a reinstall: mark it, so updating the app doesn't ask "Welcome back".
            if identity != nil, opened.databaseExisted, !opened.installMarker.exists, !opened.installMarker.isPending {
                try opened.installMarker.write()
            }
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

    /// Onboarding or a restore finished: this install is set up.
    private func becomeReady() throws {
        try env?.installMarker.write()
        phase = .ready
        makeMessenger()
        startReceiving()
    }

    private func makeMessenger() {
        guard phase == .ready, let env, let identity, let transport = try? env.transport(for: identity) else { messenger = nil; return }
        messenger = Messenger(identity: identity, contacts: env.contacts, store: env.conversations, transport: transport)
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
        guard let env else { return }
        if let address = try await env.newAddress() {
            identity = try env.identities.create(displayName: name, address: address)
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
                await self?.receiveNow()
                try? await Task.sleep(for: interval)
            }
        }
    }

    func receiveNow() async {
        guard let messenger else { return }
        let report = await Task.detached { try? await messenger.receive() }.value
        if let report, report.received > 0 || report.joined > 0 {
            try? reloadContacts()   // a group can introduce new members
            reloadConversations()
            refreshBackupStatus()
        }
    }

    private func reloadConversations() {
        conversations = (try? env?.conversations.conversations()) ?? []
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
        return (try? env?.conversations.messages(in: id)) ?? []
    }

    func attachmentData(_ info: AttachmentInfo) -> Data? {
        try? env?.conversations.attachmentData(info.blob)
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
        let result: Result<ChatMessage, any Error> = await Task.detached {
            do { return .success(try await action(messenger)) } catch { return .failure(error) }
        }.value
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
        guard let env, let contents = try? currentBackupContents() else { backupStatus = .none; return }
        backupStatus = env.ledger.status(of: contents)
    }

    /// After contacts change: update the status, and after a new contact or key, offer to back up
    /// (each time when a backup exists; once ever when there is none yet).
    fileprivate func contactsChanged(prompt: Bool) {
        refreshBackupStatus()
        guard prompt else { return }
        switch backupStatus {
        case .outOfDate: offerBackup = true
        case .none:
            if !defaults.bool(forKey: Self.offeredOnceKey) {
                defaults.set(true, forKey: Self.offeredOnceKey)
                offerBackup = true
            }
        case .upToDate: break
        }
    }

    /// Onboarding: looks for a backup made with this iCloud account (or, on simulators, in the
    /// shared loopback folder).
    func lookForBackup() async {
        guard let env, identity == nil else { return }
        let store = env.backups
        foundBackup = await Task.detached { try? await store.fetch() }.value
    }

    /// The sealed backup in iCloud. Throws `KeyBackupError.noBackup` if there is none.
    func fetchBackup() async throws -> Data {
        guard let env else { throw KeyBackupError.noBackup }
        let store = env.backups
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
        stopMessaging()
        // If the restore fails, keep messaging with whatever key is in place.
        defer { if phase == .ready, messenger == nil { makeMessenger(); startReceiving() } }
        identity = try KeyBackup.restore(contents, identities: env.identities, contacts: env.contacts)
        try reloadContacts()
        if let restored = try currentBackupContents() { try env.ledger.record(restored, at: contents.createdAt) }
        foundBackup = nil
        refreshBackupStatus()
        reloadConversations()
        try becomeReady()
    }

    /// Onboarding: restores the backup found by `lookForBackup`.
    func restoreBackup(passphrase: String) async throws {
        guard let sealed = foundBackup else { throw KeyBackupError.noBackup }
        try restore(try await openBackup(sealed, passphrase: passphrase))
    }

    /// Settings › Erase key from this device: only while the backup is up to date, so the key and
    /// contacts can be restored. Deletes the key, the Secure Enclave wrapping key, the database
    /// and the install marker, then starts again at onboarding.
    func eraseFromDevice() throws {
        guard let env else { return }
        guard case .upToDate = backupStatus else { throw EraseError.backupNotUpToDate }
        stopMessaging()
        try env.eraseFromDevice()
        defaults.removeObject(forKey: Self.offeredOnceKey)   // as on a new install
        self.env = nil
        open()
    }

    enum EraseError: Error { case backupNotUpToDate }

    nonisolated static let offeredOnceKey = "backup.offeredOnce"

    private func stopMessaging() {
        receiving?.cancel()
        receiving = nil
        messenger = nil
    }

    func skipRestore() { foundBackup = nil }

    /// Seals the identity and contacts with `passphrase` and replaces the backup in iCloud.
    /// - Parameter checkingExisting: "Back up now" with the existing passphrase: it must open the
    ///   backup already in iCloud, so a typo can't silently change the passphrase.
    func backUp(passphrase: String, checkingExisting: Bool) async throws {
        guard let env, let contents = try currentBackupContents() else { return }
        let store = env.backups
        try await Task.detached {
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
        guard let env else { return }
        let store = env.backups
        try await Task.detached { try await store.delete() }.value
        try env.ledger.clear()
        refreshBackupStatus()
    }

    static func describe(backupError error: any Error) -> String {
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
