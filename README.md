# Επιστολή (Epistoli)

<a href="https://apps.apple.com/app/id6840466199"><img src="https://tools.applemarketingtools.com/api/badges/download-on-the-app-store/black/en-us" alt="Download on the App Store" height="40"></a>

Website: [meltemiapps.co.uk/epistoli](https://meltemiapps.co.uk/epistoli/)

An open-source, serverless family messenger for iPhone, iPad and Mac.

There is no Epistoli server. Messages travel through the user's own cloud storage (iCloud in v1). Each chat can use OpenPGP end-to-end encryption, which is on by default. With PGP off, messages are still protected in transit by TLS and stored by the user's own cloud provider. Without PGP that provider can read them, and the app says so.

- iOS, iPadOS and macOS 26 or later, Swift 6, SwiftUI. The Mac app is native (target `EpistoliMac`) and shares every package and screen with the iOS app.
- Several devices per person (`docs/LINKED_DEVICES.md`) and several profiles per device (`docs/PROFILES.md`)
- No analytics, crash reporting, ads or tracking. App Store privacy label: Data Not Collected.

## Availability

v1 is not available in France. See `docs/TRADEMARK_AUDIT.md`.

## Building

Needs Xcode 26 or later, Go 1.27.4 and XcodeGen:

```sh
brew install go xcodegen
scripts/bootstrap.sh     # fetch GRDB+SQLCipher, build the GopenPGP xcframework, generate the project
open Epistoli.xcodeproj
```

Schemes: `Epistoli` and `EpistoliMac` (apps and unit tests), `EpistoliScreenshots` and `EpistoliMacUI` (UI tests), `EpistoliMacMenus` (Mac menu tests). `scripts/test_packages.sh` runs the package tests, plain or with a sanitizer. `scripts/upgrade_test.sh` installs the App Store version on a simulator and updates it.

`Vendor/` and the `.xcodeproj` are generated and not committed. `scripts/build_gopenpgp.sh` builds GopenPGP reproducibly and checks the result against `scripts/gopenpgp.lock`. Brand strings live only in `Config/Base.xcconfig`; `scripts/brand_check.sh` enforces this.

## Licence

GPL-3.0-only. See `LICENSE`. Third-party components and their licences are listed in `docs/THIRD_PARTY_NOTICES.md`. Contributions need a DCO sign-off; see `CONTRIBUTING.md`.

Επιστολή™ and Epistoli™ are trademarks of Meltemi Apps. The GPL covers the code, not the name.
