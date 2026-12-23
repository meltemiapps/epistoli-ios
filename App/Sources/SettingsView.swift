import PhotosUI
import SwiftUI

/// Settings: Appearance, your key, About.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(Router.self) private var router
    @Environment(ProfileManager.self) private var profiles
    @State private var debugMessage: String?

    var body: some View {
        ScreenScaffold(title: "Settings") {
            VStack(spacing: 0) {
                SettingsRow(title: "Appearance", systemImage: "paintpalette") { router.open(.appearance) }
                    .accessibilityIdentifier("settings.appearance")
                Rectangle().fill(.white.opacity(0.18)).frame(height: 1)
                SettingsRow(title: "Linked devices", systemImage: "laptopcomputer.and.iphone",
                            value: model.currentDevices.count > 1 ? "\(model.currentDevices.count)" : nil) { router.open(.linkedDevices) }
                    .accessibilityIdentifier("settings.devices")
                Rectangle().fill(.white.opacity(0.18)).frame(height: 1)
                SettingsRow(title: "Profiles", systemImage: "person.2",
                            value: profiles.hasSeveral ? profiles.name(of: profiles.active) : nil) { router.open(.profiles) }
                    .accessibilityIdentifier("settings.profiles")
            }
            .glass(22)

            if let identity = model.identity {
                Card(spacing: 10) {
                    Text("Your key").font(.system(size: 16, weight: .semibold))
                    ValueRow(title: "Name", value: identity.displayName)
                    ValueRow(title: "Protected by", value: model.keyProtection)
                        .accessibilityIdentifier("settings.keyprotection")
                    FingerprintView(fingerprint: identity.fingerprint, title: "Your fingerprint")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                    Text("Your key is kept on this device\(model.currentDevices.count > 1 ? " and on the devices you linked" : ""). A backup is encrypted with your passphrase before it goes to your own iCloud; without the passphrase nobody can open it.")
                        .font(.system(size: 12)).opacity(0.88)
                }
                BackupCard()
            }

            #if DEBUG
            if !DemoData.isRequested {
            Card(spacing: 10) {
                Text("Developer (Debug builds only)").font(.system(size: 16, weight: .semibold))
                Button("Simulate new phone") {
                    do {
                        try model.simulateNewPhone()
                        debugMessage = "New key created. Your name and address are unchanged."
                    } catch {
                        debugMessage = "Failed: \(error)"
                    }
                }
                .buttonStyle(SoftButtonStyle(height: 44))
                .accessibilityIdentifier("settings.debug.newphone")
                if let debugMessage { Text(debugMessage).font(.system(size: 13, weight: .semibold)) }
                Text("Replaces your key but keeps your name and address, as a new phone would. Use it to test the key-change warning on another device.")
                    .font(.system(size: 12)).opacity(0.88)
            }
            }
            #endif

            VStack(spacing: 0) {
                HStack {
                    Text("Version").font(.system(size: 16))
                    Spacer()
                    Text(Self.versionString).font(.system(size: 15)).opacity(0.85)
                }
                .padding(.horizontal, 16).frame(minHeight: 50)
                Rectangle().fill(.white.opacity(0.18)).frame(height: 1)
                SettingsRow(title: "Acknowledgements", systemImage: "doc.text") { router.open(.acknowledgements) }
                    .accessibilityIdentifier("settings.acknowledgements")
            }
            .glass(22)
        }
    }

    static var versionString: String {
        let version = Brand.string(for: "CFBundleShortVersionString")
        let build = Brand.string(for: "CFBundleVersion")
        return "\(version) (\(build))"
    }
}

/// Settings › Your key › Backup: status, Back up now, Change passphrase, Restore, Delete backup,
/// Erase key from this device.
struct BackupCard: View {
    @Environment(AppModel.self) private var model
    @Environment(Router.self) private var router
    @State private var confirmingDelete = false
    @State private var confirmingErase = false
    @State private var working = false
    @State private var message: String?

    private var status: (text: String, warning: Bool) {
        switch model.backupStatus {
        case .none: ("Not backed up", true)
        case .upToDate(let date): ("Backed up \(date.formatted(date: .abbreviated, time: .shortened))", false)
        case .outOfDate(let date): ("Out of date: contacts or key changed since \(date.formatted(date: .abbreviated, time: .shortened))", true)
        }
    }

    var body: some View {
        Card(spacing: 10) {
            Text("Backup").font(.system(size: 16, weight: .semibold))
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: status.warning ? "exclamationmark.triangle.fill" : "checkmark.icloud.fill")
                    .foregroundStyle(status.warning ? Color.warning : .white)
                Text(status.text).font(.system(size: 15, weight: .semibold))
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("settings.backup.status")

            if model.backupStatus == .none {
                Button("Back up now…") { router.open(.keyBackup(.create)) }
                    .buttonStyle(AccentButtonStyle(height: 46))
                    .accessibilityIdentifier("settings.backup.create")
            } else {
                Button("Back up now") { router.open(.keyBackup(.update)) }
                    .buttonStyle(AccentButtonStyle(height: 46))
                    .accessibilityIdentifier("settings.backup.update")
                Button("Change passphrase") { router.open(.keyBackup(.changePassphrase)) }
                    .buttonStyle(SoftButtonStyle())
                    .accessibilityIdentifier("settings.backup.change")
                Button("Delete backup…") { confirmingDelete = true }
                    .buttonStyle(DestructiveButtonStyle())
                    .disabled(working)
                    .accessibilityIdentifier("settings.backup.delete")
            }
            Button("Restore from backup…") { router.open(.restoreBackup) }
                .buttonStyle(SoftButtonStyle())
                .accessibilityIdentifier("settings.backup.restore")
            Button("Erase key from this device…") { confirmingErase = true }
                .buttonStyle(DestructiveButtonStyle())
                .disabled(!upToDate || working)
                .accessibilityIdentifier("settings.backup.erase")
            if !upToDate {
                Text("Erasing is possible once your backup is up to date, so your key and contacts can be restored.")
                    .font(.system(size: 12)).opacity(0.88)
            }
            if let message { Text(message).font(.system(size: 13, weight: .semibold)) }
            Text("The backup holds your key, name and contacts with their keys, not your messages. A new or reset phone signed in to the same iCloud account can restore it with your passphrase.")
                .font(.system(size: 12)).opacity(0.88)
        }
        .confirmationDialog("Delete your backup?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete backup", role: .destructive) {
                working = true
                Task {
                    defer { working = false }
                    do {
                        try await model.deleteBackup()
                        message = "Backup deleted from your iCloud."
                    } catch {
                        message = AppModel.describe(backupError: error)
                    }
                }
            }
        } message: {
            Text("It's removed from your iCloud. Your key stays on this phone, but a new phone will get a new key unless you back up again.")
        }
        .confirmationDialog("Erase your key from this device?", isPresented: $confirmingErase, titleVisibility: .visible) {
            Button("Continue", role: .destructive) { router.open(.eraseKey) }
                .accessibilityIdentifier("settings.backup.confirmErase")
        } message: {
            Text("Your key, contacts and chats are deleted from this device. You'll need your backup passphrase to restore them.")
        }
    }

    private var upToDate: Bool {
        if case .upToDate = model.backupStatus { true } else { false }
    }
}

struct SettingsRow: View {
    let title: String
    let systemImage: String
    var value: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: systemImage).font(.system(size: 17)).frame(width: 24)
                Text(title).font(.system(size: 16))
                Spacer()
                if let value { Text(value).font(.system(size: 15)).lineLimit(1).opacity(0.85) }
                Image(systemName: "chevron.right").font(.system(size: 14, weight: .semibold)).opacity(0.6)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 50)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

struct ValueRow: View {
    let title: String
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.system(size: 15)).opacity(0.9)
            Spacer()
            Text(value).font(.system(size: 15, weight: .semibold)).multilineTextAlignment(.trailing)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Settings › Appearance (demo: the Appearance screen).
struct AppearanceView: View {
    @Environment(Appearance.self) private var appearance
    @State private var pickedPhoto: PhotosPickerItem?
    @State private var photoError: String?

    var body: some View {
        ScreenScaffold(title: "Appearance") {
            Card {
                Text("Background").font(.system(size: 16, weight: .semibold))
                Text("Pick a photo, for example the same one as your wallpaper. The glass and accent colour follow it.")
                    .font(.system(size: 13)).lineSpacing(2).opacity(0.9)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4), spacing: 10) {
                    ForEach(BackgroundPreset.allCases) { preset in
                        Swatch(preset: preset, selected: appearance.choice == .preset(preset)) {
                            appearance.select(preset)
                        }
                    }
                }
                // PhotosPicker runs outside the app: no photo library permission is needed, and the
                // app only ever sees the one photo picked.
                let photoLabel = appearance.choice == .photo ? "Choose another photo…" : "Choose from Photos…"
                PhotosPicker(selection: $pickedPhoto, matching: .images, photoLibrary: .shared()) {
                    Text(photoLabel)
                }
                .buttonStyle(GlassButtonStyle())
                .accessibilityIdentifier("appearance.photos")
                if let photoError { Text(photoError).font(.system(size: 13, weight: .semibold)) }
            }

            Card(spacing: 10) {
                Text("Privacy").font(.system(size: 16, weight: .semibold))
                Text(PrivacyCopy.text())
                    .font(.system(size: 14)).lineSpacing(3).opacity(0.95)
            }
        }
        .onChange(of: pickedPhoto) { _, item in
            guard let item else { return }
            Task {
                do {
                    if let data = try await item.loadTransferable(type: Data.self) {
                        try appearance.usePhoto(data)
                        photoError = nil
                    }
                } catch {
                    photoError = "Couldn't use this photo: \(error.localizedDescription)"
                }
                pickedPhoto = nil
            }
        }
    }
}

/// A background swatch: the gradient, label at the bottom, white ring when selected.
struct Swatch: View {
    let preset: BackgroundPreset
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
            Canvas { context, size in preset.gradient.draw(in: &context, size: size) }
                .frame(height: 92)
                .clipShape(shape)
                .overlay(alignment: .bottom) {
                    Text(preset.label).font(.system(size: 11, weight: .semibold)).padding(.bottom, 6)
                }
                .overlay(shape.strokeBorder(.white.opacity(selected ? 1 : 0.4), lineWidth: selected ? 3 : 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(preset.label)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("appearance.\(preset.rawValue)")
    }
}
