import Testing
@testable import Epistoli

/// The note under every passphrase field while six list words are typed (1.0.0 (4)).
@MainActor @Suite struct PassphraseFieldTests {
    @Test func namesWordsNotInTheList() {
        #expect(PassphraseField.unrecognizedHint("harbor lantern velvet") == nil)
        #expect(PassphraseField.unrecognizedHint("harbor lanturn velvet ") == "Word 2 isn't in the word list. Check its spelling.")
        #expect(PassphraseField.unrecognizedHint("harbor lanturn velvet candel ripple pebble")
                == "Words 2 and 4 aren't in the word list. Check their spelling.")
        #expect(PassphraseField.unrecognizedHint("harbor lanturn velvet candel rippel pebble")
                == "Words 2, 4 and 5 aren't in the word list. Check their spelling.")
        #expect(PassphraseField.unrecognizedHint("Kalimera Thessaloniki 2026") == nil)
    }
}
