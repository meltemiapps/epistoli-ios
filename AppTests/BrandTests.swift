import Foundation
import Testing
@testable import Epistoli

@Suite struct BrandTests {
    @Test func displayNameIsGreek() {
        #expect(Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String == "Επιστολή")
    }

    @Test func bundleIdentifier() {
        #expect(Bundle.main.bundleIdentifier == "com.meltemiapps.epistoli")
    }

    @Test func brandGuardFindsNoProblems() {
        #expect(BrandGuard.problems() == [])
    }

    @Test func cameraUsageDescription() {
        #expect(Brand.string(for: "NSCameraUsageDescription") == "Scan a family member's Επιστολή code to add their key")
    }

    // Apple's App Encryption Documentation form (standard algorithms, not distributed in France)
    // says no documents are needed and to declare NO.
    @Test func declaresNoNonExemptEncryption() {
        #expect(Bundle.main.object(forInfoDictionaryKey: "ITSAppUsesNonExemptEncryption") as? Bool == false)
    }

    @Test func reportGoesToTheSupportAddress() {
        #expect(Brand.string(for: "SupportEmail") == "support@meltemiapps.co.uk")
    }

    @Test func hasAnAppIcon() {
        #expect(Bundle.main.object(forInfoDictionaryKey: "CFBundleIconName") as? String == "AppIcon")
    }

    @Test func compatibilityModeNeverSet() {
        #expect(Bundle.main.object(forInfoDictionaryKey: "UIDesignRequiresCompatibility") == nil)
    }
}
