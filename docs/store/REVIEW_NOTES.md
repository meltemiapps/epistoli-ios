# App Review notes: Epistoli 1.0.0

Paste everything between the markers into App Store Connect › App Review Information › Notes. The limit is 4,000 characters, and `scripts/listing_check.py` counts it. The screen-recording script is in `RECORDING_SCRIPT.md`. The other App Review fields are listed at the end of this file.

<!-- notes:start -->
SCREEN RECORDING
A screen recording is attached. It was recorded on a physical iPhone running the latest iOS, with this build, and it starts from launching the app. It shows: creating a key, adding a contact by QR code, sending a message and a photo, a group, the key backup with six words, block and report, and Welcome back after reinstalling.

1. PURPOSE AND AUDIENCE
Epistoli is a private messenger for families and close friends. There are no accounts. Each person's identity is an OpenPGP key made on their own device, and people add each other by scanning each other's QR code in person, so they know the key is genuine. Messages, photos and files are encrypted end to end and delivered through the users' own iCloud. It's for families who want to keep in touch privately, without sign-ups, phone numbers, advertising or tracking.

2. HOW TO TEST
There's no sign-in and no demo account, because identity is the key on the device, so there's nothing to log in to. Messaging needs two devices, because contacts are added by scanning each other's QR code.

Prerequisites: two iPhones or iPads, each signed in to a different iCloud account, with camera access allowed when asked.

On each device:
1. Open Epistoli and type a name. The first screen links to the Terms ("By continuing you agree to the Terms"). Tap "Create my key".
2. Device A: tap the QR button (top right) › My code. Device B: tap the QR button › Scan, point the camera at A's code, then add the contact. Swap roles so each has the other.
3. Open the chat and send a message. Tap + › Photos to send a photo.
4. Groups: tap "New group" on the chats list.
5. Key backup: Settings › Backup › Back up now. Write down the six words, then type them back.
6. Block: in a chat, tap … › Block, or open the contact › Block. A blocked contact's messages and invitations are dropped.
7. Report: tap … › Report… in the same places. This opens a pre-filled email to support@meltemiapps.co.uk in Mail. Reports are reviewed within 24 hours. The contact email is also on the support page: https://meltemiapps.github.io/epistoli-ios/support.html
8. Welcome back: delete and reinstall the app. It offers to keep the key or restore from the iCloud backup.

With one device: steps 1, 2 (My code), 5 and 8 work on their own. The attached recording and the screenshots show messaging between two devices.

3. EXTERNAL SERVICES
Apple CloudKit only: it delivers messages and keeps the encrypted key backup in the user's own iCloud. Push alerts come through CloudKit subscriptions and contain fixed "New message" text, never message content.

GopenPGP (OpenPGP) and SQLCipher (the local encrypted database) are on-device libraries, not services.

There are no third-party services: no analytics, advertising, tracking, AI, payment or sign-in provider, and no developer server.

4. REGIONAL DIFFERENCES
The app is identical everywhere it's offered. It isn't offered in France or mainland China.

5. REGULATED INDUSTRY / THIRD-PARTY MATERIAL
Not applicable. It's a personal messenger with no regulated services and no third-party content.

No accounts, no In-App Purchases and no paid features. The only user-generated content is private user-to-user messages, with block and report.
<!-- notes:end -->

## Other App Review fields

| Field | Value |
|---|---|
| Sign-in required | **Unticked** (there are no accounts) |
| Contact name / phone | (your name and phone, typed in App Store Connect, not here) |
| Contact email | support@meltemiapps.co.uk |
| Attachment | the screen recording (`RECORDING_SCRIPT.md`) |
