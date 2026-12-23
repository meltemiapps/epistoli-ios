import Foundation
import SwiftUI
import EpistoliCore
import Messaging
import SealedCrypto

/// "Report": a pre-filled email to the support address (`SupportEmail`, from
/// `BRAND_SUPPORT_EMAIL` in Config). It goes from the person's own mail app, so they see and can
/// edit everything before sending. No message content is included unless they choose to include
/// it; then it carries the last `messageLimit` messages of the chat, as they appear on this phone.
struct ReportEmail: Equatable {
    static let messageLimit = 20

    let to: String
    let subject: String
    let body: String

    /// What's being reported: a contact, a chat, or both.
    struct Subject {
        var contactName: String?
        var fingerprint: String?
        var chatTitle: String?
    }

    /// One message as it goes into the email.
    struct Line: Equatable {
        var sentAt: Date
        var sender: String
        var text: String

        init(sentAt: Date, sender: String, text: String) {
            self.sentAt = sentAt
            self.sender = sender
            self.text = text
        }

        init(_ message: ChatMessage, name: (TransportAddress) -> String) {
            self.init(sentAt: message.sentAt, sender: name(message.sender), text: ReportEmail.text(of: message.content))
        }
    }

    static func make(to address: String, about subject: Subject, messages: [Line]?, appVersion: String) -> ReportEmail {
        let what = subject.contactName ?? subject.chatTitle ?? "a problem"
        var lines = [
            "I'd like to report \(subject.contactName.map { "a contact, \($0)," } ?? "a chat") in \(Brand.displayName).",
            "",
            "What happened:",
            "",
            "",
            "---",
        ]
        if let name = subject.contactName { lines.append("Contact (as named on my phone): \(name)") }
        if let fingerprint = subject.fingerprint { lines.append("Their key fingerprint: \(fingerprint)") }
        if let title = subject.chatTitle { lines.append("Chat: \(title)") }
        lines.append("App: \(Brand.asciiName) \(appVersion)")
        if let messages {
            lines += ["", "Messages I chose to include (the last \(min(messages.count, messageLimit))):"]
            for message in messages.suffix(messageLimit) {
                let when = message.sentAt.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
                lines.append("[\(when)] \(message.sender): \(message.text)")
            }
        } else {
            lines += ["", "No messages are included."]
        }
        return ReportEmail(to: address, subject: "Report: \(what)", body: lines.joined(separator: "\n"))
    }

    static func text(of content: MessageContent) -> String {
        switch content {
        case .text(let text): text
        case .attachment(let info): "[attachment: \(info.name)]"
        case .pgpSetting(let on): "[PGP turned \(on ? "on" : "off")]"
        case .keyChange: "[key changed]"
        }
    }

    /// A `mailto:` link that opens the person's mail app with everything filled in.
    var url: URL? {
        guard !to.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = to
        components.queryItems = [URLQueryItem(name: "subject", value: subject), URLQueryItem(name: "body", value: body)]
        return components.url
    }
}

/// The Report sheet: says what will be sent, lets the person include recent messages (off by
/// default), then opens their mail app. Nothing is sent from the app itself.
struct ReportSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    var contact: Contact?
    var conversationID: ConversationID?
    @State private var includeMessages = false
    @State private var failed = false

    private var address: String { Brand.string(for: "SupportEmail") }

    private var email: ReportEmail {
        let conversation = conversationID.flatMap(model.conversation)
        let subject = ReportEmail.Subject(contactName: contact?.displayName,
                                          fingerprint: contact.map { Fingerprint(hex: $0.currentKey.fingerprint).grouped },
                                          chatTitle: conversation.map(model.title(of:)))
        let messages = includeMessages
            ? conversationID.map { model.messages(in: $0).map { ReportEmail.Line($0, name: model.name(of:)) } }
            : nil
        return ReportEmail.make(to: address, about: subject, messages: messages, appVersion: SettingsView.versionString)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Report\(contact.map { " \($0.displayName)" } ?? "")").font(.system(size: 28, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                if address.isEmpty {
                    Note(systemImage: "exclamationmark.triangle", text: "Reporting isn't set up in this build. You can still block them.")
                } else {
                    Card(spacing: 10) {
                        Text("This opens an email to \(address) in your mail app. You can read and change it before you send it.")
                            .font(.system(size: 14)).lineSpacing(2)
                        Text("It includes \(contact == nil ? "the chat's name" : "their name as saved on your phone and their key fingerprint") and the app version. No messages are included unless you switch this on:")
                            .font(.system(size: 14)).lineSpacing(2).opacity(0.9)
                        if conversationID != nil {
                            Toggle("Include the last \(ReportEmail.messageLimit) messages", isOn: $includeMessages)
                                .font(.system(size: 15, weight: .semibold))
                                .accessibilityIdentifier("report.includeMessages")
                            if includeMessages {
                                Text("They're copied into the email as plain text, so whoever reads the report can read them.")
                                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.warning)
                            }
                        }
                    }
                    Button("Write email") {
                        guard let url = email.url else { failed = true; return }
                        openURL(url) { accepted in
                            if accepted { dismiss() } else { failed = true }
                        }
                    }
                    .buttonStyle(AccentButtonStyle())
                    .accessibilityIdentifier("report.write")
                    if failed {
                        Text("No mail app could open the email. Write to \(address) instead.")
                            .font(.system(size: 13, weight: .semibold))
                    }
                }
                if let contact, !contact.isBlocked {
                    Button("Block \(contact.displayName) too") {
                        try? model.setBlocked(contact, true)
                    }
                    .buttonStyle(DestructiveButtonStyle())
                    .accessibilityIdentifier("report.block")
                }
                Button("Cancel") { dismiss() }.buttonStyle(SoftButtonStyle())
            }
            .padding(16)
        }
        .appScreen()
        .presentationDetents([.large])
    }
}
