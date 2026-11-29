# Contact code ("My code")

The QR code a person shows so a family member can add them. It carries a **public** key, its fingerprint, a random mailbox ID, a transport address and a suggested display name. It never carries a private key: the encoder takes only a public key, and the decoder refuses any code whose key packets are private (`ContactCodec.read` → `invalidKey`).

Code: `Packages/EpistoliCore/Sources/EpistoliCore/ContactCode.swift` (encoding) and `Packages/KeyExchange/Sources/KeyExchange/ContactCodec.swift` (key checks).

## Binary form (version 2)

| Field | Size | Notes |
|---|---|---|
| version | 1 byte | `0x02` |
| fingerprint | 20 bytes | OpenPGP v4 fingerprint of the key below |
| mailbox | 16 bytes | Random mailbox ID (below) |
| address length | 1 byte | at most 128 |
| address | variable | UTF-8 `scheme:value`, printable ASCII. v1: `loopback:<32 hex>` (section 4), later `icloud:…` (section 5) |
| name length | 1 byte | at most 64 |
| name | variable | UTF-8, cut to 64 bytes on a character boundary |
| key length | 2 bytes | big-endian, 1 to 4096 |
| key | variable | binary OpenPGP public key packets (GopenPGP, Ed25519 primary key + X25519 subkey, v4) |

Nothing may follow the key. Version 1 (without the mailbox ID) was made only by pre-release builds; reading one says the code is from an older version.

## Mailbox ID

A random 128-bit value, made once at onboarding with the system's cryptographic random generator and kept with the identity (`IdentityStore`). It survives a rename and the Debug "Simulate new phone"; a new identity gets a new one.
- **What it's for:** invitations to a new chat are left in CloudKit's public database under it (`Invite.recipient`, written as 32 lowercase hex digits; `docs/CLOUDKIT.md`). Only people who have your code know it, so only they can file or find invitations for you.
- **What it never is:** a name, email address, Apple ID, iCloud user ID, phone number or key fingerprint, nor derived from any of them.
- **Where it travels:** only inside this code. It is not in group member lists, so someone you were introduced to in a group has no mailbox ID for you until they add you by code.
- **On the contact:** saved with the contact. A newer code (for example from a new phone) replaces it; a group introduction never clears it. The key's OpenPGP user ID is always `-`: the name travels in the code and the profile, not in the key. That way the key reveals no name, a rename never needs a new key, and a Greek name (2 bytes per letter) is not stored twice.

## Text form

`KEY:` + Base45 (RFC 9285) of the binary form + `.`

Base45's 45 characters are exactly the QR alphanumeric set, so CoreImage encodes the text in alphanumeric mode (5.5 bits per character). That makes the QR code smaller than Base64 would (Base64 needs byte mode, 8 bits per character). The trailing `.` means a trimmed trailing space (a valid Base45 character) is detected rather than silently corrupting the code. The same text is what "Copy code as text" puts on the clipboard.

## Size

Measured by `KeyExchangeTests` and `EpistoliTests/ContactCodeSizeTests`:

| | Bytes / characters | QR (level M) |
|---|---|---|
| Public key | 483 bytes | |
| Binary code, 5-letter Greek name | about 576 bytes | |
| Text code, 5-letter Greek name | 868 characters | version 19, 93 × 93 modules |
| Text code, 33-letter Greek name | 949 characters | version 20, 97 × 97 modules |

The mailbox ID added 24 characters and didn't change the QR version.

Error correction is level M (about 15% of the symbol can be damaged, for example by screen glare).

## Checks on reading

1. `KEY:` prefix and `.` terminator, else "not a contact code" (some other QR code).
2. Version 2, else "made by a newer version" (or, for version 1, "made by an older test version").
3. Exact lengths, no trailing bytes, valid UTF-8 and address, else "damaged".
4. The key parses as a **public** key that can encrypt and verify now (not expired or revoked), else "invalid key".
5. The key's fingerprint equals the fingerprint field, else "doesn't match its key".

## Verification and key changes

- A code read by the camera is `scannedInPerson`: the contact is **Verified**. A pasted code is `receivedOtherwise`: **Unverified**. Scanning the same key in person later upgrades the contact. A pasted code never downgrades it.
- Contacts are identified by address. A new key for a known address (for example a new phone) is a **key change**: the old key stays in the key history, and unless the new key was scanned in person the contact shows a key-change warning until it is. The app warns before sending while the warning is set (section 4).
- Your own code, or a key already used by another contact, is refused.
