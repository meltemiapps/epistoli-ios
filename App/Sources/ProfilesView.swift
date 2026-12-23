import SwiftUI
import EpistoliCore

/// Shown wherever profiles are managed: what separate profiles do and don't hide.
struct SharedAppleIDNotice: View {
    static let text = "All profiles on this device use the same Apple ID. The app sends your contacts nothing that connects one profile to another, but Apple can see that they belong to one account, and someone with technical tools who is in chats with two of your profiles could find out that both use the same iCloud account."

    var body: some View {
        Note(systemImage: "info.circle", text: Self.text).accessibilityIdentifier("profiles.notice")
    }
}

/// Settings › Profiles.
struct ProfilesView: View {
    @Environment(ProfileManager.self) private var profiles
    @State private var error: String?

    var body: some View {
        ScreenScaffold(title: "Profiles") {
            VStack(spacing: 0) {
                ForEach(Array(profiles.entries.enumerated()), id: \.element.id) { index, entry in
                    Button { profiles.activate(entry.id) } label: {
                        HStack(spacing: 12) {
                            Avatar(name: profiles.name(of: entry), size: 40)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(profiles.name(of: entry)).font(.system(size: 16, weight: .semibold)).lineLimit(1)
                                Text(entry.id.isFirst ? "Main profile" : "Separate key, contacts and chats").font(.system(size: 13)).opacity(0.88)
                            }
                            Spacer(minLength: 0)
                            if entry.model.unreadTotal > 0, entry.id != profiles.activeID { UnreadBadge(count: entry.model.unreadTotal) }
                            if entry.id == profiles.activeID { Image(systemName: "checkmark").font(.system(size: 16, weight: .bold)) }
                        }
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(entry.id == profiles.activeID ? .isSelected : [])
                    .accessibilityIdentifier("profiles.row.\(profiles.name(of: entry))")
                    if index < profiles.entries.count - 1 { Rectangle().fill(.white.opacity(0.18)).frame(height: 1) }
                }
            }
            .glass(22)

            Button("Add a profile") {
                do { try profiles.add() } catch { self.error = "Couldn't add a profile: \(error.localizedDescription)" }
            }
            .buttonStyle(AccentButtonStyle())
            .disabled(!profiles.canAdd)
            .accessibilityIdentifier("profiles.add")
            Text(profiles.canAdd ? "Each profile has its own key, name, contacts, chats, backup and background. Up to \(ProfileManager.limit)."
                                 : "You have the most profiles this app allows, \(ProfileManager.limit).")
                .font(.system(size: 12)).opacity(0.88).padding(.horizontal, 6)

            SharedAppleIDNotice()
            Note(systemImage: "arrow.uturn.backward.circle",
                 text: "People you message from an added profile need version 1.1 or later to write back. To remove an added profile, switch to it, back it up and use Settings › Backup › Erase key from this device.")
            if let error { ErrorBanner(text: error) }
        }
    }
}

/// The name under the title on the chats list, when there is more than one profile: a menu to
/// switch between them.
struct ProfileSwitcher: View {
    @Environment(ProfileManager.self) private var profiles
    @Environment(Router.self) private var router

    var body: some View {
        let others = profiles.entries.filter { $0.id != profiles.activeID }.reduce(0) { $0 + $1.model.unreadTotal }
        Menu {
            ForEach(profiles.entries) { entry in
                Button { profiles.activate(entry.id) } label: {
                    let unread = entry.model.unreadTotal
                    Label(profiles.name(of: entry) + (unread > 0 ? " (\(unread))" : ""), systemImage: entry.id == profiles.activeID ? "checkmark" : "person.crop.circle")
                }
                .accessibilityIdentifier("switcher.\(profiles.name(of: entry))")
            }
            Divider()
            Button("Manage profiles…", systemImage: "person.2") { router.open(.profiles) }
        } label: {
            HStack(spacing: 6) {
                Text(profiles.name(of: profiles.active)).lineLimit(1)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .bold))
                if others > 0 { UnreadBadge(count: others) }
            }
            .font(.system(size: 14, weight: .semibold))
            .padding(.horizontal, 12).frame(height: 32)
            .glass(16, tint: GlassSurface.nestedTint)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Profile: \(profiles.name(of: profiles.active))")
        .accessibilityIdentifier("chats.profile")
    }
}

struct UnreadBadge: View {
    let count: Int

    var body: some View {
        Text(count > 99 ? "99+" : "\(count)").font(.system(size: 12, weight: .bold)).monospacedDigit()
            .foregroundStyle(Color.badgeText)
            .padding(.horizontal, 6).frame(minWidth: 20, minHeight: 20)
            .background(.white, in: .capsule)
            .accessibilityLabel("\(count) unread")
    }
}
