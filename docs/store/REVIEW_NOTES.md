# App Review notes: Epistoli 1.0.0

This file has three parts:
- the text for App Store Connect › App Review Information › Notes (at most 4,000 characters; `scripts/listing_check.py` counts the block between the markers);
- a one-take script for the screen recording to attach;
- the other App Review fields to set.

## Notes (paste everything between the markers)

<!-- notes:start -->
SCREEN RECORDING
A screen recording is attached. It was recorded on a physical iPhone running the latest iOS, using this TestFlight build, and it starts from launching the app. It shows: creating a key, adding a contact by QR code, sending a message and a photo, a group, the key backup with six words, block and report, and Welcome back after reinstalling.

1. PURPOSE AND AUDIENCE
Epistoli is a private messenger for families and close friends. There are no accounts. Each person's identity is an OpenPGP key made on their device, and people add each other by scanning each other's QR code in person, so they know the key is genuine. Messages, photos and files are encrypted end to end and delivered through the users' own iCloud (CloudKit). The developer runs no servers and collects no data.

2. HOW TO TEST
There is no sign-in and no demo account, because identity is the key on the device: there is nothing to log in to. Messaging needs two devices, because contacts are added by scanning each other's QR code.

Prerequisites: two iPhones or iPads, each signed in to a different iCloud account (Settings › your name), with camera access allowed when asked.

On each device:
1. Open Epistoli, type a name, tap "Create my key".
2. Device A: tap the QR button (top right) › My code. Device B: QR button › Scan, point the camera at A's code, then add the contact. Swap roles so each has the other.
3. Tap the contact to open a chat and send a message. Tap + › Photos to send a photo.
4. Groups: "New group" on the chats list.
5. Key backup: Settings › Backup › Back up now. Write down the six words, then type them back.
6. Block: in a chat, tap … › Block, or open the contact › Block. Report: the same menus › Report…, which opens a pre-filled email in Mail.
7. Welcome back: delete and reinstall the app. It offers to keep the key or restore from the iCloud backup.

With one device: steps 1, 2 (My code), 5 and 7 work on their own. The attached recording and screenshots show messaging between two devices.

3. EXTERNAL SERVICES
None outside Apple. Apple frameworks: CloudKit (message delivery and the encrypted key backup in the user's iCloud), push notifications through CloudKit subscriptions (fixed "New message" text, no content), Security (Keychain and Secure Enclave), AVFoundation (QR scanning), PhotosUI. Bundled open-source libraries: GopenPGP (OpenPGP) and SQLCipher (the local encrypted database). There is no analytics, advertising, tracking, AI or payment service, and no developer server.

4. REGIONAL DIFFERENCES
The app works the same in every region where it's offered. It isn't offered in France or China mainland.

5. REGULATED INDUSTRY / THIRD-PARTY MATERIAL
Not applicable. It's a personal messenger with no regulated services and no third-party content.

ENCRYPTION
Standard algorithms only: OpenPGP (RFC 9580) through GopenPGP, SQLCipher, and Apple's own cryptography. No proprietary algorithms. ITSAppUsesNonExemptEncryption = NO.

USER-GENERATED CONTENT (Guideline 1.2)
- Only people you've added by scanning their QR code in person can message you. There's no directory, search or contact from strangers.
- Block: any contact, from the chat's … menu or the contact page. Their messages and invitations are dropped silently.
- Report: from the same places. A pre-filled email opens in the user's own Mail app, addressed to support@meltemiapps.co.uk, with the contact's name and key fingerprint. Recent messages are included only if the user chooses.
- Messages are end-to-end encrypted and stored in the users' own iCloud, so the developer can't read or remove content. We reply to every report by email.
- Contact email: support@meltemiapps.co.uk. It's also shown on the support page: https://meltemiapps.github.io/epistoli-ios/support.html

No accounts, no In-App Purchases and no paid features. There is user-generated content: private messages between contacts added in person, with block and report.
<!-- notes:end -->

## Screen recording: one-take script (60–120 seconds)

Record on a physical iPhone with the TestFlight build. Use Control Centre › Screen Recording. You need a second device signed in to another iCloud account, held next to you. AirDrop the file to the Mac and attach it under App Review Information › Attachment.

1. Start recording on the Home Screen, then launch Epistoli.
2. Type a first name, then tap **Create my key**.
3. Tap the QR button › **Scan**, scan the second device's **My code**, then add the contact. On the second device, scan this iPhone's code too (off camera is fine).
4. Open the chat. Send "Hello", then **+ › Photos** and send a photo. Show the reply from the second device.
5. Back on the chats list, tap **New group**, pick the contact, name it, then create it.
6. Go to **Settings › Backup › Back up now**. Show the six words, tick that they're written down, tap **Check your words**, type them, then back up. The status shows "Backed up".
7. In the chat, tap **… › Block**, confirm, then **Unblock**. Tap **… › Report…** to show the pre-filled Mail draft, then cancel it.
8. Optional, if time allows: delete the app, reinstall it from TestFlight, open it and show **Welcome back**.
9. Stop recording.

## Other App Review fields

| Field | Value |
|---|---|
| Sign-in required | **Unticked** (there are no accounts) |
| Contact name / phone | (your name and phone, typed in App Store Connect, not here) |
| Contact email | support@meltemiapps.co.uk |
| Attachment | the screen recording above |
