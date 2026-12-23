import Foundation
import Testing
@testable import EpistoliCore

@Suite struct LinkCodeTests {
    private func code(name: String = "MacBook Air", device: LinkCode.Device = .computer) -> LinkCode {
        LinkCode(id: Data(0..<16), publicKey: Data(100..<132), commitment: Data(40..<72), created: Date(timeIntervalSince1970: 1_800_000_000.7),
                 accountTag: Data(1...8), device: device, deviceName: name)
    }

    @Test(arguments: ["MacBook Air", "", "iPad της Μαρίας", String(repeating: "ω", count: 200)])
    func roundTrip(name: String) throws {
        let original = code(name: name)
        let read = try LinkCode(text: "  " + original.text + "\n")
        #expect(read == original)
        #expect(read.deviceName.utf8.count <= LinkCode.maxNameBytes)
        #expect(LinkCode.looksLikeOne(original.text))
        // Every character is in the QR alphanumeric set, so the code stays small.
        let alphanumeric = Set("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ $%*+-./:")
        #expect(original.text.allSatisfy(alphanumeric.contains))
    }

    @Test func refusesOtherCodesAndDamage() {
        #expect(throws: LinkCode.DecodingError.notALinkCode) { try LinkCode(text: "KEY:ABC.") }
        #expect(throws: LinkCode.DecodingError.notALinkCode) { try LinkCode(text: "https://example.com") }
        let text = code().text
        #expect(throws: LinkCode.DecodingError.notALinkCode) { try LinkCode(text: String(text.dropLast())) }
        for cut in 1..<20 {
            #expect(throws: LinkCode.DecodingError.self) { try LinkCode(text: String(text.dropLast(cut + 1)) + ".") }
        }
        var newer = code().binary; newer[0] = 2
        #expect(throws: LinkCode.DecodingError.unsupportedVersion(2)) { try LinkCode(text: "LINK:" + Base45.encode(newer) + ".") }
        #expect(throws: LinkCode.DecodingError.malformed) { try LinkCode(text: "LINK:" + Base45.encode(code().binary + [0]) + ".") }
    }

    @Test func aContactCodeReaderRefusesALinkCode() {
        #expect(throws: ContactCode.DecodingError.notAContactCode) { try ContactCode(text: code().text) }
    }
}

@Suite struct CounterLimitTests {
    static let two32: UInt64 = 1 << 32
    static let two62: UInt64 = 1 << 62
    static let accepted: [(UInt64, UInt64)] = [(1, 0), (5, 9), (two32, 0), (two62, two62 - 1)]
    static let tooFar: [(UInt64, UInt64)] = [(two32 + 1, 0), (two62 + 1, two62), (UInt64(Int64.max) + 1, 0), (.max, .max)]

    @Test(arguments: accepted) func accepts(received: UInt64, local: UInt64) {
        #expect(Lamport.accepted(received, local: local) == received)
    }

    @Test(arguments: tooFar) func countsAsTheNext(received: UInt64, local: UInt64) {
        #expect(Lamport.accepted(received, local: local) == min(local, Self.two62) + 1)
    }

    @Test func profileAddresses() {
        let a = TransportAddress.newProfile(), b = TransportAddress.newProfile()
        #expect(a != b && a.isProfile && b.isProfile)
        #expect(TransportAddress(rawValue: a.rawValue) == a)
        #expect(!TransportAddress(rawValue: "icloud:_abc")!.isProfile)
        #expect(!TransportAddress(rawValue: "icloud-profile:xyz")!.isProfile)
    }

    @Test func keyChangeRoundTripAndNotices() throws {
        let content = MessageContent.keyChange(publicKey: Data([1, 2, 3]))
        #expect(try WireJSON.decoder.decode(MessageContent.self, from: WireJSON.encoder.encode(content)) == content)
        #expect(content.isNotice && MessageContent.pgpSetting(on: true).isNotice && !MessageContent.text("x").isNotice)
    }
}
