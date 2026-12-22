#if os(iOS) && !targetEnvironment(macCatalyst)
import SwiftUI
import VisionKit
import AVFoundation

/// VisionKit owns the preview. Only a tapped QR payload leaves the scanner.
struct PairingScanner: UIViewControllerRepresentable {
    let complete: (String?) -> Void

    static func permitted() async -> Bool {
        guard DataScannerViewController.isSupported else { return false }
        let allowed = await AVCaptureDevice.requestAccess(for: .video)
        return allowed && DataScannerViewController.isAvailable
    }

    func makeCoordinator() -> Coordinator { Coordinator(complete) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .accurate, recognizesMultipleItems: false,
            isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {
        guard !scanner.isScanning, context.coordinator.complete != nil else { return }
        do { try scanner.startScanning() }
        catch {
            Task { @MainActor in context.coordinator.finish(scanner, nil) }
        }
    }

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        coordinator.complete = nil
        scanner.stopScanning()
        scanner.delegate = nil
    }

    @MainActor final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        var complete: ((String?) -> Void)?
        init(_ complete: @escaping (String?) -> Void) { self.complete = complete }

        func finish(_ scanner: DataScannerViewController, _ payload: String?) {
            let callback = complete
            complete = nil
            scanner.stopScanning()
            callback?(payload)
        }

        func dataScanner(_ scanner: DataScannerViewController, didTapOn item: RecognizedItem) {
            guard case .barcode(let code) = item else { return }
            finish(scanner, code.payloadStringValue)
        }

        func dataScanner(_ scanner: DataScannerViewController,
                         becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            finish(scanner, nil)
        }
    }
}
#endif
