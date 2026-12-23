# Profiles (version 1.1.0)

A profile is a complete, separate identity in the same app: its own key, name, contacts, chats, backup and appearance. Up to five. Settings › Profiles adds one, and the switcher appears above the chats when there are several.

Code: `Profiles.swift`, `AppEnvironment.live(profile:)`, `ProfilesView.swift`, `CloudKitTransport` (`claimedElsewhere`). Tests: `ProfileTests` (Messaging), `ProfileAppTests`, `UpgradeAppTests`.

## Separation on the device

| | First profile (everything 1.0.0 made) | Further profiles |
|---|---|---|
| Keychain service | the bundle ID, as in 1.0.0 | the bundle ID + `.profile.<random id>` |
| Secure Enclave wrapping key | its own | its own |
| Database and its key | Application Support, as in 1.0.0 | `Application Support/Profiles/<id>/` |
| Appearance and preferences | as in 1.0.0 | their own |
| CloudKit zones for its chats | `c-…` | `p-…` |
| Key backup record | `key-backup`, as in 1.0.0 | `key-backup-<hash>` |

The first profile keeps every 1.0.0 name, so an update changes no key and moves no data. Erasing a profile removes only what is in its column.

## Addresses

A further profile's address is `icloud-profile:` + 128 random bits, not the iCloud user record name. Contacts are invited to its chats with single-use CloudKit share links, because their app can't look a random address up.

**Limit:** version 1.0.0 can read messages from a further profile but can't write to one. Both people need 1.1.0 for a further profile.

## Who can link two profiles

| | Can they tell that two profiles are the same person? |
|---|---|
| **A contact, from what the app sends or shows** | No. The key, mailbox ID, address, name, chat IDs and invitations of two profiles share nothing. `ProfileTests` captures everything the app sends for two profiles and checks this. |
| **A contact who inspects CloudKit itself** | Yes, possibly. CloudKit tells the members of a shared chat which iCloud user owns and joins it. The app never shows or uses this for a further profile, but someone with developer tools who is in a chat with both could compare them. |
| **A contact, about whether this is somebody's only profile** | They can tell it's a further one, from the address type. Not whose. |
| **Apple** | Yes. All profiles use the device's Apple ID, so Apple can see they belong to one account, how many backups there are, and when each is used. It can't read the messages, names or contacts. |
| **Someone with the unlocked device** | Yes. The profiles are listed in the app. There is no separate lock. |

The app says this in plain words when a profile is added and in Settings › Profiles ("All profiles on this device use the same Apple ID…"). Profiles keep family and work apart. They are not anonymity.

## Alerts

iCloud's alert always says "New message". With several profiles, the app replaces it with "New message · <profile>" once iOS or macOS has let it fetch. If it isn't given time to run, the plain alert stays. An alert never names a contact or shows text. The profile's name is therefore visible on the lock screen: choose it with that in mind.

## Linked devices

Each profile is linked separately, from inside that profile. The same key can't be in two profiles on one device.
