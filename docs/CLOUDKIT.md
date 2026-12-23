# CloudKit transport (section 5)

Messages travel through each family's own iCloud. There is no server of ours. The envelopes and blobs are the same as on the loopback transport (`docs/WIRE_FORMAT.md`). This file covers where they are stored in CloudKit, the key backup, the steps to turn the transport on, the deploy to Production, and the device test plan.

Code:
- Transport: `Packages/Messaging/Sources/Messaging/CloudKitTransport.swift`.
- The CloudKit calls it makes: `CloudDatabase.swift`. The real implementation is `CloudKitDatabase.swift`.
- Tests: `MessagingTests/CloudKitTransportTests.swift`. They run against an in-memory iCloud with several users (`MockCloud.swift`). That mock enforces the share rules the design relies on.

## Design

| What | Where | Who can read it |
|---|---|---|
| One record zone per conversation, `c-<32 hex>` (a hash of the conversation ID, so names don't reveal who talks to whom) | Private database of the person who sent the first message (the **owner**) | The owner, and the participants of the zone's CKShare |
| One CKShare per zone (zone-wide share) | Same zone | Participants only. `publicPermission = none`. Participants are added by iCloud user record ID and get read-write access. |
| `Envelope` records, one per message, named by message ID | The conversation's zone. Participants write through their shared database. | Owner and participants |
| `Blob` records, one per attachment, named `blob-<id>` | The conversation's zone | Owner and participants |
| `Invite` records: how a new participant learns the share URL | **Public** database | Signed-in iCloud users who know the recipient's mailbox ID (security roles below). The content is an OpenPGP message for that one recipient. |
| One `KeyBackup` record, named `key-backup`: the passphrase-sealed key backup (below) | Default zone of the person's own **private** database | That iCloud account only |

**Addresses.** A person's address is `icloud:<their iCloud user record name>` (`CKContainer.userRecordID()`). It is chosen at onboarding, which therefore needs iCloud to be signed in. It travels in "My code". Apple's user-discoverability APIs are not used: participants are added by user record ID, and the ID comes from the code scanned in person.

**First message in a chat (owner):**
1. Create the zone.
2. Share it with the other members.
3. For each member, save an `Invite` (below).
4. Save the `Envelope`.

**Receiving:**
1. Fetch database changes, then zone changes, using change tokens, in both the private and the shared database.
2. Query the public database for `Invite` records whose `recipient` is exactly our mailbox ID. Ignore any created more than 7 days ago.
3. Copy everything fetched into a local spool (complete file protection) before saving the change token, so an interrupted fetch loses nothing.
4. The messenger then processes the spool exactly as with loopback. Invitations are accepted only if they verify against a contact's current key. A direct chat must be between the inviter and us. Joining a share gives access to ciphertext only, and every message is still checked (`docs/WIRE_FORMAT.md`).
5. Our own records in a zone are skipped.
6. Owner only: delete our `Invite`s whose recipient has accepted the share, and any older than 7 days (checked at most every 15 minutes).

## Key backup

Code: `Packages/KeyExchange/Sources/KeyExchange/KeyBackup.swift` (contents, sealing, passphrases, the out-of-date check) and `Packages/Messaging/Sources/Messaging/CloudKitKeyBackupStore.swift` (the record). Tests: `KeyExchangeTests/KeyBackupTests.swift` (including `PassphraseNormalizationTests`), `MessagingTests` (`backupRecordHoldsOnlyTheSealedBytes`) and `AppTests/KeyBackupAppTests.swift`.

- **What's in it:** the identity private key, mailbox ID, address and display name, and every contact with their keys, key history, verification state and block. No messages.
- **Sealing:** OpenPGP passphrase encryption through GopenPGP: Argon2 S2K (3 passes, 4 lanes, 64 MiB; RFC 9580's choice for memory-limited devices) and AEAD (SEIPD v2), so a wrong passphrase and a changed backup are both refused. The plaintext is padded to a multiple of 4 KiB before sealing. It exists in plaintext only in memory.
- **Passphrase:** six words from the EFF large wordlist (7,776 words, about 77 bits), or at least 12 characters of the person's own. It is never stored: not in the Keychain, on disk or in iCloud. If it is lost, the backup can't be opened by anyone.
- **Normalisation (from 1.0.0 (4)):** what is typed is normalised before the key is derived, so iOS can't turn the right words into the wrong bytes. (On build 3 a restore failed with "wrong passphrase" although the right six words were typed: builds 2 and 3 only trimmed and applied NFC, so autocapitalisation, autocorrect, smart punctuation or a double space changed the passphrase.)
  - *Six words* (every word, lowercased, is in the EFF list; drop-down, felt-tip, t-shirt and yo-yo also match with a space): lowercased, NFC, split on any whitespace, line break, hyphen or dash, and joined with single spaces. "Harbor  Lantern-velvet…" and "harbor lantern velvet…" are the same passphrase.
  - *Free text* (12+ characters): NFC, trimmed, smart quotes made ASCII (`’` → `'`, `“ ”` → `"`), en dashes and hyphens → `-`, em dashes → `--` (what iOS makes of a typed `--`). Never lowercased; inner spaces are kept.
  - *Version:* the sealed bytes start with a 5-byte header, `EPKB` and the normalisation version (1), then the OpenPGP message. Builds 2 and 3 wrote the bare message (no header; version 0, "legacy"). A restore tries the new form first, then the legacy form (trim + NFC), whatever the header says, so their backups still open. New backups are always written with version 1. A version above 1 means "made by a newer version"; nothing changes in the CloudKit schema.
  - *Fields:* every passphrase field (create, change, Check your words, Back up now, and the onboarding, Welcome back and Settings restores) has autocorrect, autocapitalisation, spell-check, smart quotes, smart dashes and inline prediction off, and a show/hide button. While six list words are typed, words not in the list are named under the field ("Word 3 isn't in the word list"); free text isn't marked.
  - *Check your words:* after Back up now (first backup) and Change passphrase, the new passphrase is typed again from the written copy. Nothing goes to iCloud, and the old passphrase keeps working, until it matches after normalisation; only then is the backup recorded as complete. Back up now with an existing backup needs no extra step: the passphrase must already open the backup in iCloud.
- **Record:** type `KeyBackup`, name `key-backup`, in the default zone of the private database, so only the same Apple ID can read it, and a restore needs that Apple ID. Its only field is `backup` (Bytes: the normalisation header and the sealed message, at most 900 KB). It is fetched by name, so it needs no index. Each backup overwrites it.
- **Restore:** onboarding fetches the record; if there is one it offers "Restore my key". The key is wrapped by the new phone's Secure Enclave key, so the fingerprint, mailbox and address are unchanged and contacts see no key change.
- **Reinstall:** iOS keeps Keychain items when an app is deleted, but deletes its container. The app writes an install marker file in its container after onboarding, a restore, or a choice on Welcome back. A key with no marker means the app was reinstalled: **Welcome back** shows the key's fingerprint and offers "Use the key on this device" or "Restore from iCloud backup". No key means onboarding. (A key with no marker but an existing database is an update from build 1.0.0 (2) or earlier, which had no marker; it is marked silently.) "Use the key on this device" also clears the backup date and digest kept from the earlier install, since they describe contacts this install no longer has.
- **Restore from Settings:** Settings › Backup › Restore from backup… If the backup's key differs from the one on the phone, it warns that contacts will see a key change before replacing it. Contacts are replaced by the backup's; chats stay. Afterwards the backup is up to date, dated when it was made.
- **Erase key from this device:** Settings › Backup, enabled only while the backup is up to date. After a confirmation and typing ERASE, it deletes the identity key and profile, the database key and database, the backup date and digest, the Secure Enclave wrapping key, the CloudKit state and the install marker, then returns to onboarding. The backup in iCloud stays.
- **Staying current:** the phone keeps the date and a SHA-256 digest of the backup's public parts (a Keychain item, `key-backup.state`). When contacts or keys change, Settings shows "Out of date", and after a new contact or key the app offers to back up. "Back up now" asks for the passphrase and checks it against the backup in iCloud first, so a typo can't change it.
- **What Apple sees:** one opaque OpenPGP message of a few KB (behind the 5-byte header, which only names the normalisation version) in the person's own private database, and when it changes.

## Linked devices and profiles (1.1.0)

No new record types, fields or indexes: Production needs **no schema deployment** for 1.1.0. These records reuse `KeyBackup` (field `backup`) in the default zone of the private database. All hold ciphertext, except the public half of a one-time key in `link-…-hello` and a one-time random number in `link-…-number`.

| Record name | What |
|---|---|
| `key-backup` | The first profile's key backup, unchanged from 1.0.0 |
| `key-backup-<hash>`, `key-backup-index` | The key backups of further profiles, and the list of their names |
| `link-<id>-hello`, `link-<id>-number`, `link-<id>-package` | One linking attempt, deleted when it ends (`docs/LINKED_DEVICES.md`) |
| `device-<hmac>` (two per device) | The state of one linked device, and its device list. A removed device has one that tells it to erase itself |

Chats of a further profile are in zones named `p-<12 hex>-<hash>`, so each profile fetches only its own. Its contacts join through single-use links from the zone's share, not by iCloud user record name (`docs/PROFILES.md`).

## Invites

How a new participant learns where a conversation is. Code: `CloudKitTransport.prepare` and `fetch`; tests: the "Invites in the public database" section of `CloudKitTransportTests`.

| | |
|---|---|
| `recipient` | The recipient's **mailbox ID**: 128 random bits from their contact code, as 32 lowercase hex digits (`docs/CONTACT_CODE.md`). Never a name, email address, Apple ID, iCloud user ID or key fingerprint, nor derived from one. |
| `envelope` | An OpenPGP message (`Invitation {v, from, conversation, link}`, `docs/WIRE_FORMAT.md`) **encrypted to the recipient and signed by the sender, always**, even when PGP is off for the chat. No envelope or other plaintext around it. |
| Record name | A random UUID. |
| Nothing else | No sender field, no conversation ID, no zone name. CloudKit itself records the creator's user record ID (`___createdBy`) and the creation time; only signed-in users can read them, and only by finding the record through its exact mailbox ID. |

- **One query:** `recipient == <our mailbox ID>`. There is no `recordName` index on `Invite`, so nobody can list the type.
- **Deleting:** the public database lets only a record's creator delete it. So the **sender** deletes each `Invite` once its recipient has accepted the share (CloudKit reports each participant's acceptance on the share), or after 7 days if it was never accepted. The recipient remembers which `Invite`s it has handled on the phone.
- **Expiry:** `Invite`s more than 7 days old are ignored. One from someone we haven't added yet waits on the phone and is dropped after 7 days.
- **Contacts without a mailbox ID:** group members we were only introduced to have none, so we can't invite them to a new chat until we add them by code ("Add everyone in this chat by their code first").

**Two people start the same chat at once.** Each owns a zone and joins the other's. Both read both zones, and each keeps writing to its own. Every message carries the conversation ID, so it is still one chat.

**What Apple can see:**
- With PGP on: who owns and participates in each zone, record sizes and times, the sender address on each `Envelope` record, and on each `Invite` its creator, time and mailbox ID. The text, names, file names and attachment bytes are ciphertext.
- With PGP off for a chat: the payload of that chat's later messages too, as the chat banner says.

**Alerts:**
- One `CKDatabaseSubscription` each on the private and shared databases.
- The fixed alert text is "New message", with no sender, chat or content, plus `content-available`.
- The push is only a hint. The app also fetches on launch, when it comes to the foreground, every 30 seconds while open, in background refresh (`BGAppRefreshTask`, at most every 15 minutes) and on pull-to-refresh.
- Alert permission is asked the first time a chat is opened (`AlertPermission`), never at launch.

**Not in build 1:**
- Deleting old records. History stays in the owner's iCloud and counts against their storage.
- Removing group members.

## Record types (Development environment)

The schema is in `CloudKit/schema.ckdb`, in the format of Apple's `cktool`. Importing it with `cktool` needs a management token from the owner's account, so it is for reference here.

| Record type | Field | Type | Index |
|---|---|---|---|
| `Envelope` | `envelope` | Bytes (up to 700 KB) | none |
| | `envelopeFile` | Asset (used instead of `envelope` for larger envelopes, up to 1 MiB) | none |
| | `sender` | String (`icloud:` address) | none |
| `Blob` | `data` | Asset | none |
| `Invite` | `recipient` | String (32 hex: a mailbox ID) | **QUERYABLE** |
| | `envelope` | Bytes (an OpenPGP message) | none |
| `KeyBackup` | `backup` | Bytes (the passphrase-sealed OpenPGP message) | none |
| `cloudkit.share` | `cloudkit.title`, `cloudkit.type`, `cloudkit.thumbnailImageData` | CloudKit's own type for `CKShare` (the app sets none of these fields) | none |

- `Envelope` and `Blob` get a **QUERYABLE** index on `recordName` (shown as `___recordID`), so they can be browsed in Console. They live in private zones, where only the owner and participants can query.
- `Invite` gets **no** `recordName` index: in the public database it would let any signed-in user list every `Invite`. Its only index is `recipient`.
- `cloudkit.share` is CloudKit's system type for `CKShare`: each chat zone has one zone-wide share. Development creates it the first time a chat is shared (device test step 4). **Production can't create it on first use**: TestFlight sends then fail with "Cannot create new type cloudkit.share in production schema". It must be in the schema before the Production deploy.
- In Development, CloudKit creates record types and fields the first time a build saves them ("just-in-time" schema). The device test plan below creates all four.
- The one index the app needs, `Invite.recipient`, is not created automatically. Without it the invitation query fails, so it must be added in Console, in Development, before step 3 of the device test plan.

## Turning it on (the owner, with the Apple account)

Not done in this branch: these steps register identifiers with Apple and sign builds. Until they are done, every build uses the loopback transport (`TRANSPORT_KIND = loopback` in `Config/Base.xcconfig`), CI included.

1. **Certificates, Identifiers & Profiles › Identifiers.**
   - Open (or register) the App ID `com.meltemiapps.epistoli`.
   - Enable **iCloud** with **CloudKit** support, and **Push Notifications**.
   - Under iCloud, **Edit** the container list and create or assign `iCloud.com.meltemiapps.epistoli`.
2. **Local build settings.** Create `Config/Local.xcconfig`. It is gitignored, so it never goes in the repo:
   ```
   DEVELOPMENT_TEAM = <your team ID>
   CODE_SIGN_STYLE = Automatic
   CODE_SIGN_ENTITLEMENTS = App/Epistoli.entitlements
   TRANSPORT_KIND = cloudkit
   MAC_ENTITLEMENTS = App/Mac/Epistoli.entitlements
   ```
   Then run `xcodegen generate`. `App/Epistoli.entitlements` asks for CloudKit on the container, and `aps-environment = development` for Xcode builds. Xcode's automatic signing uses the production push environment for TestFlight and App Store builds.
3. **Add the `Invite.recipient` index:**
   - In CloudKit Console (https://icloud.developer.apple.com/), select the **CloudKit Database** app and choose the container at the top.
   - Make sure the **Development** environment is selected.
   - Then follow **Schema › Indexes**, plus, Record Type `Invite`, Type **QUERYABLE**, Field `recipient`, **Add**.
   - Add a QUERYABLE index on `recordName` for `Envelope` and `Blob` the same way. **Not** for `Invite`.
   - Set the `Invite` security roles (Schema › Security Roles), listed under the Production deploy below.
   - If `Invite` doesn't exist yet, run device test step 3 once; the invitation query fails until the index is added. Then add the index.

## Deploying the schema to Production (the owner, in CloudKit Console)

TestFlight and App Store builds use the **Production** environment, which has its own schema. Debug builds from Xcode use Development. Apple's documentation says that once deployed, "you can't delete record types or fields that are already in production": only additive changes are possible later. Deploying copies record types, fields and indexes, never records.

1. Finish the device test plan in Development first, so the schema is final.
2. Sign in at https://icloud.developer.apple.com/ with an account that can edit Production (the team's Account Holder or Admin).
3. Select **CloudKit Database**, then choose `iCloud.com.meltemiapps.epistoli` in the container list at the top.
4. In the Development environment, check **Schema › Record Types**. It should show exactly `Envelope` (fields `envelope`, `envelopeFile`, `sender`), `Blob` (`data`), `Invite` (`envelope`, `recipient`), **`KeyBackup`** (`backup`) and **`cloudkit.share`** (`cloudkit.title`, `cloudkit.type`, `cloudkit.thumbnailImageData`).
   - **`KeyBackup` must exist in Development before you deploy.** If it's missing, make one backup from a Debug build (Settings › Your key › Back up now), or add it in Console (Schema › Record Types, plus, `KeyBackup`, then field `backup`, type **Bytes**). Without it in Production, backups from TestFlight and App Store builds fail.
   - **`cloudkit.share` must exist before you deploy.** If it's missing, send one message from a Debug build (device test step 4) to create it, or add it in Console (Schema › Record Types, plus, `cloudkit.share`). Without it, every TestFlight and App Store send fails with "Cannot create new type cloudkit.share in production schema". Delete any stray test types or fields **now**: after the deploy they can't be removed.
5. Check **Schema › Indexes**:
   - `Invite`: only `recipient` QUERYABLE. **No** index on `recordName`. If one exists, delete it.
   - `Envelope` and `Blob`: `recordName` QUERYABLE.
6. Check **Schema › Security Roles**. Open each role and look at its row for `Invite`; set it exactly like this:

   | Role | Create | Read | Write |
   |---|---|---|---|
   | World | off | **off** | off |
   | Authenticated | **on** | **on** | off |
   | Creator | on | on | **on** |

   - World off means someone not signed in to iCloud can't read or query `Invite`s at all.
   - Authenticated has no Write: only the creator can change or delete an `Invite`.
   - `Envelope`, `Blob` and `KeyBackup` live only in private databases (the CKShare decides access to `Envelope` and `Blob`), so their roles never come into play. They still grant nothing beyond the creator's, so nothing of theirs could be read or created in the public database by mistake:

     | Role | Create | Read | Write |
     |---|---|---|---|
     | World | off | **off** | off |
     | Authenticated | **off** | off | off |
     | Creator | on | on | **on** |

     In `CloudKit/schema.ckdb` that is only `GRANT WRITE TO "_creator"`. Console's defaults (World read, Authenticated create) must be switched off for these three types.
7. On the left, select **Deploy Schema Changes…**. Review the pending changes: five record types (including `KeyBackup` and `cloudkit.share`), their fields, the indexes and the security roles. Then click **Deploy**.
8. Switch the environment selector to **Production** and confirm that the five record types (including `KeyBackup` and `cloudkit.share`), the indexes (still no `recordName` index on `Invite`) and the `Invite` roles are there.

## Device test plan

The **iPhone** is the chat owner and the **iPad** the participant, on **two different Apple IDs**. Both run a Debug build from Xcode, which uses the **Development** environment. Record results, device logs and screenshots in `build/device-tests/` only. Never write an Apple ID, device name, serial number or UDID into the repo, commits or PR text.

**Before:**
- "Turning it on" is done.
- Both devices are on iOS 26, signed in to iCloud with iCloud Drive on, and have notifications allowed in Focus.
- In Console, the Development environment shows no records for either user, or it has been reset with **Reset Environment**.

| # | Step | Device | Expected |
|---|---|---|---|
| 1 | Install and launch; create a key | both | Onboarding succeeds. Settings › Your key says **Secure Enclave**. No alert prompt yet. |
| 2 | My code on the iPad, Scan with the iPhone's camera; then the other way round | both | Each shows the other as **Verified**. |
| 3 | iPhone: open the chat with the iPad's owner | iPhone | The alert permission prompt appears now, the first time a chat is opened. Allow. |
| 4 | iPhone: send "Hello from the iPhone" | iPhone | Console (iPhone's account, Development) shows a zone `c-…` in the private database with a share. In the public database, **Records** can't list `Invite` (Console reports that it isn't queryable). That's expected: there's no `recordName` index, and the app never shows a mailbox ID to query with. The Invite's contents are checked by `inviteHoldsNoPlaintextOrIdentifier`. |
| 5 | iPad: open the app | iPad | The chat appears with the message. The prompt appears when the chat is first opened. Allow. |
| 6 | iPad: reply | iPad | The iPhone shows the reply within 30 s while open, or at once on pull-to-refresh. Still one zone in Console (owned by the iPhone). Within 15 minutes of the iPad joining, with the iPhone app open, the iPhone's device log (Console.app, subsystem `Messaging`) shows "Deleted 1 invitation(s)". |
| 7 | Lock the iPad; iPhone sends "Are you there?" | both | The iPad lock screen shows an alert saying only **New message**, with no name, chat or text. |
| 8 | Attachments: iPhone + › Photos; iPad + › Files (On My iPad); iPad + › iCloud Drive | both | Each arrives with the right name, size and "from …". It opens in Quick Look; close it by hand. |
| 9 | In Console, open an `Envelope` and a `Blob` record | — | `envelope` and `data` are unreadable binary (OpenPGP). No message text or file names appear anywhere. |
| 10 | iPhone: PGP chip › Turn PGP off; send "TLS only" | both | Both show PGP off and the banner. The iPad shows "Encrypted in transit only" under the message. In Console that envelope's body is readable JSON. Turn PGP back on. |
| 11 | iPad: Airplane Mode; iPhone sends 3 messages; iPad back online | both | All 3 arrive once, in order. |
| 12 | Force-quit the iPad app; iPhone sends one; wait 15 min without opening the iPad app | iPad | An alert arrives. Background refresh may fetch it, and opening the app shows it. No duplicates. |
| 13 | iPad (Debug): Settings › Developer › Simulate new phone; iPad shows My code; iPhone **pastes** it as text | both | The iPhone's chat shows the key-change banner, and its first send asks "Send anyway". Messages from the iPad's new key are readable after the key is accepted. Scanning the new code in person clears the banner. |
| 14 | Group: iPhone creates "Family" with the iPad (and a third Apple ID if available) | all | Every member joins from the invitation. Messages and an attachment arrive on all. |
| 15 | Sign out of iCloud on the iPad and open the app | iPad | Sending shows "Sign in to iCloud…". Nothing crashes. |
| 16 | Invite expiry: in Debug on the iPhone, start a chat with a contact who doesn't open the app for 7 days (or set the iPhone's clock forward 8 days and open the app) | iPhone | The device log shows "Deleted 1 invitation(s)". The other phone, opened afterwards, doesn't join the chat. |
| 17 | Deploy the schema to Production (above), then install a TestFlight build on both and repeat steps 3–8 | both | The same results, in Production. |
| 18 | iPhone, with a backup made by build 3 still in iCloud: install build 4 from Xcode over build 3. Settings › Backup › Back up now…; type the build 3 passphrase with capitals and a double space. Then Change passphrase…; keep the six suggested words; tick "I've written down my passphrase"; Change passphrase. On **Check your words**, type one word wrong, then type them all again from paper with a capital first letter and hyphens between them | iPhone | The keyboard capitalises, corrects and substitutes nothing in any passphrase field (type "teh" or `--`: they stay as typed); the eye button shows the text. Back up now accepts the build 3 passphrase (its backup has no header and still opens) and says "Backed up". On Check your words, the wrong word gives "That doesn't match", nothing is uploaded and the build 3 passphrase still works; the capitalised, hyphenated words are accepted: "Backed up", with today's date. Console (iPhone's account, Development, private database, default zone) shows one `KeyBackup` record whose `backup` starts with `EPKB` and is otherwise unreadable binary. (No build 3 backup: use Back up now… for the first backup, with the same check.) |
| 19 | iPhone: delete the app, reinstall from Xcode, open it. Force-quit it before choosing and open it again. Choose Restore from iCloud backup; type a word misspelled, then the six words in capitals with two spaces between some of them | iPhone | iOS keeps the key in the Keychain, so **Welcome back** appears (not onboarding, not the chats list) with the **same fingerprint** as in step 18, and "Use the key on this device" and "Restore from iCloud backup". It appears again after the force-quit. The misspelled word is named under the field as it's typed ("Word 3 isn't in the word list"), and that passphrase is refused. The capitalised, double-spaced words restore. Settings shows the same fingerprint and "Backed up" with step 18's date (never "Out of date"). The iPad is still Verified; no Invite or contact needs re-adding. |
| 20 | After 19: iPad sends "Still me?"; iPhone replies. Then iPhone: Settings › Backup › Restore from backup… with the six words separated by hyphens | both | Both messages arrive. The iPad shows **no** key-change banner for the iPhone. The Settings restore accepts the hyphenated words, asks no key-change question (same key), says "Restored", and Settings still says "Backed up". |
| 21 | iPhone: Settings › Backup › Erase key from this device…; Continue; type ERASE; Erase. Restore from onboarding, typing the words as written | iPhone | The button is enabled only while Settings says "Backed up" (check: add or rename a contact first and it's disabled until Back up now). Erase stays disabled until exactly ERASE is typed. Afterwards onboarding shows "A backup of your key was found"; restoring brings back the same fingerprint and contacts, Settings says "Backed up". The iPad sees no key-change banner. |
| 22 | iPad: open the iPhone owner's contact › Block…; iPhone sends "Blocked?". Unblock. Then iPad: chat menu (…) › Report… | both | Nothing arrives on the iPad while blocked, no alert; the iPhone shows no error. After unblocking the next message arrives; "Blocked?" never does. Report opens Mail with the support address, subject "Report: <name>", their fingerprint, the app version and "No messages are included"; with "Include the last 20 messages" on, they're in the body. Don't send it. |
| 23 | iPhone: delete and reinstall again; Welcome back › Use the key on this device. Then Settings › Change passphrase… › My own: a passphrase with capitals and an apostrophe, such as `Don't forget Lefkada 2026`; on Check your words type it all in lowercase, then exactly as written. Then Delete backup… | iPhone | Same fingerprint, no contacts or chats, and Settings says "Not backed up", not "Out of date: contacts changed since…"; Erase is disabled. Restore from backup… (step 18's words) brings the contacts back. My own passphrase is case-sensitive: the lowercase check is refused, the exact one is accepted, and no word is marked under the field. After Change passphrase the six words no longer open the backup (Back up now refuses them) and the new passphrase does. After Delete, Console shows no `KeyBackup` record and Settings says "Not backed up". |

Report the results as a table in the checkpoint report: pass/fail per step, with notes.
