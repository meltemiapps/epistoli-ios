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

    @Test func termsLinkPointsToThePublishedTerms() {
        #expect(Brand.string(for: "TermsURL") == "https://meltemiapps.github.io/epistoli-ios/terms.html")
    }

    @Test func privacyManifestDeclaresNoTrackingOrCollection() throws {
        let url = try #require(Bundle.main.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
        let manifest = try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any])
        #expect(manifest["NSPrivacyTracking"] as? Bool == false)
        #expect((manifest["NSPrivacyTrackingDomains"] as? [Any])?.isEmpty == true)
        #expect((manifest["NSPrivacyCollectedDataTypes"] as? [Any])?.isEmpty == true)
        let types = (manifest["NSPrivacyAccessedAPITypes"] as? [[String: Any]] ?? []).compactMap { $0["NSPrivacyAccessedAPIType"] as? String }
        #expect(Set(types) == ["NSPrivacyAccessedAPICategoryUserDefaults", "NSPrivacyAccessedAPICategoryFileTimestamp",
                               "NSPrivacyAccessedAPICategorySystemBootTime"])
    }

    @Test func hasAnAppIcon() {
        #expect(Bundle.main.object(forInfoDictionaryKey: "CFBundleIconName") as? String == "AppIcon")
    }

    @Test func compatibilityModeNeverSet() {
        #expect(Bundle.main.object(forInfoDictionaryKey: "UIDesignRequiresCompatibility") == nil)
    }
}
