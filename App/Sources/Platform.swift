import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import EpistoliCore

// The few places where iOS and macOS differ. Everything else in the app is the same code.

#if os(macOS)
import AppKit
typealias UIColor = NSColor
typealias UIImage = NSImage

extension NSImage {
    var cgImage: CGImage? { cgImage(forProposedRect: nil, context: nil, hints: nil) }

    func jpegData(compressionQuality: CGFloat) -> Data? {
        cgImage.flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .jpeg, properties: [.compressionFactor: compressionQuality]) }
    }
}

extension Image {
    init(uiImage: NSImage) { self.init(nsImage: uiImage) }
}

extension Color {
    init(uiColor: NSColor) { self.init(nsColor: uiColor) }
}
#else
import UIKit
#endif

extension UIColor {
    /// Red, green, blue and alpha in sRGB.
    var rgba: (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        #if os(macOS)
        (usingColorSpace(.sRGB) ?? .black).getRed(&r, green: &g, blue: &b, alpha: &a)
        #else
        getRed(&r, green: &g, blue: &b, alpha: &a)
        #endif
        return (r, g, b, a)
    }
}

@MainActor
enum Platform {
    static func copy(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }

    /// Where the person can allow the camera again after refusing it.
    static var cameraSettings: URL? {
        #if os(macOS)
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")
        #else
        URL(string: UIApplication.openSettingsURLString)
        #endif
    }

    static func registerForPushes() {
        #if os(macOS)
        NSApplication.shared.registerForRemoteNotifications()
        #else
        UIApplication.shared.registerForRemoteNotifications()
        #endif
    }

    static var isActive: Bool {
        #if os(macOS)
        NSApplication.shared.isActive
        #else
        UIApplication.shared.applicationState == .active
        #endif
    }

    /// How this device appears in the list of linked devices.
    static var deviceName: String {
        #if DEBUG || DEMO_DATA
        // Never the real name in screenshots.
        if DemoData.isRequested { return deviceKind == .computer ? "MacBook Air" : deviceKind == .tablet ? "iPad" : "iPhone" }
        #endif
        #if os(macOS)
        return Host.current().localizedName ?? "Mac"
        #else
        return UIDevice.current.name
        #endif
    }

    static var deviceKind: LinkCode.Device {
        #if os(macOS)
        .computer
        #else
        UIDevice.current.userInterfaceIdiom == .pad ? .tablet : .phone
        #endif
    }

    /// "Mac", "iPad" or "iPhone", for sentences about this device.
    static var deviceWord: String {
        switch deviceKind {
        case .computer: "Mac"
        case .tablet: "iPad"
        case .phone: "iPhone"
        }
    }

    static func confirmScan() {
        #if os(iOS)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        #endif
    }
}

/// Draws a bitmap with the origin at the top left, on both systems.
enum Bitmap {
    static func image(width: Int, height: Int, draw: (CGContext) -> Void) -> CGImage? {
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        draw(context)
        return context.makeImage()
    }

    static func jpeg(_ image: CGImage, quality: CGFloat) -> Data? {
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? out as Data : nil
    }

    /// At most `side` pixels on the longest side, turned the right way up.
    static func thumbnail(of data: Data, side: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: side,
        ] as CFDictionary)
    }
}

extension View {
    /// The app draws its own headers.
    @ViewBuilder func hidesSystemBar() -> some View {
        #if os(macOS)
        self.toolbarVisibility(.hidden, for: .windowToolbar)
        #else
        self.toolbarVisibility(.hidden, for: .navigationBar)
        #endif
    }

    @ViewBuilder func typesCapitals() -> some View {
        #if os(macOS)
        self
        #else
        self.textInputAutocapitalization(.characters)
        #endif
    }

    @ViewBuilder func suggestsOwnName() -> some View {
        #if os(macOS)
        self
        #else
        self.textContentType(.name)
        #endif
    }
}
