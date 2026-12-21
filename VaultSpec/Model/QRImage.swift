import CoreImage
import UIKit

/// Reads a QR code from a picture, such as a screenshot of a site's setup page. Stays on this device.
enum QRImage {
    static func text(in image: UIImage) -> String? {
        // Core Image rather than Vision, whose barcode reader doesn't work in the simulator
        guard let picture = image.cgImage,
              let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        else { return nil }
        return detector.features(in: CIImage(cgImage: picture)).lazy.compactMap { ($0 as? CIQRCodeFeature)?.messageString }.first
    }
}
