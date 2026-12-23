# Linked devices (version 1.1.0)

One person can use the same key, contacts and chats on several devices: an iPhone, an iPad, a Mac, a second iPhone. There is still no server of ours. Everything below travels through the person's **own private CloudKit database**, so all their devices must be signed in to the **same Apple ID**.

Code: `LinkCode.swift` (EpistoliCore), `Linking.swift`, `SyncEngine.swift`, `SyncStore.swift` and `CloudKitPrivateStore.swift` (Messaging), `IdentityStore.rotateKey` (KeyExchange), `LinkedDevicesView.swift` (app). Tests: `LinkCodeTests`, `LinkedDeviceTests` (pairing, link safety, sync, unlinking, hostile messages), `LinkedDeviceAppTests`, and the UI tests in `LinkAndProfileFlows` and `MacWindowTests`.

## Linking a device

1. The **new device** (first screen › Link to my phone) makes a one-time X25519 key and a random 32-byte number. It shows a QR code with the public key and a SHA-256 hash of the number.
2. The **phone** (Settings › Linked devices › Link a device) scans it, makes its own one-time key and saves the public half as `link-<id>-hello` in the private database.
3. The new device takes the **first** hello it sees, and only then reveals its number, as `link-<id>-number`. The phone checks it against the hash in the QR code.
4. Both derive a shared secret (X25519, then HKDF-SHA256 over the whole exchange, the number included) and show the **same six digits**, and the phone shows the new device's name. The person compares the digits.
5. On **Approve**, the phone checks that the new device is still waiting, adds the device to its list, seals the package (ChaChaPoly) to that secret and saves it as `link-<id>-package`.
6. The new device opens it, wraps the private key with a key in **its own Secure Enclave**, stores the contacts and chats in its own encrypted database, and deletes all three items.
7. The phone says "linked" once the new device has written its own state. If that takes longer than half a minute, it says that the key was sent but not confirmed, and how to undo it.

The QR code is text: `LINK:` + Base45 of a version byte, a random 16-byte ID, the 32-byte one-time public key, the 32-byte hash, the time, an 8-byte tag of the Apple ID, the kind of device and its name. It holds no secret.

The package holds the private key, the profile (name, mailbox ID, address), every contact with their keys, verification and block, the device list, the chats and where their messages are, the date of the key backup, and the newest messages up to 400 KB (less if the contacts need the room). Older messages come from iCloud, and count as read. Files in older messages aren't in it: they show "Not on this device".

**What is refused:**

| Case | What happens |
|---|---|
| The digits differ, or the person taps "They differ" | Nothing is sent. The new device stops. |
| The QR code is more than 10 minutes old, or from the future (5 minutes' clock difference allowed) | Refused before anything is written. |
| The QR code was used before, on this phone or another | Refused: used IDs are remembered on the phone, and an existing hello for the ID also stops it. |
| The devices use different Apple IDs | The phone says so. The tag in the code doesn't match its own account. |
| The number doesn't match the hash in the QR code | The phone stops. |
| The connection fails while the key is being sent | The phone withdraws the package and lists the device as removed. If the device did get the key, it erases itself at its next sync. |
| The app stops while the new device is putting everything in place | At the next launch the half-finished copy is erased, because no other device could remove it. |
| The new device stopped waiting before the phone approved | Nothing is sent. |
| The contacts and chats don't fit in one iCloud record (about 900 KB) | Nothing is sent, and the phone gives the reason. |
| A hello or package swapped or changed in iCloud | The digits differ, or the package doesn't open. The new device accepts only the first hello it sees. |
| The key is already on the new device in another profile | Refused. |

## Staying in step

From version 1.1.0, messages are encrypted to their sender as well, so another device of the same person can fetch and read them from the chat's zone. It accepts them only if they are signed with the person's current key. What version 1.0.0 sent wasn't encrypted to its sender: a linked device has those messages only if they were in the package, and never their files.

A download that fails because of the connection is tried again. Only a message that fails a check is set aside.

Everything else is one record per device: its complete **state** (contacts and blocks with the time of each change, removed contacts, the newest 2,000 messages read, and the device list), signed with the person's key and encrypted to it. Its record name is an HMAC made with the private key, so the name says nothing.

- Contacts and blocks: the later change wins; equal times are settled the same way on every device.
- A message read on one device becomes read on the others, each message by itself. Senders choose their own counters, so read state never relies on them.
- The device list is also written as a small record of its own. Whatever contacts manage to put into the address book, a removal always fits.
- A removed device also finds the request under a record name of its own, so it doesn't matter which device removed it, or what has happened to that one since. This small record stays in iCloud.
- If the app is deleted and installed again while the key stays in the Keychain, the device keeps its place in the list, gets back in step, and can still be unlinked.
- Removing a device is final. It can come back only by being linked again, as a new device.
- With no linked device, none of this is written.

**CloudKit:** all of it uses the existing `KeyBackup` record type (one `backup` field) in the default zone of the private database. No schema change is needed, and version 1.0.0 ignores these records.

## Unlinking, honestly

A linked device holds the private key. Taking it off the list can't take the key out of it. So there are two different actions, and the app explains the difference where they are offered.

**Unlink** asks the device to erase itself. The next time it reaches iCloud it erases the key, contacts, chats and its Secure Enclave key, and returns to the first screen. This is right for a device you still have or are giving away. **Until it is online again it can still read new messages, and a device that has been tampered with can ignore the request.**

**Unlink all and change my key** is for a lost or stolen device. It makes a new key; the lost device can't read anything encrypted to it.

It happens on this device at once, even without a connection. What the others need to know is stored first and sent when iCloud can be reached.

1. Every contact in a chat gets a key-change message signed with the **old** key.
2. The new key replaces the old one. Old keys (at most 5) are kept on this device only to read messages that were already on their way.
3. All devices are unlinked: they get a request, sealed with the old key, to erase themselves. The key backup is marked out of date, because it still holds the old key.

What a contact sees:

| Contact's version | Effect |
|---|---|
| 1.1.0 or later | The new key is used at once, as **Unverified**, with the key-change banner until they scan the new code in person. |
| 1.0.0 | Can't read the person's new messages, and keeps encrypting to the old key, until they scan the new code. |

A 1.1.0 contact accepts messages signed with a replaced key only if **iCloud's server** saved them before the replacement. The sender can't choose that time, so messages that were on their way are kept, and whoever has the lost device can't add to them.

## Threat model

**Protected against**

- **Apple, or anyone reading the iCloud account:** the private key and all sync data are ciphertext. The one-time private key exists only in the new device's memory.
- **Someone who changes iCloud data during linking:** to get the key they must swap a one-time key, which changes the digits. They must do it before the new device's number is known, so they can't try keys until the digits match: each QR code allows one blind guess with a 1 in 1,000,000 chance.
- **A photographed or replayed QR code:** it holds a public key only, expires, and works once.
- **A contact who sends hostile sync data or counters:** state is accepted only when signed with the person's own key, absurd dates are refused, and an absurd message counter counts as the next one.
- **A contact who names a shared zone like another chat:** a zone is used for a chat only after a genuine message of that chat was found in it, and for two people only if one of them owns it.

**Not protected against**

- **Someone who can unlock a linked device.** They can read what that device can read, and can approve another device.
- **A person who approves without comparing the digits**, when someone also controls their iCloud account.
- **A lost device, until the key is changed.** Changing the key doesn't take back messages that were already on it.
- **A race with a thief.** Someone who took the old key out of a device could announce a key of their own to contacts before the owner does. Contacts get the Unverified banner in both cases; scanning in person settles it.
- **The Apple ID itself.** A lost device is still signed in to it: it can still fetch ciphertext, and could delete records. Remove it from the Apple ID too (Settings › your name), which the app says.
- **A device restored from the key backup** has the same key but isn't linked: it isn't in the list and isn't kept in step.

Removing a device sees the same limits in every end-to-end encrypted messenger where devices share one key. Separate keys per device would avoid the key change, but would break messages with version 1.0.0.
