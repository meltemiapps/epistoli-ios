import SwiftUI
import KeyExchange

/// Settings › Your key › Back up now / Change passphrase. The passphrase is used once, to seal the
/// backup, and never stored: not in the Keychain, not on disk, not in iCloud.
struct KeyBackupView: View {
    enum Mode: Hashable {
        /// The first backup: choose a passphrase.
        case create
        /// Back up again with the existing passphrase (it must open the backup in iCloud).
        case update
        /// Choose a new passphrase and replace the backup.
        case changePassphrase
    }

    enum Choice: String, CaseIterable, Identifiable {
        case words = "Suggested words"
        case own = "My own"
        var id: String { rawValue }
    }

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State var mode: Mode
    @State private var choice = Choice.words
    @State private var words = Passphrase.generate()
    @State private var own = ""
    @State private var ownAgain = ""
    @State private var existing = ""
    @State private var wroteItDown = false
    @State private var working = false
    @State private var error: String?
    @State private var done = false

    private var title: String {
        switch mode {
        case .create: "Back up your key"
        case .update: "Back up now"
        case .changePassphrase: "Change passphrase"
        }
    }

    /// The passphrase this screen would use, or `nil` while it isn't acceptable yet.
    private var passphrase: String? {
        switch mode {
        case .update:
            return existing.isEmpty ? nil : existing
        case .create, .changePassphrase:
            if choice == .words { return wroteItDown ? words : nil }
            guard Passphrase.isAcceptable(own), Passphrase.normalized(own) == Passphrase.normalized(ownAgain), wroteItDown else { return nil }
            return own
        }
    }

    var body: some View {
        ScreenScaffold(title: title) {
            if done {
                Note(systemImage: "checkmark.icloud", text: "Backed up. A new or reset phone signed in to the same iCloud account can restore your key and contacts with your passphrase.")
                    .accessibilityIdentifier("backup.done")
                Button("Done") { dismiss() }.buttonStyle(AccentButtonStyle())
            } else {
                switch mode {
                case .update: updateForm
                case .create, .changePassphrase: chooseForm
                }
                if let error {
                    Text(error).font(.system(size: 14, weight: .semibold))
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(red: 120 / 255, green: 20 / 255, blue: 20 / 255).opacity(0.45), in: .rect(cornerRadius: 16))
                        .accessibilityIdentifier("backup.error")
                }
                Button(action: save) {
                    HStack(spacing: 8) {
                        if working { ProgressView().tint(.white) }
                        Text(mode == .changePassphrase ? "Change passphrase" : "Back up now")
                    }
                }
                .buttonStyle(AccentButtonStyle())
                .disabled(passphrase == nil || working)
                .accessibilityIdentifier("backup.save")
            }
        }
    }

    @ViewBuilder private var updateForm: some View {
        Card(spacing: 10) {
            Text("Your backup passphrase").font(.system(size: 16, weight: .semibold))
            SecureField("", text: $existing, prompt: Text("Passphrase").foregroundStyle(.white.opacity(0.7)))
                .font(.system(size: 16)).textContentType(.password).autocorrectionDisabled().textInputAutocapitalization(.never)
                .fieldStyle()
                .accessibilityLabel("Backup passphrase")
                .accessibilityIdentifier("backup.existing")
            Text("Your contacts and keys are sealed again with the same passphrase and replace the backup in your iCloud.")
                .font(.system(size: 13)).opacity(0.9)
        }
        Button("Forgot it? Choose a new passphrase") { mode = .changePassphrase; error = nil }
            .buttonStyle(SoftButtonStyle())
    }

    @ViewBuilder private var chooseForm: some View {
        Card(spacing: 10) {
            Text("Your backup is locked with a passphrase").font(.system(size: 16, weight: .semibold))
            Text("Your key and contacts are encrypted on this phone before they go to your iCloud. Only this passphrase opens them.")
                .font(.system(size: 14)).lineSpacing(2).opacity(0.95)
            Picker("Passphrase", selection: $choice) {
                ForEach(Choice.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("backup.choice")
        }

        switch choice {
        case .words:
            Card(spacing: 10) {
                Text("Write down these six words").font(.system(size: 16, weight: .semibold))
                Text(words)
                    .font(.system(size: 22, weight: .semibold, design: .monospaced))
                    .lineSpacing(6)
                    .textSelection(.disabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(.black.opacity(0.25), in: .rect(cornerRadius: 14, style: .continuous))
                    .accessibilityIdentifier("backup.words")
                Button("Suggest other words") { words = Passphrase.generate() }
                    .buttonStyle(SoftButtonStyle(height: 40))
                Text("Six random words from a list of 7,776. Type them with spaces between, in this order.")
                    .font(.system(size: 12)).opacity(0.88)
            }
        case .own:
            Card(spacing: 10) {
                Text("Choose a passphrase").font(.system(size: 16, weight: .semibold))
                SecureField("", text: $own, prompt: Text("At least \(Passphrase.minimumLength) characters").foregroundStyle(.white.opacity(0.7)))
                    .font(.system(size: 16)).textContentType(.newPassword).autocorrectionDisabled().textInputAutocapitalization(.never)
                    .fieldStyle()
                    .accessibilityLabel("New passphrase")
                    .accessibilityIdentifier("backup.own")
                SecureField("", text: $ownAgain, prompt: Text("Type it again").foregroundStyle(.white.opacity(0.7)))
                    .font(.system(size: 16)).textContentType(.newPassword).autocorrectionDisabled().textInputAutocapitalization(.never)
                    .fieldStyle()
                    .accessibilityLabel("Passphrase again")
                    .accessibilityIdentifier("backup.ownAgain")
                Text(ownHint).font(.system(size: 12, weight: .semibold)).opacity(0.9)
            }
        }

        Card(spacing: 8) {
            Label("If you lose this passphrase, the backup can't be recovered", systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 16, weight: .semibold))
                .labelStyle(WarningLabelStyle())
            Text("Nobody can reset it or open the backup without it, not even us. Write it on paper and keep it somewhere safe, away from this phone.")
                .font(.system(size: 14)).lineSpacing(2)
            Toggle("I've written down my passphrase", isOn: $wroteItDown)
                .font(.system(size: 15, weight: .semibold))
                .accessibilityIdentifier("backup.wroteItDown")
            Text(mode == .changePassphrase
                 ? "Your backup is sealed again with the new passphrase. The old one stops working."
                 : "This replaces any earlier backup in your iCloud.")
                .font(.system(size: 12)).opacity(0.88)
        }
        .accessibilityElement(children: .contain)
    }

    private var ownHint: String {
        let length = Passphrase.normalized(own).count
        if length < Passphrase.minimumLength { return "\(length) of \(Passphrase.minimumLength) characters" }
        if !ownAgain.isEmpty && Passphrase.normalized(own) != Passphrase.normalized(ownAgain) { return "The two don't match yet" }
        return "Long enough"
    }

    private func save() {
        guard let passphrase, !working else { return }
        working = true
        error = nil
        Task {
            defer { working = false }
            do {
                try await model.backUp(passphrase: passphrase, checkingExisting: mode == .update)
                done = true
            } catch {
                self.error = AppModel.describe(backupError: error)
            }
        }
    }
}

/// Onboarding: restore the key from a backup found in this iCloud account.
struct RestoreBackupCard: View {
    @Environment(AppModel.self) private var model
    @State private var passphrase = ""
    @State private var working = false
    @State private var error: String?
    @State private var confirmingFresh = false

    var body: some View {
        Card(spacing: 10) {
            Label("A backup of your key was found", systemImage: "key.icloud")
                .font(.system(size: 17, weight: .semibold))
            Text("Restore it to keep the same key and contacts: your family won't see a key change, and nobody needs to scan your code again.")
                .font(.system(size: 14)).lineSpacing(2).opacity(0.95)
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
                Text("Restore my key")
            }
        }
        .buttonStyle(AccentButtonStyle())
        .disabled(passphrase.isEmpty || working)
        .accessibilityIdentifier("restore.go")
        Button("Start with a new key instead") { confirmingFresh = true }
            .buttonStyle(SoftButtonStyle())
            .accessibilityIdentifier("restore.skip")
            .confirmationDialog("Start with a new key?", isPresented: $confirmingFresh, titleVisibility: .visible) {
                Button("New key", role: .destructive) { model.skipRestore() }
            } message: {
                Text("Your family will see a key change and need to scan your new code in person. Backing up the new key later replaces the old backup.")
            }
    }

    private func restore() {
        guard !passphrase.isEmpty, !working else { return }
        working = true
        error = nil
        Task {
            defer { working = false }
            do {
                try await model.restoreBackup(passphrase: passphrase)
            } catch {
                self.error = AppModel.describe(backupError: error)
            }
        }
    }
}
