import SwiftUI
import Messaging

/// First launch: choose the name shown in "My code" and create the identity key.
/// No demo screen of its own: it uses the chats list header and the demo's form card style.
struct OnboardingView: View {
    @Environment(AppModel.self) private var model
    @State private var name = ""
    @State private var working = false
    @State private var error: String?
    @State private var linking = false
    @State private var lookingForBackup = false
    @State private var backupNote: String?
    @FocusState private var nameFocused: Bool
    @Environment(ProfileManager.self) private var profiles

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(Brand.displayName).font(.system(size: 34, weight: .bold)).kerning(0.2)
                        .accessibilityAddTraits(.isHeader)
                    Text("\(Brand.asciiName) · private family messenger").font(.system(size: 13)).opacity(0.85)
                }
                .padding(.bottom, 6)

                if model.wasUnlinked {
                    Note(systemImage: "iphone.slash", text: "Another of your devices unlinked this one. Your key, contacts and chats were erased from this \(Platform.deviceWord).")
                        .accessibilityIdentifier("onboarding.unlinked")
                }

                if !model.profile.isFirst {
                    Card(spacing: 8) {
                        Text("New profile").font(.system(size: 17, weight: .semibold)).accessibilityIdentifier("onboarding.newProfile")
                        Text("A separate identity with its own key, name, contacts and chats.").font(.system(size: 14)).opacity(0.95)
                    }
                    SharedAppleIDNotice()
                }

                if linking {
                    LinkToPhoneView { linking = false }
                } else if model.foundBackup != nil {
                    RestoreBackupCard()
                    linkButton
                } else {
                    Card {
                        Text("What should your family see?").font(.system(size: 16, weight: .semibold))
                        TextField("", text: $name, prompt: Text("Your name").foregroundStyle(.white.opacity(0.7)))
                            .font(.system(size: 16))
                            .suggestsOwnName()
                            .submitLabel(.done)
                            .focused($nameFocused)
                            .onSubmit(create)
                            .fieldStyle()
                            .accessibilityLabel("Your name")
                            .accessibilityIdentifier("onboarding.name")
                        Text("This name is shown in your code. Your family can rename you on their phones.")
                            .font(.system(size: 13)).opacity(0.9)
                    }

                    Button(action: create) {
                        HStack(spacing: 8) {
                            if working { ProgressView().tint(.white) }
                            Text("Create my key")
                        }
                    }
                    .buttonStyle(AccentButtonStyle())
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || working)
                    .accessibilityIdentifier("onboarding.create")

                    Text("Already using \(Brand.displayName)?").font(.system(size: 13, weight: .semibold)).opacity(0.9)
                        .padding(.horizontal, 6).padding(.top, 4)
                    linkButton
                    Button {
                        lookingForBackup = true
                        backupNote = nil
                        Task {
                            await model.lookForBackup()
                            lookingForBackup = false
                            if model.foundBackup == nil { backupNote = "No backup was found in this iCloud account." }
                        }
                    } label: {
                        HStack(spacing: 8) {
                            if lookingForBackup { ProgressView().tint(.white) }
                            Text("Restore from backup")
                        }
                    }
                    .buttonStyle(SoftButtonStyle())
                    .disabled(lookingForBackup || working)
                    .accessibilityIdentifier("onboarding.restore")
                    if let backupNote {
                        Text(backupNote).font(.system(size: 13, weight: .semibold)).padding(.horizontal, 6)
                            .accessibilityIdentifier("onboarding.noBackup")
                    }
                }

                if !model.profile.isFirst, !linking {
                    Button("Cancel") { profiles.cancelNew(model.profile) }
                        .buttonStyle(SoftButtonStyle())
                        .disabled(working)
                        .accessibilityIdentifier("onboarding.cancel")
                }

                // Below both choices: creating a key and restoring a found backup.
                TermsLine(identifier: "onboarding.terms")

                Card(spacing: 6) {
                    Text("Your key").font(.system(size: 16, weight: .semibold))
                    Text("Your encryption key is made on this device. You can back it up to your own iCloud, locked with a passphrase only you know, so a new phone can keep the same key.")
                        .font(.system(size: 14)).lineSpacing(2).opacity(0.95)
                }

                if let error {
                    Text(error).font(.system(size: 14, weight: .semibold))
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(red: 120 / 255, green: 20 / 255, blue: 20 / 255).opacity(0.45), in: .rect(cornerRadius: 16))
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
        .task { await model.lookForBackup() }
    }

    private var linkButton: some View {
        Button("Link to my phone") { linking = true }
            .buttonStyle(SoftButtonStyle())
            .disabled(working)
            .accessibilityIdentifier("onboarding.link")
    }

    private func create() {
        guard !working else { return }
        working = true
        Task {
            defer { working = false }
            do {
                try await model.createIdentity(name: name)
            } catch TransportError.accountUnavailable {
                error = "Sign in to iCloud in the Settings app first: your messages travel through your own iCloud."
            } catch {
                self.error = "Couldn't create your key: \(error)"
            }
        }
    }
}

/// "By continuing you agree to the Terms", with "Terms" linking to the published terms page.
/// Shown on every first-run screen: create key, "A backup of your key was found", Welcome back.
struct TermsLine: View {
    let identifier: String

    var body: some View {
        Text(Self.line)
            .font(.system(size: 13)).opacity(0.9)
            .tint(.white)
            .frame(maxWidth: .infinity, alignment: .center)
            .accessibilityIdentifier(identifier)
    }

    static var line: AttributedString {
        var line = AttributedString("By continuing you agree to the Terms")
        if let range = line.range(of: "Terms"), let url = URL(string: Brand.string(for: "TermsURL")) {
            line[range].link = url
            line[range].underlineStyle = .single
        }
        return line
    }
}
