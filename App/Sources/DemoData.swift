#if DEBUG || DEMO_DATA
import CryptoKit
import Foundation
import SwiftUI
import EpistoliCore
import KeyExchange
import Messaging
import SealedCrypto

/// Debug builds (and Release test builds with DEMO_DATA) only: App Store screenshots and UI tests with fictional people (scripts/store_screenshots.sh).
///
/// Launch with `-demo.data YES`. The app erases whatever this simulator had, switches to a private
/// loopback folder (nothing is sent anywhere) and fills the real stores: a new identity, five
/// contacts with their own keys "scanned in person", Greek and English chats with a photo, and a
/// sealed key backup that the ledger records, so Settings shows the backup as up to date.
/// Every name and message here is made up.
enum DemoData {
    static let flag = "demo.data"
    static var isRequested: Bool { UserDefaults.standard.bool(forKey: flag) }

    /// The passphrase of the demo backup (fictional, used only on simulators).
    static let passphrase = "harbor velvet candle ripple pebble lantern"

    private struct Person {
        let name: String
        let address: TransportAddress
        let key: PGPPublicKey
    }

    private struct Line {
        let from: Person?          // nil: me
        let minutesAgo: Int
        let text: String?
        var photo: Bool = false
    }

    /// Today at 09:41, the time the screenshot script puts in the status bar, so message times
    /// and "Backed up … at" agree with it whenever the screenshots are taken.
    static var storeClock: Date {
        Calendar.current.date(bySettingHour: 9, minute: 41, second: 0, of: Date()) ?? Date()
    }

    static func seed(into env: AppEnvironment, now: Date = storeClock) throws {
        func ago(_ minutes: Int) -> Date { now.addingTimeInterval(TimeInterval(-minutes * 60)) }

        let me = try env.identities.create(displayName: "Eleni")
        let grandma = try person("Γιαγιά Μαρίνα")
        let alex = try person("Alex")
        let nikos = try person("Nikos")
        let rena = try person("Θεία Ρένα")
        let sofia = try person("Sofia")

        // Added in person, a few weeks ago.
        for (index, p) in [grandma, alex, nikos, rena, sofia].enumerated() {
            let offer = OfferedKey(displayName: p.name, address: p.address, fingerprint: p.key.fingerprint.hex,
                                   publicKey: p.key.data, source: .scannedInPerson, mailbox: .random())
            _ = try env.contacts.offer(offer, from: me, now: ago(60 * 24 * (30 - index)))
        }

        let day = 60 * 24
        try chat(env, me: me, with: [nikos], title: nil, now: now, lines: [
            Line(from: nikos, minutesAgo: 2 * day + 95, text: "Did the plumber come in the end?"),
            Line(from: nil, minutesAgo: 2 * day + 80, text: "Yes, all fixed. Τα λέμε το βράδυ!"),
            Line(from: nikos, minutesAgo: 2 * day + 78, text: "👍"),
        ])
        try chat(env, me: me, with: [grandma], title: nil, now: now, lines: [
            Line(from: grandma, minutesAgo: day + 120, text: "Καλημέρα κορίτσι μου! Πήρες τα φάρμακα από το φαρμακείο;"),
            Line(from: nil, minutesAgo: day + 110, text: "Καλημέρα γιαγιά! Ναι, σου τα φέρνω το απόγευμα."),
            Line(from: grandma, minutesAgo: day + 100, text: "Να 'σαι καλά. Σε φιλώ πολύ ❤️"),
        ])
        try chat(env, me: me, with: [grandma, alex, nikos], title: "Οικογένεια", now: now, lines: [
            Line(from: grandma, minutesAgo: 300, text: "Την Κυριακή τραπέζι στο σπίτι, ελάτε όλοι στη μία."),
            Line(from: nikos, minutesAgo: 280, text: "Εγώ φέρνω το γλυκό 🍰"),
            Line(from: nil, minutesAgo: 270, text: "Τέλεια! Θα φέρω κρασί."),
            Line(from: alex, minutesAgo: 75, text: "I'm back on Saturday, so count me in!"),
        ])
        try chat(env, me: me, with: [alex], title: nil, now: now, lines: [
            Line(from: alex, minutesAgo: 190, text: "Morning! The ferry left Piraeus on time."),
            Line(from: nil, minutesAgo: 185, text: "Καλό ταξίδι! Message me when you get to Naxos."),
            Line(from: alex, minutesAgo: 42, text: nil, photo: true),
            Line(from: alex, minutesAgo: 41, text: "The harbour from the deck. Grandma would love this."),
            Line(from: nil, minutesAgo: 30, text: "Beautiful 😍 Send it to γιαγιά too!"),
        ])

        // The backup, made after the last contact was added: sealed for real and kept in the
        // loopback folder, as it would be in iCloud.
        let contents = KeyBackupContents(identity: me, contacts: try env.contacts.all(), now: ago(20))
        let folder = env.loopbackRoot.appendingPathComponent("backup", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try KeyBackup.seal(contents, passphrase: passphrase).write(to: folder.appendingPathComponent("KeyBackup.pgp"), options: .atomic)
        try env.ledger.record(contents, at: ago(20))

        try env.installMarker.write()
        UserDefaults.standard.set(true, forKey: AppModel.offeredOnceKey)
    }

    private static func person(_ name: String) throws -> Person {
        let key = try SealedCrypto.publicKey(of: SealedCrypto.generateIdentity(name: IdentityStore.keyUserID))
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let address = TransportAddress(scheme: "loopback", value: bytes.map { String(format: "%02x", $0) }.joined())!
        return Person(name: name, address: address, key: key)
    }

    private static func chat(_ env: AppEnvironment, me: Identity, with people: [Person], title: String?, now: Date, lines: [Line]) throws {
        guard let first = lines.first else { return }
        let id: ConversationID
        if people.count == 1, let direct = ConversationID.direct(me.address, people[0].address) {
            id = direct
        } else {
            id = .newGroup()
        }
        let start = now.addingTimeInterval(TimeInterval(-first.minutesAgo * 60 - 60))
        try env.conversations.create(id, title: title, members: people.map(\.address), now: start)
        for (index, line) in lines.enumerated() {
            let sentAt = now.addingTimeInterval(TimeInterval(-line.minutesAgo * 60))
            var attachment: Data?
            let content: MessageContent
            if line.photo {
                let data = harbourPhoto()
                attachment = data
                content = .attachment(AttachmentInfo(blob: UUID(), name: "Naxos harbour.jpg", mime: "image/jpeg", size: data.count,
                                                     source: .photos,
                                                     blobSHA256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()))
            } else {
                content = .text(line.text ?? "")
            }
            let message = ChatMessage(id: UUID(), conversation: id, sender: line.from?.address ?? me.address,
                                      outgoing: line.from == nil, lamport: UInt64(index + 1), sentAt: sentAt,
                                      pgp: true, content: content)
            try env.conversations.insert(message, attachment: attachment, now: sentAt)
            // Everything has been read, except the newest message in the family group.
            if title == nil || index < lines.count - 1 { try env.conversations.markRead(id) }
        }
    }

    /// A drawn harbour scene (no real photo, so no location or camera data).
    static func harbourPhoto() -> Data {
        let size = CGSize(width: 1600, height: 1200)
        let image = Bitmap.image(width: Int(size.width), height: Int(size.height)) { cg in
            let space = CGColorSpaceCreateDeviceRGB()
            func gradient(_ top: UIColor, _ bottom: UIColor, from y0: CGFloat, to y1: CGFloat) {
                let g = CGGradient(colorsSpace: space, colors: [top.cgColor, bottom.cgColor] as CFArray, locations: [0, 1])!
                cg.saveGState()
                cg.clip(to: CGRect(x: 0, y: y0, width: size.width, height: y1 - y0))
                cg.drawLinearGradient(g, start: CGPoint(x: 0, y: y0), end: CGPoint(x: 0, y: y1), options: [])
                cg.restoreGState()
            }
            // Sky and sea.
            gradient(UIColor(red: 0.42, green: 0.71, blue: 0.93, alpha: 1), UIColor(red: 0.86, green: 0.93, blue: 0.98, alpha: 1), from: 0, to: 700)
            gradient(UIColor(red: 0.12, green: 0.53, blue: 0.80, alpha: 1), UIColor(red: 0.04, green: 0.18, blue: 0.31, alpha: 1), from: 700, to: 1200)
            // Sun.
            cg.setFillColor(UIColor(red: 1, green: 0.96, blue: 0.82, alpha: 1).cgColor)
            cg.fillEllipse(in: CGRect(x: 1220, y: 120, width: 150, height: 150))
            // Islet with the marble gate.
            cg.setFillColor(UIColor(red: 0.78, green: 0.70, blue: 0.56, alpha: 1).cgColor)
            cg.fillEllipse(in: CGRect(x: 80, y: 610, width: 560, height: 180))
            cg.setFillColor(UIColor(red: 0.97, green: 0.96, blue: 0.92, alpha: 1).cgColor)
            cg.fill(CGRect(x: 250, y: 420, width: 46, height: 250))
            cg.fill(CGRect(x: 424, y: 420, width: 46, height: 250))
            cg.fill(CGRect(x: 230, y: 392, width: 260, height: 46))
            // Hill with white houses and blue doors.
            cg.setFillColor(UIColor(red: 0.70, green: 0.62, blue: 0.48, alpha: 1).cgColor)
            cg.fillEllipse(in: CGRect(x: 820, y: 470, width: 980, height: 520))
            for (x, y, w, h) in [(930, 560, 120, 110), (1070, 520, 140, 150), (1230, 560, 110, 110), (1360, 600, 150, 100),
                                 (1000, 650, 130, 80), (1170, 640, 160, 90), (1520, 640, 120, 80)] as [(CGFloat, CGFloat, CGFloat, CGFloat)] {
                cg.setFillColor(UIColor.white.cgColor)
                cg.fill(CGRect(x: x, y: y, width: w, height: h))
                cg.setFillColor(UIColor(red: 0.12, green: 0.45, blue: 0.85, alpha: 1).cgColor)
                cg.fill(CGRect(x: x + w / 2 - 12, y: y + h - 42, width: 24, height: 42))
            }
            // A small boat.
            cg.setFillColor(UIColor.white.cgColor)
            cg.addLines(between: [CGPoint(x: 700, y: 900), CGPoint(x: 900, y: 900), CGPoint(x: 860, y: 950), CGPoint(x: 740, y: 950)])
            cg.closePath()
            cg.fillPath()
            cg.setFillColor(UIColor(red: 0.85, green: 0.30, blue: 0.20, alpha: 1).cgColor)
            cg.fill(CGRect(x: 740, y: 885, width: 120, height: 15))
        }
        return image.flatMap { Bitmap.jpeg($0, quality: 0.85) } ?? Data()
    }
}
#endif
