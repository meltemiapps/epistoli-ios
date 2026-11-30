import SwiftUI
import KeyExchange

/// After the app was deleted and installed again: iOS kept the key in the Keychain, but the
/// contacts and chats went with the app. Keep the key, or restore the backup (key and contacts).
/// Same layout as onboarding: the app name as the header, then glass cards.
struct WelcomeBackView: View {
    @Environment(AppModel.self) private var model
    @State private var restoring = false
    @State private var error: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(Brand.displayName).font(.system(size: 34, weight: .bold)).kerning(0.2)
                        .accessibilityAddTraits(.isHeader)
                    Text("\(Brand.asciiName) · private family messenger").font(.system(size: 13)).opacity(0.85)
                }
                .padding(.bottom, 6)

                Card(spacing: 10) {
                    Label("Welcome back", systemImage: "key.horizontal")
                        .font(.system(size: 17, weight: .semibold))
                        .accessibilityIdentifier("welcome.title")
                    Text("Your key is still on this device from before \(Brand.displayName) was deleted. Your contacts and chats were deleted with the app.")
                        .font(.system(size: 14)).lineSpacing(2).opacity(0.95)
                    if let identity = model.identity {
                        FingerprintView(fingerprint: identity.fingerprint, title: "Your fingerprint")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                    }
                }

                if restoring {
                    RestoreForm(intro: "Restore your key and contacts from your iCloud backup. If the backup holds a different key, you'll be asked before it replaces this one.",
                                buttonTitle: "Restore from backup", onDone: {})
                    Button("Back") { restoring = false }
                        .buttonStyle(SoftButtonStyle())
                        .accessibilityIdentifier("welcome.back")
                } else {
                    Button("Use the key on this device") {
                        do { try model.useExistingKey() } catch { self.error = "Couldn't continue: \(error.localizedDescription)" }
                    }
                    .buttonStyle(AccentButtonStyle())
                    .accessibilityIdentifier("welcome.useKey")
                    Text("Same key, so your family sees no key change. Add your contacts again by their codes, or restore them later in Settings › Backup.")
                        .font(.system(size: 12)).opacity(0.88)

                    Button("Restore from iCloud backup") { restoring = true }
                        .buttonStyle(GlassButtonStyle())
                        .accessibilityIdentifier("welcome.restore")
                    Text("Brings back your key and contacts with your backup passphrase. Messages aren't in the backup.")
                        .font(.system(size: 12)).opacity(0.88)
                }

                if let error {
                    ErrorBanner(text: error)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 24)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .appScreen()
    }
}

/// Passphrase, Restore, and a warning before a backup with a different key replaces this one.
/// Used by Welcome back and Settings › Backup › Restore from backup.
struct RestoreForm: View {
    @Environment(AppModel.self) private var model
    let intro: String
    let buttonTitle: String
    let onDone: () -> Void
    @State private var passphrase = ""
    @State private var working = false
    @State private var error: String?
    @State private var pending: KeyBackupContents?

    var body: some View {
        Card(spacing: 10) {
            Text("Your backup passphrase").font(.system(size: 16, weight: .semibold))
            Text(intro).font(.system(size: 13)).lineSpacing(2).opacity(0.9)
            SecureField("", text: $passphrase, prompt: Text("Backup passphrase").foregroundStyle(.white.opacity(0.7)))
                .font(.system(size: 16)).textContentType(.password).autocorrectionDisabled().textInputAutocapitalization(.never)
                .submitLabel(.go).onSubmit(restore)
                .fieldStyle()
                .accessibilityLabel("Backup passphrase")
                .accessibilityIdentifier("restore.passphrase")
            if let error {
                Text(error).font(.system(size: 14, weight: .semibold)).accessibilityIdentifier("restore.error")
            }
        }
        Button(action: restore) {
            HStack(spacing: 8) {
                if working { ProgressView().tint(.white) }
                Text(buttonTitle)
            }
        }
        .buttonStyle(AccentButtonStyle())
        .disabled(passphrase.isEmpty || working)
        .accessibilityIdentifier("restore.go")
        .confirmationDialog("Replace your key?", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                            titleVisibility: .visible) {
            Button("Replace my key", role: .destructive) {
                if let contents = pending { finish(contents) }
            }
            .accessibilityIdentifier("restore.confirmKeyChange")
            Button("Cancel", role: .cancel) { pending = nil }
        } message: {
            Text("This backup holds a different key from the one on this device. Your contacts will see a key change and should scan your code in person again. Your contacts here are replaced by the backup's.")
        }
    }

    private func restore() {
        guard !passphrase.isEmpty, !working else { return }
        working = true
        error = nil
        Task {
            defer { working = false }
            do {
                let contents = try await model.openBackup(try await model.fetchBackup(), passphrase: passphrase)
                if model.restoreChangesKey(contents) { pending = contents } else { finish(contents) }
            } catch {
                self.error = AppModel.describe(backupError: error)
            }
        }
    }

    private func finish(_ contents: KeyBackupContents) {
        pending = nil
        do {
            try model.restore(contents)
            onDone()
        } catch {
            self.error = "Couldn't restore: \(error.localizedDescription)"
        }
    }
}

/// Settings › Backup › Restore from backup…
struct RestoreFromBackupView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var done = false

    var body: some View {
        ScreenScaffold(title: "Restore from backup") {
            if done {
                Note(systemImage: "checkmark.icloud", text: "Restored. Your key and contacts are the ones in your backup, and the backup is up to date.")
                    .accessibilityIdentifier("restore.done")
                Button("Done") { dismiss() }.buttonStyle(AccentButtonStyle())
                    .accessibilityIdentifier("restore.finish")
            } else {
                RestoreForm(intro: "Your key and contacts are replaced by the ones in your iCloud backup. Your chats stay.",
                            buttonTitle: "Restore", onDone: { done = true })
            }
        }
    }
}

/// Settings › Backup › Erase key from this device… (after the first confirmation). The second
/// confirmation is typing ERASE.
struct EraseKeyView: View {
    static let confirmationWord = "ERASE"

    @Environment(AppModel.self) private var model
    @State private var typed = ""
    @State private var error: String?

    private var backupUpToDate: Bool {
        if case .upToDate = model.backupStatus { true } else { false }
    }

    var body: some View {
        ScreenScaffold(title: "Erase key") {
            Card(spacing: 8) {
                Label("This erases your key from this device", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .labelStyle(WarningLabelStyle())
                Text("Your key, your contacts, your chats and the key that protects them are deleted from this device. Your backup in iCloud stays. To use \(Brand.displayName) again, restore the backup with your passphrase.")
                    .font(.system(size: 14)).lineSpacing(2)
            }
            Card(spacing: 10) {
                Text("Type \(Self.confirmationWord) to confirm").font(.system(size: 16, weight: .semibold))
                TextField("", text: $typed, prompt: Text(Self.confirmationWord).foregroundStyle(.white.opacity(0.5)))
                    .font(.system(size: 16, design: .monospaced)).autocorrectionDisabled().textInputAutocapitalization(.characters)
                    .fieldStyle()
                    .accessibilityLabel("Type \(Self.confirmationWord) to confirm")
                    .accessibilityIdentifier("erase.field")
            }
            Button("Erase key from this device") {
                do {
                    try model.eraseFromDevice()
                } catch {
                    self.error = backupUpToDate ? "Couldn't erase: \(error.localizedDescription)" : "Back up first: your backup isn't up to date."
                }
            }
            .buttonStyle(DestructiveButtonStyle())
            .disabled(typed != Self.confirmationWord || !backupUpToDate)
            .accessibilityIdentifier("erase.go")
            if let error { ErrorBanner(text: error) }
        }
    }
}

struct ErrorBanner: View {
    let text: String

    var body: some View {
        Text(text).font(.system(size: 14, weight: .semibold))
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(red: 120 / 255, green: 20 / 255, blue: 20 / 255).opacity(0.45), in: .rect(cornerRadius: 16))
    }
}
