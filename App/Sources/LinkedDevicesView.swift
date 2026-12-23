@preconcurrency import AVFoundation
import SwiftUI
import EpistoliCore
import KeyExchange
import Messaging

// Linking (docs/LINKED_DEVICES.md): the new device shows a QR code, the phone scans it, both show
// the same six digits, and the person approves on the phone.

// MARK: The new device

/// First screen › Link to my phone.
struct LinkToPhoneView: View {
    @Environment(AppModel.self) private var model
    let cancel: () -> Void
    @State private var link: NewDeviceLink?
    @State private var step: NewDeviceLink.Step = .waiting
    @State private var error: String?
    /// A new code is made each time this changes.
    @State private var attempt = 0

    var body: some View {
        Card(spacing: 10) {
            Text("Link to my phone").font(.system(size: 17, weight: .semibold))
                .accessibilityIdentifier("link.title")
            Text("On your phone, open \(Brand.displayName) › Settings › Linked devices › Link a device, and scan this code.")
                .font(.system(size: 14)).lineSpacing(2).opacity(0.95)
            Text("Both devices must be signed in to the same Apple ID.")
                .font(.system(size: 14, weight: .semibold))
        }

        if let error {
            ErrorBanner(text: error).accessibilityIdentifier("link.error")
            Button("Show a new code") { attempt += 1 }
                .buttonStyle(AccentButtonStyle())
                .accessibilityIdentifier("link.retry")
        } else if let link {
            switch step {
            case .waiting:
                Card(spacing: 14, padding: 20, radius: 28, alignment: .center) {
                    QRCodeImage(text: link.code.text, label: "Linking code for your phone to scan")
                        .padding(12)
                        .background(.white, in: .rect(cornerRadius: 20, style: .continuous))
                        .frame(maxWidth: 300)
                        .accessibilityIdentifier("link.qr")
                    Text("Works once, for ten minutes. It holds no secret: only your phone's approval sends your key.")
                        .font(.system(size: 13)).multilineTextAlignment(.center).opacity(0.92)
                    Button("Copy code as text") { Platform.copy(link.code.text) }
                        .buttonStyle(SoftButtonStyle(height: 40))
                        .accessibilityIdentifier("link.copy")
                }
            case .compare(let digits):
                DigitsCard(digits: digits, text: "Check that your phone shows the same number, then approve there. If the numbers differ, cancel on the phone.")
            case .received:
                Card { HStack(spacing: 10) { ProgressView().tint(.white); Text("Setting up this \(Platform.deviceWord)…") } }
            }
            #if DEBUG || DEMO_DATA
            TestPhoneCard(code: link.code.text)
            #endif
        } else {
            Card { HStack(spacing: 10) { ProgressView().tint(.white); Text("Making a code…") } }
        }

        Button("Back", action: cancel)
            .buttonStyle(SoftButtonStyle())
            .accessibilityIdentifier("link.back")
            .task(id: attempt) { await run() }
    }

    private func run() async {
        error = nil
        step = .waiting
        link = nil
        do {
            let link = try await model.startLink()
            self.link = link
            // Leaving the screen cancels the task; the code is then useless.
            defer { if Task.isCancelled { Task { await link.cancel() } } }
            var failures = 0, package: LinkPackage?
            while !Task.isCancelled, package == nil {
                do {
                    let now = try await link.check()
                    failures = 0
                    step = now
                    if case .received(let received) = now { package = received; break }
                } catch let error as LinkError {
                    throw error
                } catch {
                    // A lost connection for a moment is no reason to start again.
                    failures += 1
                    if failures > 5 { throw error }
                }
                try await Task.sleep(for: .seconds(1.5))
            }
            if let package { try await model.finish(link, package) }
        } catch is CancellationError {
        } catch {
            // This code is finished: nothing sealed for it may stay in iCloud.
            await link?.cancel()
            self.error = AppModel.describe(linkError: error)
        }
    }
}

struct DigitsCard: View {
    let digits: String
    let text: String

    var body: some View {
        Card(spacing: 12, padding: 20, radius: 28, alignment: .center) {
            Text(digits).font(.system(size: 44, weight: .bold, design: .monospaced)).minimumScaleFactor(0.6).lineLimit(1)
                .accessibilityLabel(digits.map(String.init).joined(separator: " "))
                .accessibilityValue(digits)
                .accessibilityIdentifier("link.digits")
            Text(text).font(.system(size: 14)).lineSpacing(2).multilineTextAlignment(.center).opacity(0.95)
        }
    }
}

// MARK: The phone

/// Settings › Linked devices.
struct LinkedDevicesView: View {
    @Environment(AppModel.self) private var model
    @Environment(Router.self) private var router
    @State private var unlinking: LinkedDevice?
    @State private var confirmingKeyChange = false
    @State private var working = false
    @State private var message: String?
    @State private var error: String?

    var body: some View {
        ScreenScaffold(title: "Linked devices") {
            Card(spacing: 10) {
                Text("Use the same key, contacts and chats on your Mac, iPad or another iPhone.")
                    .font(.system(size: 14)).lineSpacing(2).opacity(0.95)
                Text("Every device must be signed in to the same Apple ID.").font(.system(size: 14, weight: .semibold))
                Button("Link a device") { router.open(.linkDevice) }
                    .buttonStyle(AccentButtonStyle(height: 46))
                    .accessibilityIdentifier("devices.link")
            }

            let devices = model.currentDevices
            if devices.count > 1 {
                VStack(spacing: 0) {
                    ForEach(Array(devices.enumerated()), id: \.element.id) { index, device in
                        row(device)
                        if index < devices.count - 1 { Rectangle().fill(.white.opacity(0.18)).frame(height: 1) }
                    }
                }
                .glass(22)
            } else {
                Text("No other devices are linked.").font(.system(size: 14)).opacity(0.9).padding(.horizontal, 6)
                    .accessibilityIdentifier("devices.none")
            }

            if model.syncTooLarge, devices.count > 1 {
                Note(systemImage: "exclamationmark.triangle", text: "Your contacts have grown too large to share, so changes made here don't reach your other devices. Deleting contacts you don't need puts this right. Messages still arrive.")
            }
            if let message { Note(systemImage: "checkmark.circle", text: message).accessibilityIdentifier("devices.message") }
            if let error { ErrorBanner(text: error).accessibilityIdentifier("devices.error") }

            if devices.count > 1 || message == nil {
                Card(spacing: 10) {
                    Label("Lost or stolen device?", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 16, weight: .semibold)).labelStyle(WarningLabelStyle())
                    Text("Unlinking asks a device to erase your key and chats the next time it's online. A device that stays offline, or that someone has tampered with, keeps your key and could go on reading new messages. Only a new key stops that.")
                        .font(.system(size: 14)).lineSpacing(2)
                    Button("Unlink all and change my key…") { confirmingKeyChange = true }
                        .buttonStyle(DestructiveButtonStyle())
                        .disabled(working)
                        .accessibilityIdentifier("devices.changeKey")
                    Text("Also remove the lost device from your Apple ID in the Settings app.")
                        .font(.system(size: 12)).opacity(0.88)
                }
            }
        }
        .confirmationDialog("Unlink \(unlinking?.name ?? "")?", isPresented: Binding(get: { unlinking != nil }, set: { if !$0 { unlinking = nil } }),
                            titleVisibility: .visible, presenting: unlinking) { device in
            Button("Unlink", role: .destructive) { perform("\(device.name) is unlinked. It erases your key and chats when it's next online.") { try await model.unlink(device) } }
                .accessibilityIdentifier("devices.confirmUnlink")
        } message: { _ in
            Text("It erases your key, contacts and chats when it next reaches iCloud. Until then it can still read new messages. If it's lost or stolen, change your key instead.")
        }
        .confirmationDialog("Change your key?", isPresented: $confirmingKeyChange, titleVisibility: .visible) {
            Button("Unlink all and change my key", role: .destructive) {
                perform("Your key has changed and every other device is unlinked. Link the ones you still have again, and make a new backup.") {
                    try await model.unlinkAllAndChangeKey()
                }
            }
            .accessibilityIdentifier("devices.confirmChangeKey")
        } message: {
            Text("Other devices can't read messages sent with your new key. Your contacts are told and see a key change until they scan your new code in person. Contacts who haven't updated to version 1.1 can't read your messages until they scan it. Messages that were sent before can't be taken back from the lost device.")
        }
    }

    private func row(_ device: LinkedDevice) -> some View {
        let isThis = device.id == model.thisDevice
        return HStack(spacing: 12) {
            Image(systemName: device.kind == .computer ? "macbook" : device.kind == .tablet ? "ipad" : "iphone").font(.system(size: 20)).frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(device.name).font(.system(size: 16, weight: .semibold)).lineLimit(1)
                Text(isThis ? "This device" : "Linked \(Date(timeIntervalSince1970: device.linkedAt).formatted(date: .abbreviated, time: .shortened))")
                    .font(.system(size: 13)).opacity(0.88)
            }
            Spacer(minLength: 0)
            if !isThis {
                Button("Unlink…") { unlinking = device }
                    .font(.system(size: 14, weight: .semibold))
                    .padding(.horizontal, 12).frame(height: 34)
                    .glass(14, tint: GlassSurface.nestedTint)
                    .buttonStyle(.plain)
                    .disabled(working)
                    .accessibilityLabel("Unlink \(device.name)")
                    .accessibilityIdentifier("devices.unlink")
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("devices.row")
    }

    private func perform(_ done: String, _ action: @escaping @MainActor () async throws -> Void) {
        working = true
        error = nil
        message = nil
        Task {
            defer { working = false }
            do { try await action(); message = done } catch { self.error = "Nothing was changed. " + AppModel.describe(linkError: error) }
        }
    }
}

/// Settings › Linked devices › Link a device: scan, compare, approve.
struct LinkDeviceView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var pasted = ""
    @State private var link: PhoneLink?
    @State private var working = false
    @State private var done = false
    /// The key was sent, but the new device hasn't said that it's ready.
    @State private var unconfirmed = false
    @State private var scanning: Task<Void, Never>?
    @State private var error: String?

    var body: some View {
        ScreenScaffold(title: "Link a device") {
            if unconfirmed, let link {
                Note(systemImage: "clock", text: "Your key was sent, but \(link.code.deviceName) hasn't answered yet. If your chats don't appear on it in a minute, unlink it in Linked devices and start again.")
                    .accessibilityIdentifier("linkdevice.unconfirmed")
                Button("Done") { dismiss() }.buttonStyle(AccentButtonStyle()).accessibilityIdentifier("linkdevice.finish")
            } else if done, let link {
                Note(systemImage: "checkmark.circle", text: "\(link.code.deviceName) is linked. Your chats and contacts now stay in step on both devices.")
                    .accessibilityIdentifier("linkdevice.done")
                Button("Done") { dismiss() }.buttonStyle(AccentButtonStyle()).accessibilityIdentifier("linkdevice.finish")
            } else if let link {
                Card(spacing: 6) {
                    Text("Link “\(link.code.deviceName)”?").font(.system(size: 20, weight: .bold))
                        .accessibilityIdentifier("linkdevice.name")
                    Text("It gets your private key, your contacts and your messages, and can read and write as you.")
                        .font(.system(size: 14)).lineSpacing(2).opacity(0.95)
                }
                DigitsCard(digits: link.digits, text: "Does the new device show exactly this number? If not, don't approve: someone else may be answering.")
                Button { approve(link) } label: {
                    HStack(spacing: 8) {
                        if working { ProgressView().tint(.white) }
                        Text("The numbers match: link it")
                    }
                }
                .buttonStyle(AccentButtonStyle())
                .disabled(working)
                .accessibilityIdentifier("linkdevice.approve")
                Button("They don't match") {
                    self.link = nil
                    error = "Nothing was sent. Show a new code on the new device and scan it again."
                    Task { await link.cancel() }
                }
                .buttonStyle(DestructiveButtonStyle())
                .disabled(working)
                .accessibilityIdentifier("linkdevice.refuse")
            } else {
                Card(spacing: 14, padding: 20, radius: 28, alignment: .center) {
                    CameraTile { start($0) }
                    Text("On the new device, open \(Brand.displayName), choose “Link to my phone” and point this camera at the code.")
                        .font(.system(size: 14)).multilineTextAlignment(.center).opacity(0.95)
                    Text("Only link a device that's yours and in front of you.")
                        .font(.system(size: 13, weight: .semibold)).multilineTextAlignment(.center)
                }
                Card {
                    Text("Or paste the code").font(.system(size: 16, weight: .semibold))
                    TextField("", text: $pasted, prompt: Text("LINK:…").foregroundStyle(.white.opacity(0.7)), axis: .vertical)
                        .lineLimit(2...5)
                        .font(.system(size: 12, design: .monospaced))
                        .typesCapitals()
                        .autocorrectionDisabled()
                        .fieldStyle()
                        .accessibilityLabel("Linking code")
                        .accessibilityIdentifier("linkdevice.field")
                    Button { start(pasted) } label: {
                        HStack(spacing: 8) { if working { ProgressView().tint(.white) }; Text("Check code") }
                    }
                    .buttonStyle(AccentButtonStyle(height: 44))
                    .disabled(pasted.isEmpty || working)
                    .accessibilityIdentifier("linkdevice.check")
                }
            }
            if let error { ErrorBanner(text: error).accessibilityIdentifier("linkdevice.error") }
            #if DEBUG || DEMO_DATA
            TestNewDeviceCard { pasted = $0; start($0) }
            #endif
        }
        // Leaving without approving tells the new device to stop waiting.
        .onDisappear {
            scanning?.cancel()
            if let link, !done, !unconfirmed, !working { Task { await link.cancel() } }
        }
    }

    private func start(_ text: String) {
        guard !working, link == nil else { return }
        working = true
        error = nil
        scanning = Task {
            defer { working = false }
            do { link = try await model.scan(linkCode: text) } catch { self.error = AppModel.describe(linkError: error) }
        }
    }

    private func approve(_ link: PhoneLink) {
        working = true
        error = nil
        Task {
            defer { working = false }
            do { if try await model.approve(link) { done = true } else { unconfirmed = true } } catch {
                self.error = AppModel.describe(linkError: error)
                self.link = nil
            }
        }
    }
}
