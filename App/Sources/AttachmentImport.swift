import CoreTransferable
import Foundation
import ImageIO
import UniformTypeIdentifiers
import EpistoliCore
import Messaging

/// Turns what the Photos and Files pickers return into an attachment, or a reason it can't be
/// sent. Every failure here becomes a message in the chat: nothing fails silently.
enum AttachmentImport {
    enum Failure: Error, Equatable, LocalizedError {
        case unreadable(String)
        case tooLarge
        case folder

        var errorDescription: String? {
            switch self {
            case .unreadable(let what): "Couldn't read \(what). Try again, or choose another."
            case .tooLarge: "That file is too large. Attachments can be up to \(AttachmentLimits.maxBytes / 1_048_576) MB."
            case .folder: "That's a folder. Choose a single file."
            }
        }
    }

    /// The longest side a photo is first scaled to when it's over the size limit.
    static let maxPhotoSide: CGFloat = 4096

    // MARK: Photos

    /// The image format of some bytes, read from the data itself.
    static func imageType(of data: Data) -> UTType? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let identifier = CGImageSourceGetType(source) as String? else { return nil }
        return UTType(identifier)
    }

    /// A photo or video read from the Photos picker. A photo over the limit is scaled down and
    /// sent as JPEG; a video over the limit can't be sent.
    static func photo(data: Data, type: UTType, now: Date = Date(),
                      limit: Int = AttachmentLimits.maxBytes) throws -> OutgoingAttachment {
        guard !data.isEmpty else { throw Failure.unreadable("that photo") }
        var data = data, type = type
        if data.count > limit {
            guard type.conforms(to: .image), let smaller = downscaledJPEG(data, limit: limit) else { throw Failure.tooLarge }
            data = smaller; type = .jpeg
        }
        return OutgoingAttachment(data: data, name: "\(type.conforms(to: .movie) ? "Video" : "Photo")-\(stamp(now)).\(type.preferredFilenameExtension ?? "jpg")",
                                  mime: type.preferredMIMEType ?? "application/octet-stream", source: .photos)
    }

    /// JPEG at most `maxPhotoSide` on the longest side. Lowers the quality, then the size, until
    /// it fits: a photo full of fine detail can stay over the limit at 4096 px.
    static func downscaledJPEG(_ data: Data, limit: Int) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        for side in [maxPhotoSide, 3072, 2048, 1600] {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: side,
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            for quality in [0.85, 0.7, 0.55, 0.4] {
                let out = NSMutableData()
                guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
                CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
                guard CGImageDestinationFinalize(dest) else { return nil }
                if out.length <= limit { return out as Data }
            }
        }
        return nil
    }

    // MARK: Files and iCloud Drive

    /// A file chosen in the Files picker (from the Files or the iCloud Drive button). Reads it
    /// through a file coordinator, so a file that's only in iCloud is downloaded first.
    static func file(at url: URL, source: AttachmentSource, limit: Int = AttachmentLimits.maxBytes) throws -> OutgoingAttachment {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var result: Result<OutgoingAttachment, any Error> = .failure(Failure.unreadable("that file"))
        NSFileCoordinator().coordinate(readingItemAt: url, options: [.withoutChanges], error: &coordinationError) { readURL in
            result = Result {
                let values = try readURL.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentTypeKey])
                if values.isDirectory == true { throw Failure.folder }
                if let size = values.fileSize, size > limit { throw Failure.tooLarge }
                let data = try Data(contentsOf: readURL)   // not mapped: the file may change once access ends
                guard data.count <= limit else { throw Failure.tooLarge }
                let type = values.contentType ?? UTType(filenameExtension: url.pathExtension)
                return OutgoingAttachment(data: data, name: url.lastPathComponent,
                                          mime: type?.preferredMIMEType ?? "application/octet-stream", source: source)
            }
        }
        if let coordinationError { throw coordinationError }
        return try result.get()
    }

    // MARK: Off the main thread

    /// `photo(data:type:)` on a background thread: scaling a large image takes a while.
    static func photoInBackground(_ media: PickedMedia) async throws -> OutgoingAttachment {
        try await Task.detached(priority: .userInitiated) { try photo(data: media.data, type: media.type) }.value
    }

    /// `file(at:source:)` on a background thread: a coordinated read waits for an iCloud download
    /// and must not block the main thread.
    static func fileInBackground(at url: URL, source: AttachmentSource) async throws -> OutgoingAttachment {
        // The coordinator's claim on the file is a lock too.
        try await AppLifetime.shared.during("Reading a file") {
            try await Task.detached(priority: .userInitiated) { try file(at: url, source: source) }.value
        }
    }

    private static func stamp(_ date: Date) -> String {
        date.formatted(.verbatim("\(year: .defaultDigits)\(month: .twoDigits)\(day: .twoDigits)-\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased))\(minute: .twoDigits)\(second: .twoDigits)",
                                 timeZone: .current, calendar: .current))
    }
}

/// What the Photos picker hands over: the item's bytes in the content type it chose. Photos and
/// Live Photos come as their still image; videos as a file, copied while the picker allows it.
struct PickedMedia: Transferable, Sendable {
    let data: Data
    let type: UTType

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(importedContentType: .heic) { PickedMedia(data: $0, type: .heic) }
        DataRepresentation(importedContentType: .jpeg) { PickedMedia(data: $0, type: .jpeg) }
        DataRepresentation(importedContentType: .png) { PickedMedia(data: $0, type: .png) }
        DataRepresentation(importedContentType: .image) { PickedMedia(data: $0, type: AttachmentImport.imageType(of: $0) ?? .image) }
        FileRepresentation(importedContentType: .movie) { received in
            let size = (try? received.file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard size <= AttachmentLimits.maxBytes else { throw AttachmentImport.Failure.tooLarge }
            let type = UTType(filenameExtension: received.file.pathExtension) ?? .quickTimeMovie
            return PickedMedia(data: try Data(contentsOf: received.file), type: type)
        }
    }
}

/// A file dropped on a chat, or dragged out of one on the Mac.
struct DroppedFile: Transferable, Sendable {
    let name: String
    let type: UTType?
    let content: @Sendable () async throws -> Data

    init(name: String, type: UTType?, content: @escaping @Sendable () async throws -> Data) {
        self.name = name
        self.type = type
        self.content = content
    }

    /// The bytes, or why they can't be sent.
    func attachment(limit: Int = AttachmentLimits.maxBytes) async throws -> OutgoingAttachment {
        let data = try await content()
        guard data.count <= limit else { throw AttachmentImport.Failure.tooLarge }
        return OutgoingAttachment(data: data, name: name, mime: type?.preferredMIMEType ?? "application/octet-stream", source: .files)
    }

    static var transferRepresentation: some TransferRepresentation {
        // Read while the drop still allows it; a failure is kept, and shown in the chat.
        FileRepresentation(contentType: .item) { file in
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Drag-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let safe = file.name.replacingOccurrences(of: "/", with: "-")
            let url = folder.appendingPathComponent(safe.isEmpty ? "attachment" : safe)
            try await file.content().write(to: url, options: [.completeFileProtection])
            return SentTransferredFile(url)
        } importing: { received in
            let url = received.file
            let result = Result { try AttachmentImport.file(at: url, source: .files) }
            return DroppedFile(name: url.lastPathComponent, type: UTType(filenameExtension: url.pathExtension)) { try result.get().data }
        }
    }
}

extension DroppedFile {
    /// An attachment dragged out of a chat.
    @MainActor
    init(message: ChatMessage, info: AttachmentInfo, data: @escaping @MainActor () -> Data?) {
        let name = info.name
        self.init(name: name, type: UTType(mimeType: info.mime)) {
            guard let found = await data() else { throw AttachmentImport.Failure.unreadable("that file") }
            return found
        }
    }
}
