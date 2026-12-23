# App Store listing: Epistoli 1.1.0

British English. Character counts are checked by `scripts/listing_check.py`. App Store Connect counts characters, not bytes, and Greek letters count as one each.

## Name and subtitle

| Field | Text | Limit |
|---|---|---|
| Name | Epistoli: Family Messenger | 30 |
| Subtitle | Encrypted chats, no accounts | 30 |

The home-screen name stays **Επιστολή** (`CFBundleDisplayName`). The App Store name uses the Latin spelling so it can be searched for and typed on any keyboard.

## Promotional text (170)

Now on Mac too. Link your iPhone, iPad and Mac with a QR code, and keep family and work apart with profiles. End-to-end encrypted. No accounts, no ads.

## Description (4,000)

Epistoli (Επιστολή, "letter" in Greek) is a private messenger for families and close friends.

There's nothing to sign up for: no account, phone number or email address. You add someone by scanning the QR code on their phone, in person. That way you both know the key you've saved really belongs to the person in front of you.

PRIVATE BY DESIGN
• Messages, photos and files are encrypted end to end with OpenPGP before they leave your device.
• Your key is made on your own device and protected by its Secure Enclave.
• Chats are delivered through Apple's iCloud. We don't run servers, and we can't read your messages.
• No accounts, analytics, advertising or tracking. We collect no data.

MADE FOR FAMILIES
• One-to-one chats and family groups of up to 32 people.
• Share photos and files up to 25 MB.
• Each contact shows whether you've checked their key in person.
• If someone's key changes, Epistoli warns you before you write to them.
• Greek and English work side by side, in names and messages alike.

ON ALL YOUR DEVICES
• Use the same chats on iPhone, iPad and Mac. The new device shows a QR code, your phone scans it, and you compare six digits.
• Messages, read marks, contacts and blocks stay in step through your own iCloud.
• Unlink a device at any time. If one is lost, change your key so that it can't read new messages.

SEPARATE PROFILES
• Keep family, work or a club apart: each profile has its own key, name, contacts, chats, backup and look.
• Alerts say which profile they're for.
• All profiles use your device's Apple ID, so Apple can see they belong to one account.

KEEP YOUR KEY SAFE
• Back up your key and contacts with six words that you write down.
• The backup is encrypted on your device before it goes to your own iCloud. Nobody can open it without your words, not even us.
• On a new phone, or after reinstalling, restore with the same six words. Your family sees no key change.

IN YOUR CONTROL
• Block anyone in one tap. Their messages are quietly dropped.
• Report a problem from any chat or contact. A pre-filled email opens in your own mail app, and you see everything before you send it.
• Erase your key from the device whenever you like, and delete your data in iCloud settings.

Epistoli needs iOS 26, iPadOS 26 or macOS 26 or later and an iCloud account. Linked devices must use the same Apple ID. Everyone you chat with needs Epistoli on their own iPhone, iPad or Mac.

Privacy policy: https://meltemiapps.github.io/epistoli-ios/privacy.html

## What's New (4,000)

```
Epistoli is now on the Mac, and on all your devices at once.

• Mac app: your chats in a window, with keyboard shortcuts and drag and drop for photos and files.
• Linked devices: scan a QR code to use the same key, contacts and chats on your iPhone, iPad and Mac.
• Lost a device? Unlink everything and change your key in one step.
• Profiles: keep separate identities, each with its own key, contacts, chats, backup and look.
• Unread marks in the chats list.

Your key, contacts and chats stay as they are when you update. To link devices or write to an added profile, everyone involved needs version 1.1.
```

## Keywords (100)

```
private,pgp,openpgp,secure,greek,qr,icloud,e2ee,privacy,messages,group,photos,safe,grandparents,kids
```

Comma-separated with no spaces. Words already in the name or subtitle (family, messenger, encrypted, chats, accounts) are left out because App Store search indexes those anyway.

## Category, price, URLs

| Field | Value |
|---|---|
| Primary category | Social Networking |
| Secondary category | (none) |
| Price | Free (no in-app purchases) |
| Support URL | https://meltemiapps.github.io/epistoli-ios/support.html |
| Privacy Policy URL | https://meltemiapps.github.io/epistoli-ios/privacy.html |
| Marketing URL | https://meltemiapps.github.io/epistoli-ios/ |
| Copyright | 2026 Meltemi Apps |
| Platforms | iOS (iPhone, iPad) and macOS, one app record and one bundle ID |
| Contact email (App Review) | support@meltemiapps.co.uk |

## Age rating answers

These are the answers for App Store Connect › App Information › Age Rating. App Store Connect works out the rating from them, so check the rating it shows before submitting.

| Question | Answer |
|---|---|
| Parental controls | No |
| Age assurance | No |
| Unrestricted web access | No |
| User-generated content | Yes. People send each other messages, photos and files. Only contacts added in person by QR code can write to you, and there's block and report in every chat and contact. |
| Messaging and chat | Yes |
| Advertising | No |
| Profanity or crude humour | None |
| Horror or fear themes | None |
| Alcohol, tobacco or drug use or references | None |
| Mature or suggestive themes | None |
| Sexual content or nudity | None |
| Graphic sexual content and nudity | None |
| Cartoon or fantasy violence | None |
| Realistic violence | None |
| Prolonged graphic or sadistic realistic violence | None |
| Guns or other weapons | None |
| Medical or treatment information | None |
| Health or wellness topics | No |
| Simulated gambling | None |
| Gambling | No |
| Contests | None |
| Loot boxes | No |

## App Privacy

**Data Not Collected.**

- The developer collects nothing. There's no analytics, crash reporting, advertising or tracking code, and no developer server.
- Linking devices and keeping them in step uses the user's own private iCloud database, encrypted with keys only their devices hold.
- Messages, photos and the encrypted key backup are kept in the users' own iCloud through Apple's CloudKit. The developer can't access them, and messages are OpenPGP-encrypted end to end by default.
- Reports go by the user's own email app, sent by the user, to support@meltemiapps.co.uk. They aren't collected through the app.

The published privacy policy says the same.

## Availability

Every country and region **except France and China mainland**.

- **France** is excluded because the app ships its own OpenPGP encryption (GopenPGP) and would need an ANSSI declaration.
- **China mainland** is excluded because it would need its own encryption and app filings.

## Encryption

`ITSAppUsesNonExemptEncryption = NO` is in the Info.plist, so App Store Connect doesn't ask about encryption for each build. Only standard algorithms are used (OpenPGP through GopenPGP, SQLCipher and Apple's own frameworks), with no proprietary cryptography. See `REVIEW_NOTES.md`.

## Screenshots

Captured from version 1.1.0 with the fictional demo data (test builds only, `-demo.data YES`): iPhone and iPad by `scripts/store_screenshots.sh`, Mac by `scripts/mac_screenshots.sh`. Upload these.

| Display | Size | Made on | Folder |
|---|---|---|---|
| iPhone with Dynamic Island (medium display) | **1206 × 2622** (required) | iPhone 17 Pro simulator | `docs/store/screenshots/iphone/` |
| iPad 13-inch | 2064 × 2752 | iPad Pro 13-inch (M5) simulator | `docs/store/screenshots/ipad/` |
| Mac | 1440 × 900 | the Mac app | `docs/store/screenshots/mac/` |

The screens, in order:
1. Chats list (`01-chats`). On iPad and Mac, the family group is open beside the list.
2. A conversation with a photo (`02-conversation`).
3. Add contact: My code, the QR code (`03-my-code`).
4. Settings with the backup up to date (`04-settings-backup`).
5. iPhone and iPad: Welcome back, restoring after a reinstall (`05-welcome-back`). Mac: Link to my phone (`05-link`).
6. Linked devices (`06-linked-devices`).
7. Profiles (`07-profiles`).
