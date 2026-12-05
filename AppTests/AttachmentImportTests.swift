import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
import EpistoliCore
@testable import Epistoli

/// Importing from the Photos picker (through NSItemProvider, as PhotosPickerItem does) and from
/// the Files picker. Bug A: none of these may fail silently.
struct AttachmentImportTests {
    // MARK: Fixtures

    /// A noisy image (noise compresses badly, so a big one makes a big file).
    static func image(width: Int, height: Int) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let buffer = context.data!.bindMemory(to: UInt32.self, capacity: width * height)
        var seed: UInt32 = 0x1234_5678
        for i in 0..<(width * height) { seed = seed &* 1_664_525 &+ 1_013_904_223; buffer[i] = seed }
        return context.makeImage()!
    }

    static func encode(_ image: CGImage, as type: UTType, quality: Double = 1.0) -> Data {
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        #expect(CGImageDestinationFinalize(dest))
        return out as Data
    }

    static func load(_ provider: NSItemProvider) async throws -> PickedMedia {
        try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadTransferable(type: PickedMedia.self) { continuation.resume(with: $0) }
        }
    }

    static func provider(_ items: [(String, Data)]) -> NSItemProvider {
        let provider = NSItemProvider()
        for (type, data) in items {
            provider.registerDataRepresentation(forTypeIdentifier: type, visibility: .all) { done in
                done(data, nil); return nil
            }
        }
        return provider
    }

    // MARK: Photos

    @Test func heicPhotoIsSentAsHEIC() async throws {
        let heic = Self.encode(Self.image(width: 800, height: 600), as: .heic, quality: 0.8)
        let media = try await Self.load(Self.provider([(UTType.heic.identifier, heic)]))
        #expect(media.type == .heic)
        let attachment = try AttachmentImport.photo(data: media.data, type: media.type)
        #expect(attachment.mime == "image/heic")
        #expect(attachment.name.hasSuffix(".heic"))
        #expect(attachment.source == .photos)
        #expect(attachment.data == heic)
    }

    /// A Live Photo offers a bundle (still and video) and its still: the still is sent.
    @Test func livePhotoSendsItsStill() async throws {
        let still = Self.encode(Self.image(width: 640, height: 480), as: .heic, quality: 0.8)
        let provider = Self.provider([("com.apple.live-photo-bundle", Data("bundle".utf8)), (UTType.heic.identifier, still)])
        let media = try await Self.load(provider)
        #expect(media.type == .heic)
        #expect(media.data == still)
        let attachment = try AttachmentImport.photo(data: media.data, type: media.type)
        #expect(attachment.mime == "image/heic")
    }

    /// A large JPEG over the limit is scaled down (longest side 4096 or less) and re-encoded to
    /// fit, even when it's all fine detail (noise), which stays large at 4096 px.
    @Test func largeJPEGIsScaledToFit() throws {
        let big = Self.encode(Self.image(width: 6000, height: 4000), as: .jpeg, quality: 1.0)
        let limit = 3 * 1_048_576
        #expect(big.count > limit)
        let attachment = try AttachmentImport.photo(data: big, type: .jpeg, limit: limit)
        #expect(attachment.data.count <= limit)
        #expect(attachment.mime == "image/jpeg")
        let source = CGImageSourceCreateWithData(attachment.data as CFData, nil)!
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as! [CFString: Any]
        let w = props[kCGImagePropertyPixelWidth] as! Int, h = props[kCGImagePropertyPixelHeight] as! Int
        #expect(max(w, h) <= 4096)
        #expect(w > h)
    }

    @Test func jpegUnderTheLimitIsUnchanged() throws {
        let jpeg = Self.encode(Self.image(width: 400, height: 300), as: .jpeg, quality: 0.8)
        let attachment = try AttachmentImport.photo(data: jpeg, type: .jpeg)
        #expect(attachment.data == jpeg)
        #expect(attachment.name.hasPrefix("Photo-"))
    }

    @Test func videoOverTheLimitIsRefused() {
        #expect(throws: AttachmentImport.Failure.tooLarge) {
            try AttachmentImport.photo(data: Data(count: 2048), type: .mpeg4Movie, limit: 1024)
        }
    }

    @Test func videoIsReadFromItsFile() async throws {
        let movie = Data((0..<4096).map { UInt8($0 % 251) })
        let media = try await Self.load(Self.provider([(UTType.mpeg4Movie.identifier, movie)]))
        #expect(media.type.conforms(to: .movie))
        #expect(media.data == movie)
        let attachment = try AttachmentImport.photo(data: media.data, type: media.type)
        #expect(attachment.name.hasPrefix("Video-"))
    }

    @Test func emptyOrUnreadablePhotoIsAnError() {
        #expect(throws: AttachmentImport.Failure.unreadable("that photo")) {
            try AttachmentImport.photo(data: Data(), type: .jpeg)
        }
        // Over the limit and not an image the scaler can read.
        #expect(throws: AttachmentImport.Failure.tooLarge) {
            try AttachmentImport.photo(data: Data(count: 4096), type: .jpeg, limit: 1024)
        }
    }

    // MARK: Files

    private func tempFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func localFileIsRead() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Shopping list.txt")
        try Data("milk, bread\n".utf8).write(to: url)
        let files = try AttachmentImport.file(at: url, source: .files)
        #expect(files.name == "Shopping list.txt")
        #expect(files.mime == "text/plain")
        #expect(files.source == .files)
        #expect(files.data == Data("milk, bread\n".utf8))
        // The iCloud Drive button opens the same picker; the source is the button's.
        #expect(try AttachmentImport.file(at: url, source: .iCloudDrive).source == .iCloudDrive)
    }

    @Test func folderTooLargeAndMissingFilesAreErrors() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(throws: AttachmentImport.Failure.folder) { try AttachmentImport.file(at: folder, source: .files) }

        let big = folder.appendingPathComponent("big.bin")
        try Data(count: 4096).write(to: big)
        #expect(throws: AttachmentImport.Failure.tooLarge) { try AttachmentImport.file(at: big, source: .files, limit: 1024) }

        #expect(throws: (any Error).self) {
            try AttachmentImport.file(at: folder.appendingPathComponent("missing.pdf"), source: .files)
        }
    }

    @Test @MainActor func everyFailureHasWords() {
        for failure in [AttachmentImport.Failure.unreadable("that photo"), .tooLarge, .folder] {
            let text = AppModel.describe(attachmentError: failure, what: "that photo")
            #expect(!text.isEmpty)
        }
        #expect(AppModel.describe(attachmentError: CocoaError(.fileReadNoPermission), what: "that file").hasPrefix("Couldn't attach that file"))
    }
}
