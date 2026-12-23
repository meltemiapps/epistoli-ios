#if DEBUG || DEMO_DATA
import SwiftUI
import EpistoliCore
import KeyExchange
import Messaging

/// UI tests and screenshots only, with `-uitest.peer YES`: a second device of the same person inside
/// this process, on the same loopback folder, so linking can be tested on one simulator or Mac.
/// It has its own Keychain items, wrapping key and database. Never in the shipping archive.
@MainActor @Observable
final class TestPeer {
    static let shared = TestPeer()
    static var isRequested: Bool { UserDefaults.standard.bool(forKey: "uitest.peer") }

    private(set) var model: AppModel?
    private(set) var status = "idle"
    private(set) var digits = ""
    private var link: PhoneLink?

    static let profile = ProfileID(raw: "testpeer")
    /// What it calls itself: a Mac beside a phone, a phone beside a Mac.
    static var device: (name: String, kind: LinkCode.Device) { Platform.deviceKind == .computer ? ("iPhone", .phone) : ("MacBook Air", .computer) }
    /// `-store.shots YES`: no test controls beside the chats list.
    static var isHidden: Bool { UserDefaults.standard.bool(forKey: "store.shots") }

    /// Starts clean.
    private func open() throws -> AppModel {
        try? AppEnvironment.live(profile: Self.profile).eraseFromDevice()
        let model = AppModel(environment: { try AppEnvironment.live(profile: Self.profile) }, profile: Self.profile)
        self.model = model
        digits = ""
        return model
    }

    // MARK: As the new device

    func showCode(_ use: @escaping (String) -> Void) {
        Task {
            do {
                let model = try open()
                let link = try await model.startLink()
                status = "waiting"
                use(link.code.text)
                while true {
                    switch try await link.check() {
                    case .waiting: break
                    case .compare(let digits): self.digits = digits; status = "compare"
                    case .received(let package):
                        try await model.finish(link, package)
                        status = "linked: \(model.contacts.count) contacts, \(model.conversations.count) chats"
                        return
                    }
                    try await Task.sleep(for: .milliseconds(300))
                }
            } catch { status = "stopped: \(error)" }
        }
    }

    // MARK: As the phone

    func scan(_ code: String) {
        Task {
            do {
                let model = try open()
                guard let env = model.env else { return }
                try DemoData.seed(into: env)
                let phone = AppModel(environment: { try AppEnvironment.live(profile: Self.profile) }, profile: Self.profile)
                self.model = phone
                status = "answered"
                let link = try await phone.scan(linkCode: code)
                self.link = link
                digits = link.digits
                status = "compare"
            } catch { status = "stopped: \(error)" }
        }
    }

    func approve() {
        Task {
            guard let link, let model else { return }
            do { try await model.approve(link); model.startReceiving(); status = "linked" } catch { status = "stopped: \(error)" }
        }
    }

    func refuse() {
        Task { await link?.cancel(); status = "refused" }
    }

    // MARK: After linking

    /// Writes in the first one-to-one chat, as if typed on the other device.
    func write(_ text: String) {
        Task {
            guard let model, let chat = model.conversations.first(where: { $0.kind == .direct }) else { return }
            await model.send(text: text, in: chat.id)
            status = "wrote"
        }
    }

    func unlinkOther() {
        Task {
            guard let model, let other = model.currentDevices.first(where: { $0.id != model.thisDevice }) else { return }
            do { try await model.unlink(other); status = "unlinked" } catch { status = "stopped: \(error)" }
        }
    }

    var texts: Int {
        guard let model else { return 0 }
        _ = model.revision
        return model.conversations.reduce(0) { $0 + model.messages(in: $1.id).count }
    }
}

/// Under "Link a device": the new device.
struct TestNewDeviceCard: View {
    let use: (String) -> Void
    private var peer: TestPeer { .shared }

    var body: some View {
        if TestPeer.isRequested {
            VStack(spacing: 6) {
                Button("Use the test device's code") { peer.showCode(use) }.accessibilityIdentifier("peer.code")
                PeerStatus()
            }
            .font(.system(size: 12))
        }
    }
}

/// Under the new device's QR code: the phone.
struct TestPhoneCard: View {
    let code: String
    private var peer: TestPeer { .shared }

    var body: some View {
        if TestPeer.isRequested {
            HStack(spacing: 14) {
                Button("Test phone: scan") { peer.scan(code) }.accessibilityIdentifier("peer.scan")
                Button("approve") { peer.approve() }.accessibilityIdentifier("peer.approve")
                Button("refuse") { peer.refuse() }.accessibilityIdentifier("peer.refuse")
            }
            .font(.system(size: 12))
            PeerStatus()
        }
    }
}

/// On the chats list, after linking.
struct TestPeerBar: View {
    private var peer: TestPeer { .shared }

    var body: some View {
        if TestPeer.isRequested, !TestPeer.isHidden, peer.model != nil {
            VStack(spacing: 6) {
                HStack(spacing: 14) {
                    Button("Other device: write") { peer.write("Written on the other device") }.accessibilityIdentifier("peer.write")
                    Button("unlink this one") { peer.unlinkOther() }.accessibilityIdentifier("peer.unlink")
                }
                PeerStatus()
            }
            .font(.system(size: 12))
        }
    }
}

struct PeerStatus: View {
    private var peer: TestPeer { .shared }

    var body: some View {
        VStack(spacing: 2) {
            Text(peer.status).accessibilityIdentifier("peer.status")
            Text(peer.digits.isEmpty ? "-" : peer.digits).accessibilityIdentifier("peer.digits")
            Text("\(peer.texts) messages, \(peer.model?.unreadTotal ?? 0) unread").accessibilityIdentifier("peer.counts")
        }
        .font(.system(size: 10))
    }
}
#endif
