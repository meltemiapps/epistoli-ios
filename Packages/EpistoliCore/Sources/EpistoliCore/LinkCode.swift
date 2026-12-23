import Foundation

/// The QR code a new device shows so that a phone can link it (docs/LINKED_DEVICES.md).
/// It holds a one-time public key and nothing secret: photographing it gives nobody the key.
public struct LinkCode: Equatable, Sendable {
    public static let version: UInt8 = 1
    /// Upper case, so it stays in the QR alphanumeric set, and different from a contact code.
    public static let prefix = "LINK:"
    public static let terminator: Character = "."
    public static let maxNameBytes = 64
    /// How long a code can be used after it was made.
    public static let lifetime: TimeInterval = 10 * 60
    /// Allowed difference between the two devices' clocks.
    public static let clockTolerance: TimeInterval = 5 * 60

    public enum Device: UInt8, Codable, Sendable {
        case phone = 1, tablet = 2, computer = 3
    }

    /// Random; names the exchange and makes the code usable once.
    public let id: Data
    /// The new device's one-time X25519 public key.
    public let publicKey: Data
    /// SHA-256 of a random number the new device reveals only after the phone has answered. It fixes
    /// the six digits before anybody can know them, so nobody can try keys until they match.
    public let commitment: Data
    public let created: Date
    /// Eight bytes of a hash of `id` and the iCloud account, so the phone can say "different Apple
    /// ID" without the code naming the account.
    public let accountTag: Data
    public let device: Device
    /// For example "MacBook Air". Shown on the phone before it approves.
    public let deviceName: String

    public enum DecodingError: Error, Equatable, Sendable {
        case notALinkCode, unsupportedVersion(UInt8), malformed
    }

    public init(id: Data, publicKey: Data, commitment: Data, created: Date, accountTag: Data, device: Device, deviceName: String) {
        precondition(id.count == 16 && publicKey.count == 32 && commitment.count == 32 && accountTag.count == 8)
        self.id = Data(id)
        self.publicKey = Data(publicKey)
        self.commitment = Data(commitment)
        // Whole seconds, so the value is the same after a round trip.
        self.created = Date(timeIntervalSince1970: max(0, created.timeIntervalSince1970.rounded(.down)))
        self.accountTag = Data(accountTag)
        self.device = device
        self.deviceName = ContactCode.truncated(deviceName, toBytes: Self.maxNameBytes)
    }

    /// version (1) | id (16) | public key (32) | commitment (32) | created, seconds since 1970 (8, big-endian) |
    /// account tag (8) | device kind (1) | name length (1) | name
    public var binary: Data {
        var out = Data([Self.version]) + id + publicKey + commitment
        let seconds = UInt64(created.timeIntervalSince1970)
        out.append(contentsOf: stride(from: 56, through: 0, by: -8).map { UInt8(truncatingIfNeeded: seconds >> UInt64($0)) })
        out.append(accountTag)
        out.append(device.rawValue)
        let name = Data(deviceName.utf8)
        out.append(UInt8(name.count)); out.append(name)
        return out
    }

    public var text: String { Self.prefix + Base45.encode(binary) + String(Self.terminator) }

    public static func looksLikeOne(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(prefix)
    }

    public init(text: String) throws(DecodingError) {
        var s = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard s.hasPrefix(Self.prefix), s.last == Self.terminator else { throw .notALinkCode }
        s = s.dropFirst(Self.prefix.count).dropLast()
        guard let data = try? Base45.decode(String(s)) else { throw .malformed }
        var reader = ContactCode.Reader(bytes: [UInt8](data))
        do {
            let version = try reader.byte()
            guard version == Self.version else { throw DecodingError.unsupportedVersion(version) }
            let id = Data(try reader.take(16)), key = Data(try reader.take(32)), commitment = Data(try reader.take(32))
            let seconds = try reader.take(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            let tag = Data(try reader.take(8))
            guard seconds <= UInt64(Payload.sentAtRange.upperBound.timeIntervalSince1970),
                  let device = Device(rawValue: try reader.byte()) else { throw DecodingError.malformed }
            let length = Int(try reader.byte())
            guard length <= Self.maxNameBytes, let name = String(bytes: try reader.take(length), encoding: .utf8),
                  reader.isAtEnd else { throw DecodingError.malformed }
            self.init(id: id, publicKey: key, commitment: commitment, created: Date(timeIntervalSince1970: TimeInterval(seconds)), accountTag: tag,
                      device: device, deviceName: name)
        } catch let error as DecodingError {
            throw error
        } catch {
            throw .malformed
        }
    }
}
