@preconcurrency import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Draws text as a QR code. CoreImage picks alphanumeric mode for our Base45 text.
struct QRCodeImage: View {
    let text: String
    /// Spoken by VoiceOver. The image is not decorative: it is the screen's main content.
    var label = "QR code"

    var body: some View {
        if let image = Self.render(text) {
            Image(image, scale: 1, label: Text(label))
                .interpolation(.none)
                .resizable()
                .scaledToFit()
        } else {
            ContentUnavailableView("Couldn't draw the code", systemImage: "qrcode")
        }
    }

    /// Error correction level M (15%): survives screen glare and a slightly dirty lens.
    static func render(_ text: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        return CIContext().createCGImage(scaled, from: scaled.extent)
    }

    /// QR version (1–40) CoreImage chose for `text`, from the symbol width. For docs and tests.
    static func version(for text: String) -> Int? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let width = filter.outputImage?.extent.width else { return nil }
        // CoreImage adds one quiet-zone module on each side; a version-v symbol is 17 + 4v modules.
        return (Int(width) - 2 - 17) / 4
    }
}

/// Camera QR scanner (AVFoundation). Calls `onCode` once with the first QR code's text.
struct QRScannerView {
    let onCode: (String) -> Void
    static var isCameraAvailable: Bool { AVCaptureDevice.default(for: .video) != nil }
}

/// The camera session: one QR code each time it is started.
@MainActor
final class QRScanner: NSObject, AVCaptureMetadataOutputObjectsDelegate {
    var onCode: ((String) -> Void)?
    private nonisolated(unsafe) let session = AVCaptureSession()
    private(set) var previewLayer: AVCaptureVideoPreviewLayer?
    private var delivered = false

    override init() {
        super.init()
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else { return }
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else { return }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        guard output.availableMetadataObjectTypes.contains(.qr) else { return }
        output.metadataObjectTypes = [.qr]
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        previewLayer = layer
    }

    func start() {
        delivered = false
        let session = self.session
        DispatchQueue.global(qos: .userInitiated).async { session.startRunning() }
    }

    func stop() {
        let session = self.session
        DispatchQueue.global(qos: .userInitiated).async { session.stopRunning() }
    }

    nonisolated func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject],
                                    from connection: AVCaptureConnection) {
        let text = objects.lazy.compactMap { ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }.first
        guard let text else { return }
        // Delivered on the main queue (see setMetadataObjectsDelegate above).
        MainActor.assumeIsolated {
            guard !delivered else { return }
            delivered = true
            Platform.confirmScan()
            onCode?(text)
        }
    }
}

#if os(macOS)
extension QRScannerView: NSViewRepresentable {
    func makeCoordinator() -> QRScanner { QRScanner() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.backgroundColor = .black
        if let layer = context.coordinator.previewLayer {
            layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
            layer.frame = view.bounds
            view.layer?.addSublayer(layer)
        }
        context.coordinator.onCode = onCode
        context.coordinator.start()
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { context.coordinator.onCode = onCode }
    static func dismantleNSView(_ view: NSView, coordinator: QRScanner) { coordinator.stop() }
}
#else
extension QRScannerView: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> ScannerViewController {
        let controller = ScannerViewController()
        controller.scanner.onCode = onCode
        return controller
    }

    func updateUIViewController(_ controller: ScannerViewController, context: Context) {
        controller.scanner.onCode = onCode
    }
}

final class ScannerViewController: UIViewController {
    let scanner = QRScanner()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        if let layer = scanner.previewLayer { view.layer.addSublayer(layer) }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        scanner.previewLayer?.frame = view.bounds
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        scanner.start()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        scanner.stop()
    }
}
#endif
