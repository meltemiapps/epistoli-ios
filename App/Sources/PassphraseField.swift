import SwiftUI
#if os(iOS)
import UIKit
#endif
import KeyExchange

/// Every backup passphrase field: create, change, check, Back up now, and the three restores
/// (onboarding, Welcome back, Settings). iOS must not change what is typed, so autocorrect,
/// autocapitalisation, spell-check, smart quotes, smart dashes and smart insert are off. SwiftUI
/// has no modifiers for the last four, hence the UIKit field. While six list words are typed,
/// words not in the list are named under the field.
struct PassphraseField: View {
    let prompt: String
    @Binding var text: String
    var isNew = false
    let identifier: String
    let accessibilityLabel: String
    var onSubmit: (() -> Void)? = nil
    @State private var revealed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                PassphraseTextField(prompt: prompt, text: $text, secure: !revealed, isNew: isNew,
                                    identifier: identifier, accessibilityLabel: accessibilityLabel, onSubmit: onSubmit)
                Button { revealed.toggle() } label: {
                    Image(systemName: revealed ? "eye.slash" : "eye").font(.system(size: 15, weight: .semibold))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(revealed ? "Hide passphrase" : "Show passphrase")
                .accessibilityIdentifier("\(identifier).reveal")
            }
            .fieldStyle()
            if let hint = Self.unrecognizedHint(text) {
                Label(hint, systemImage: "exclamationmark.circle")
                    .font(.system(size: 12, weight: .semibold))
                    .accessibilityIdentifier("\(identifier).unrecognized")
            }
        }
    }

    /// "Word 3 isn't in the word list", or `nil` when every word so far is.
    static func unrecognizedHint(_ text: String) -> String? {
        let marked = Passphrase.unrecognizedWords(in: text)
        guard !marked.isEmpty else { return nil }
        if marked.count == 1 { return "Word \(marked[0]) isn't in the word list. Check its spelling." }
        let list = marked.dropLast().map(String.init).joined(separator: ", ") + " and \(marked.last!)"
        return "Words \(list) aren't in the word list. Check their spelling."
    }
}

#if os(macOS)
/// The Mac doesn't rewrite what is typed in a secure field; the revealed one turns correction off.
private struct PassphraseTextField: View {
    let prompt: String
    @Binding var text: String
    let secure: Bool
    let isNew: Bool
    let identifier: String
    let accessibilityLabel: String
    let onSubmit: (() -> Void)?

    var body: some View {
        let label = Text(prompt).foregroundStyle(.white.opacity(0.7))
        Group {
            if secure { SecureField("", text: $text, prompt: label) } else { TextField("", text: $text, prompt: label).autocorrectionDisabled() }
        }
        .textFieldStyle(.plain)
        .font(.system(size: 16))
        .onSubmit { onSubmit?() }
        .accessibilityLabel(accessibilityLabel)
        .accessibilityIdentifier(identifier)
    }
}
#else
/// A `UITextField` with every iOS text substitution turned off.
private struct PassphraseTextField: UIViewRepresentable {
    let prompt: String
    @Binding var text: String
    let secure: Bool
    let isNew: Bool
    let identifier: String
    let accessibilityLabel: String
    let onSubmit: (() -> Void)?

    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.spellCheckingType = .no
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.smartInsertDeleteType = .no
        field.inlinePredictionType = .no
        field.textContentType = isNew ? .newPassword : .password
        field.font = .systemFont(ofSize: 16)
        field.textColor = .white
        field.tintColor = .white
        field.attributedPlaceholder = NSAttributedString(string: prompt, attributes: [.foregroundColor: UIColor.white.withAlphaComponent(0.7)])
        field.returnKeyType = onSubmit == nil ? .done : .go
        field.accessibilityIdentifier = identifier
        field.accessibilityLabel = accessibilityLabel
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) {
        context.coordinator.parent = self
        if field.text != text { field.text = text }
        if field.isSecureTextEntry != secure {
            field.isSecureTextEntry = secure
            // Switching secure entry can drop the text on the next keystroke; set it again.
            field.text = text
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: PassphraseTextField
        init(_ parent: PassphraseTextField) { self.parent = parent }

        @objc func changed(_ field: UITextField) { parent.text = field.text ?? "" }

        func textFieldShouldReturn(_ field: UITextField) -> Bool {
            if let onSubmit = parent.onSubmit { onSubmit() } else { field.resignFirstResponder() }
            return true
        }
    }
}
#endif
