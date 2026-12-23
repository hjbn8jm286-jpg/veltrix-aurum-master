import AppKit
import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

// MARK: - Capture Geometry, Straighten, Crop & Annotation Models

public struct CapturePoint: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = min(max(x, 0), 1)
        self.y = min(max(y, 0), 1)
    }

    public var cgPoint: CGPoint { CGPoint(x: x, y: y) }
}

public struct CaptureCropRect: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        let clampedX = min(max(x, 0), 0.98)
        let clampedY = min(max(y, 0), 0.98)
        self.x = clampedX
        self.y = clampedY
        self.width = min(max(width, 0.02), 1.0 - clampedX)
        self.height = min(max(height, 0.02), 1.0 - clampedY)
    }

    public var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

public struct CaptureAnnotationStroke: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public var points: [CapturePoint]
    public var colorHex: String
    public var lineWidthRatio: Double

    public init(
        id: String = OperaMeetingHash.randomID(prefix: "stroke"),
        points: [CapturePoint],
        colorHex: String = "#C9A86A",
        lineWidthRatio: Double = 0.004
    ) {
        self.id = id
        self.points = points
        self.colorHex = colorHex
        self.lineWidthRatio = min(max(lineWidthRatio, 0.001), 0.05)
    }
}

public struct CaptureWorkspaceState: Codable, Equatable, Sendable {
    public var quarterTurns: Int = 0
    public var mirrored: Bool = false
    /// Four normalized corners in clockwise order: topLeft, topRight, bottomRight, bottomLeft.
    public var straightenCorners: [CapturePoint] = []
    public var cropRect: CaptureCropRect? = nil
    public var textClarity: Bool = false
    public var sharpening: Bool = false
    public var sharpness: Double = 0.4
    public var aspectChoice: String = "original"
    public var annotations: [CaptureAnnotationStroke] = []

    public init() {}
}

// MARK: - Display Geometry Helper

public enum MeetingCaptureGeometry {
    public static func orientedSource(_ source: CGSize?, turns: Int) -> CGSize {
        guard let source, source.width > 0, source.height > 0 else {
            return CGSize(width: 16, height: 9)
        }
        return abs(turns) % 2 == 1 ? CGSize(width: source.height, height: source.width) : source
    }

    public static func canvasRatio(source: CGSize, choice: String) -> CGFloat {
        switch choice {
        case "16:9": return 16.0 / 9.0
        case "4:3": return 4.0 / 3.0
        case "1:1": return 1.0
        default:
            return source.height > 0 ? source.width / source.height : 16.0 / 9.0
        }
    }

    public static func canvasSize(ratio: CGFloat, width: CGFloat, availableHeight: CGFloat) -> CGSize {
        let safeRatio = max(ratio, 0.1)
        let maxW = max(width, 1)
        let maxH = max(availableHeight, 1)
        let fittedW = min(maxW, maxH * safeRatio)
        return CGSize(width: fittedW, height: fittedW / safeRatio)
    }

    public static func fitSize(image: CGSize, viewport: CGSize, fill: Bool = false) -> CGSize {
        guard image.width > 0, image.height > 0, viewport.width > 0, viewport.height > 0 else {
            return viewport
        }
        let sx = viewport.width / image.width
        let sy = viewport.height / image.height
        let scale = fill ? max(sx, sy) : min(sx, sy)
        return CGSize(width: image.width * scale, height: image.height * scale)
    }
}

// MARK: - Pure CoreImage / CoreGraphics Capture Processor

public final class OperaMeetingCaptureProcessor: @unchecked Sendable {
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    public init() {}

    /// Applies rotation, optional 4-corner perspective straightening, normalized crop,
    /// optional text clarity / sharpening, mirroring, and annotation strokes.
    public func render(source: CGImage, state: CaptureWorkspaceState) -> CGImage? {
        let orientations: [CGImagePropertyOrientation] = [.up, .right, .down, .left]
        let turns = ((state.quarterTurns % 4) + 4) % 4
        let rotated = CIImage(cgImage: source).oriented(orientations[turns])
        var result = rotated.transformed(by: CGAffineTransform(translationX: -rotated.extent.minX, y: -rotated.extent.minY))

        if state.straightenCorners.count == 4 {
            let filter = CIFilter.perspectiveCorrection()
            filter.inputImage = result
            let w = result.extent.width
            let h = result.extent.height
            let pts = state.straightenCorners.map { CGPoint(x: $0.x * w, y: (1.0 - $0.y) * h) }
            filter.topLeft = pts[0]
            filter.topRight = pts[1]
            filter.bottomRight = pts[2]
            filter.bottomLeft = pts[3]
            if let corrected = filter.outputImage {
                result = corrected.transformed(by: CGAffineTransform(translationX: -corrected.extent.minX, y: -corrected.extent.minY))
            }
        }

        if let crop = state.cropRect {
            let bounds = result.extent
            let rect = CGRect(
                x: bounds.minX + crop.x * bounds.width,
                y: bounds.minY + (1.0 - (crop.y + crop.height)) * bounds.height,
                width: crop.width * bounds.width,
                height: crop.height * bounds.height
            ).intersection(bounds)
            if rect.width >= 2, rect.height >= 2 {
                result = result.cropped(to: rect)
                result = result.transformed(by: CGAffineTransform(translationX: -result.extent.minX, y: -result.extent.minY))
            }
        }

        if state.textClarity {
            let clean = CIFilter.noiseReduction()
            clean.inputImage = result
            clean.noiseLevel = 0.012
            clean.sharpness = 0.15
            let detail = CIFilter.unsharpMask()
            detail.inputImage = clean.outputImage ?? result
            detail.radius = 1.0
            detail.intensity = 0.35
            if let out = detail.outputImage {
                result = out.cropped(to: result.extent)
            }
        }

        if state.sharpening {
            let sharp = CIFilter.sharpenLuminance()
            sharp.inputImage = result
            sharp.sharpness = Float(state.sharpness)
            if let out = sharp.outputImage {
                result = out.cropped(to: result.extent)
            }
        }

        if state.mirrored {
            let bounds = result.extent
            result = result.transformed(by: CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: bounds.minX + bounds.maxX, ty: 0))
        }

        guard let baseCG = ciContext.createCGImage(result, from: result.extent) else {
            return nil
        }
        guard !state.annotations.isEmpty else {
            return baseCG
        }
        return compositeAnnotations(on: baseCG, strokes: state.annotations)
    }

    private func compositeAnnotations(on base: CGImage, strokes: [CaptureAnnotationStroke]) -> CGImage? {
        let width = base.width
        let height = base.height
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return base }

        ctx.draw(base, in: CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        for stroke in strokes where stroke.points.count >= 2 {
            ctx.setStrokeColor(Self.cgColor(fromHex: stroke.colorHex))
            ctx.setLineWidth(max(1.0, CGFloat(stroke.lineWidthRatio) * CGFloat(width)))
            ctx.beginPath()
            for (idx, pt) in stroke.points.enumerated() {
                let p = CGPoint(x: pt.x * Double(width), y: (1.0 - pt.y) * Double(height))
                if idx == 0 {
                    ctx.move(to: p)
                } else {
                    ctx.addLine(to: p)
                }
            }
            ctx.strokePath()
        }
        return ctx.makeImage() ?? base
    }

    private static func cgColor(fromHex hex: String) -> CGColor {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var value: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&value)
        let r = CGFloat((value >> 16) & 0xFF) / 255.0
        let g = CGFloat((value >> 8) & 0xFF) / 255.0
        let b = CGFloat(value & 0xFF) / 255.0
        return CGColor(red: r, green: g, blue: b, alpha: 1.0)
    }
}

