# Real-device test checklist

Things that cannot be proven in the simulator or CI. Each item names the evidence to record.

## Checkpoint E (CloudKit transport, real iPhone)

- [ ] **Database key is wrapped by a Secure Enclave key, not the software fallback.**
  The simulator has no Secure Enclave, so `SecureEnclaveKeyWrapper` uses a software P-256 key there. That fallback is compiled only for `targetEnvironment(simulator)`. On a device, creating the key fails rather than falling back.
  1. In Xcode, select the iPhone as the run destination (signing team set, Developer Mode on).
  2. Run the test `EpistoliTests/KeychainTests/databaseKeyIsWrappedBySecureEnclaveKeyOnDevice()`. It creates a database key with `DatabaseKeyProvider`, then reads the wrapping key's attributes back from the Keychain. It must report `kSecAttrTokenID == kSecAttrTokenIDSecureEnclave`.
  3. Also check the app's real key: launch the app, create your key, open Settings and check **Your key › Protected by** says **Secure Enclave**. (It reads the wrapping key's token back from the Keychain. "Software key" on a device is a failure.)
  4. Record: device model, iOS version, test result line, and a screenshot of the Settings row.
- [ ] **Identity private key is stored exactly like the database key, and never leaks.**
  The OpenPGP private key is a Keychain item (`WhenUnlockedThisDeviceOnly`), wrapped by the same Secure Enclave key that wraps the database key.
  1. On the iPhone, run `EpistoliTests/IdentityKeyStorageTests` (all three tests).
     - `privateKeyIsAWrappedKeychainItemWhenUnlockedThisDeviceOnly()` checks the item's accessibility, that the stored bytes are ciphertext, that the wrapping key unwraps them after a relaunch, and that the wrapping key's token is `kSecAttrTokenIDSecureEnclave`.
     - `privateKeyIsNeverInTheDatabaseContainerLogsOrExports()` exports "My code" and the armoured public key, adds a contact, then searches the decrypted database (every value), every file in the app container (including the SQLCipher file, and its journal while it is written) and this process's log for the private key as binary, hex, Base64 or an armour header.
     - `containerScanFindsAPlantedKey()` is the positive control: it plants the key in a file and the scan must find it.
  2. Record: device model, iOS version and the three result lines.
- [ ] **QR scan with the camera** (the simulator has no camera, so Checkpoint C used pasted codes). Scan another phone's "My code" in person; the contact must show **Verified**. Then on the other phone use Settings › Developer › Simulate new phone (Debug build), paste its new code: the warning must appear. Scan the new code in person: the warning must clear and the contact must be Verified again.
- [ ] **Key change from a pasted code stays Unverified until a camera scan.** After "Use new key" on a pasted code, the contact page shows the banner "<name>'s key changed and hasn't been checked in person" and the Unverified badge; pasting the same code again changes nothing. Only scanning their code with the camera removes the banner and shows Verified.
- [ ] **Appearance.** Settings › Appearance: each of the four backgrounds changes the background and accent at once; "Choose from Photos…" opens the system photo picker without a permission prompt and uses the photo, with an accent taken from it, after a relaunch too. With Settings › Accessibility › Display & Text Size › Reduce Transparency on, cards are solid dark instead of glass and the layout is unchanged.
- [ ] **Swipe back.** On every pushed screen (Add contact, Check code, contact, Settings, Appearance, Acknowledgements), a swipe from the left edge goes back.
- [ ] **Attachments from the real pickers.** In a chat, + › Photos, + › Files and + › iCloud Drive (signed in to iCloud): each file arrives on the other phone with the right name, size and "from …" source, and opens in Quick Look. A file in iCloud Drive must say "from iCloud Drive", a file in On My iPhone "from Files". A file over 25 MB is refused with a message.
- [ ] **Close the photo preview by hand.** Open a received photo in a chat: Quick Look shows it full screen. Close it with its X button (and with a swipe down): the chat comes back with the composer and PGP chip working. UI tests can't reach Quick Look's close button, so Checkpoint D only checks that the photo opens.
- [ ] **Key-change warning before sending, in a chat.** With the key-change banner showing in a chat, the first send asks "Send anyway"; Cancel keeps the draft unsent.
- [ ] **Two-device CloudKit exchange (section 5).** Follow the device test plan in `docs/CLOUDKIT.md`: the iPhone as chat owner and the iPad as participant, on two different Apple IDs.
- [ ] Notification permission is asked when a chat is first opened, not at launch. Alerts say only "New message" (section 5).
- [ ] **Reinstall, Welcome back, restore and erase (key backup).** Follow `docs/CLOUDKIT.md` › "Device test plan", steps 18–23: delete and reinstall shows Welcome back with the same fingerprint (not the chats list); Settings › Backup › Restore from backup… and Erase key from this device… behave as described there. From 1.0.0 (4) the same steps check passphrase normalisation: a build 3 backup still opens, the six words restore when typed with capitals, extra spaces or hyphens, the keyboard substitutes nothing, and Check your words runs before a new passphrase is uploaded. `UITests/EraseRestoreDemo.swift` covers the same flow on a simulator (loopback transport).

## Version 1.1.0 (real iPhone and Mac, one Apple ID)

- [ ] **Update from 1.0.0.** Install the TestFlight build over the App Store version: same fingerprint, contacts and chats, no key-change banner on anyone's phone, backup still "Backed up".
- [ ] **Link the Mac.** Mac: Link to my phone. iPhone: Settings › Linked devices › Link a device, scan, compare the digits, Approve. The iPhone says "linked" within half a minute. The Mac shows the chats. Settings on the Mac says **Secure Enclave**.
- [ ] **In step.** A message written on either appears on the other; a chat read on one loses its badge on the other within a minute; block and unblock someone.
- [ ] **Different Apple ID.** Repeat with the Mac signed in to another account: the phone says the Apple IDs differ, and sends nothing.
- [ ] **Unlink.** From the iPhone: the Mac returns to the first screen.
- [ ] **Change the key.** Link again, then Unlink all and change my key: a contact on 1.1.0 sees the banner and can still read and write. Scan the new code and make a new backup.
- [ ] **Files.** In a chat, + › Files and + › iCloud Drive each send a document. (UI tests skip this on a simulator kept on an external disk.)
- [ ] **Profiles.** Add one, exchange codes with a contact on 1.1.0, write both ways, and check the alert says "New message · <profile>".
- [ ] **In the background.** 1.1.0 (1) was ended by macOS after some minutes in the background (0xDEAD10CC). On a Mac with macOS 27, hide the app for 30 minutes, once the Mac app and once, if you offer it, the iPad app on the Mac; send it messages from the phone meanwhile. It is still running, and every message is there. On iPhone and iPad: send a large photo and go to the Home Screen at once; the photo arrives, and is in the chat on return. TestFlight › Crashes shows nothing new.
