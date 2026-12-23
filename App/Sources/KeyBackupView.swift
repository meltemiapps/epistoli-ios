import SwiftUI
import KeyExchange

/// Settings › Your key › Back up now / Change passphrase. The passphrase is used once, to seal the
/// backup, and never stored: not in the Keychain, not on disk, not in iCloud. A new passphrase is
/// typed again from the written copy ("Check your words") before anything goes to iCloud.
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
    @State private var existing = ""
    /// The chosen passphrase while "Check your words" asks for it again.
    @State private var checking: String?
    @State private var check = ""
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
            guard Passphrase.isAcceptable(own), wroteItDown else { return nil }
            return own
        }
    }

    var body: some View {
        ScreenScaffold(title: title) {
            if done {
                Note(systemImage: "checkmark.icloud", text: "Backed up. A new or reset phone signed in to the same iCloud account can restore your key and contacts with your passphrase.")
                    .accessibilityIdentifier("backup.done")
                Button("Done") { dismiss() }.buttonStyle(AccentButtonStyle())
            } else if let chosen = checking {
                checkForm
                errorNote
                Button { save(chosen) } label: {
                    HStack(spacing: 8) {
                        if working { ProgressView().tint(.white) }
                        Text(mode == .changePassphrase ? "Check and change passphrase" : "Check and back up")
                    }
                }
                .buttonStyle(AccentButtonStyle())
                .disabled(check.isEmpty || working)
                .accessibilityIdentifier("backup.checkSave")
                Button("Back") { checking = nil; check = ""; error = nil }
                    .buttonStyle(SoftButtonStyle())
                    .disabled(working)
                    .accessibilityIdentifier("backup.checkBack")
            } else {
                switch mode {
                case .update: updateForm
                case .create, .changePassphrase: chooseForm
                }
                errorNote
                Button(action: next) {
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

    @ViewBuilder private var errorNote: some View {
        if let error {
            Text(error).font(.system(size: 14, weight: .semibold))
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(red: 120 / 255, green: 20 / 255, blue: 20 / 255).opacity(0.45), in: .rect(cornerRadius: 16))
                .accessibilityIdentifier("backup.error")
        }
    }

    @ViewBuilder private var checkForm: some View {
        Card(spacing: 10) {
            Text("Check your words").font(.system(size: 16, weight: .semibold))
            Text("Type your passphrase again from what you wrote down, not from memory. Nothing is backed up until it matches.")
                .font(.system(size: 14)).lineSpacing(2).opacity(0.95)
            PassphraseField(prompt: "Your passphrase", text: $check, identifier: "backup.check",
                            accessibilityLabel: "Passphrase again", onSubmit: { if let chosen = checking { save(chosen) } })
            Text(checking.map(Passphrase.isWordPassphrase) == true
                 ? "Capitals, extra spaces and hyphens between the words don't matter."
                 : "Your own passphrase must match exactly, including capitals.")
                .font(.system(size: 12)).opacity(0.88)
        }
    }

    @ViewBuilder private var updateForm: some View {
        Card(spacing: 10) {
            Text("Your backup passphrase").font(.system(size: 16, weight: .semibold))
            PassphraseField(prompt: "Passphrase", text: $existing, identifier: "backup.existing", accessibilityLabel: "Backup passphrase")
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
                Text("Six random words from a list of 7,776. Type them in this order; capitals and extra spaces don't matter.")
                    .font(.system(size: 12)).opacity(0.88)
            }
        case .own:
            Card(spacing: 10) {
                Text("Choose a passphrase").font(.system(size: 16, weight: .semibold))
                PassphraseField(prompt: "At least \(Passphrase.minimumLength) characters", text: $own, isNew: true,
                                identifier: "backup.own", accessibilityLabel: "New passphrase")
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
        return "Long enough"
    }

    /// Back up now with the existing passphrase saves at once (it must open the backup in iCloud);
    /// a new passphrase goes to "Check your words" first.
    private func next() {
        guard let passphrase, !working else { return }
        error = nil
        if mode == .update { save(passphrase) } else { check = ""; checking = passphrase }
    }

    private func save(_ passphrase: String) {
        guard !working else { return }
        if checking != nil, !Passphrase.matches(check, passphrase) {
            error = "That doesn't match the passphrase you chose. Compare it with your written copy word by word, or go back and look again."
            return
        }
        working = true
        error = nil
        Task {
            defer { working = false }
            do {
                try await model.backUp(passphrase: passphrase, checkingExisting: mode == .update, replacing: mode == .changePassphrase)
                done = true
                checking = nil
            } catch {
                self.error = AppModel.describe(backupError: error)
                if case ProfileError.backedUpElsewhere = error { mode = .update; checking = nil }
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
            PassphraseField(prompt: "Backup passphrase", text: $passphrase, identifier: "restore.passphrase",
                            accessibilityLabel: "Backup passphrase", onSubmit: restore)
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
        .confirmationDialog("Which profile?", isPresented: Binding(get: { !model.restoreChoices.isEmpty }, set: { if !$0 { model.cancelRestoreChoice() } }),
                            titleVisibility: .visible) {
            ForEach(model.restoreChoices, id: \.address) { contents in
                Button(contents.displayName) {
                    do { try model.restore(contents) } catch { self.error = AppModel.describe(backupError: error) }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This passphrase opens the backups of more than one profile. You can add the others later under Settings › Profiles.")
        }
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
