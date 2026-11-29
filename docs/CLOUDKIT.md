# CloudKit transport (section 5)

Messages travel through each family's own iCloud. There is no server of ours. The envelopes and blobs are the same as on the loopback transport (`docs/WIRE_FORMAT.md`). This file covers where they are stored in CloudKit, the steps to turn the transport on, the deploy to Production, and the device test plan.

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
4. In the Development environment, check **Schema › Record Types**. It should show exactly `Envelope` (fields `envelope`, `envelopeFile`, `sender`), `Blob` (`data`), `Invite` (`envelope`, `recipient`) and **`cloudkit.share`** (`cloudkit.title`, `cloudkit.type`, `cloudkit.thumbnailImageData`).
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
   - `Envelope` and `Blob` live only in private zones, where the CKShare decides access, so their roles don't matter. Leave them as they are.
7. On the left, select **Deploy Schema Changes…**. Review the pending changes: four record types (including `cloudkit.share`), their fields, the indexes and the security roles. Then click **Deploy**.
8. Switch the environment selector to **Production** and confirm that the four record types (including `cloudkit.share`), the indexes (still no `recordName` index on `Invite`) and the `Invite` roles are there.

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

Report the results as a table in the checkpoint report: pass/fail per step, with notes.
