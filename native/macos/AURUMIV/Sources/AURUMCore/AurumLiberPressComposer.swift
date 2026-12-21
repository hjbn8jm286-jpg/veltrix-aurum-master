import AppKit
import CoreGraphics
import CoreText
import CryptoKit
import Foundation

/// Commercial LIBER MEMORIAE press compositor (macOS CoreText).
/// Embeds system CJK fonts (PingFang / Heiti / Song) into PDF so preflight can see
/// `/FontFile2` or CIDFont — enabling honest `press_ready=true` for Chinese content.
/// Spec: A5 trim 148×210mm, 3mm bleed, Trim/Crop boxes, spine colophon.
public enum AurumLiberPressComposer {
    public struct Chapter: Sendable {
        public let title: String
        public let body: String
        public let kind: String // MEMORIA | LETTER
        public init(title: String, body: String, kind: String) {
            self.title = title
            self.body = body
            self.kind = kind
        }
    }

    public struct Result: Sendable {
        public let pdfURL: URL
        public let pageCount: Int
        public let cjkFontEmbedded: Bool
        public let pressReady: Bool
        public let warnings: [String]
        public let sha256Hex: String
    }

    private static let mm = 72.0 / 25.4
    private static var bleed: CGFloat { 3.0 * mm }
    private static var trimW: CGFloat { 148.0 * mm }
    private static var trimH: CGFloat { 210.0 * mm }
    private static var mediaW: CGFloat { trimW + 2 * bleed }
    private static var mediaH: CGFloat { trimH + 2 * bleed }

    public static func contentHasCJK(_ texts: [String]) -> Bool {
        texts.contains { $0.unicodeScalars.contains { $0.value > 0x2E80 } }
    }

    public static func compose(
        title: String,
        coupleLine: String,
        domainId: String,
        chapters: [Chapter],
        outputURL: URL
    ) throws -> Result {
        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try FileManager.default.removeItem(at: outputURL)
        }

        var media = CGRect(x: 0, y: 0, width: mediaW, height: mediaH)
        guard let consumer = CGDataConsumer(url: outputURL as CFURL),
              let ctx = CGContext(consumer: consumer, mediaBox: &media, nil) else {
            throw NSError(domain: "AURUM.LiberPress", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Failed to create CGPDFContext",
            ])
        }

        let pageClosures = makePageClosures(
            title: title,
            coupleLine: coupleLine,
            domainId: domainId,
            chapters: chapters
        )

        for (label, draw) in pageClosures {
            let box = media
            ctx.beginPDFPage([
                kCGPDFContextMediaBox as String: box,
                kCGPDFContextBleedBox as String: box,
                kCGPDFContextTrimBox as String: CGRect(x: bleed, y: bleed, width: trimW, height: trimH),
                kCGPDFContextCropBox as String: CGRect(x: bleed, y: bleed, width: trimW, height: trimH),
                kCGPDFContextTitle as String: label,
            ] as CFDictionary)
            draw(ctx)
            ctx.endPDFPage()
        }
        ctx.closePDF()

        let data = try Data(contentsOf: outputURL)
        let asciiView = data.reduce(into: "") { out, b in out.append(Character(UnicodeScalar(b))) }
        let cjkEmbedded = asciiView.contains("/FontFile2")
            || asciiView.contains("/FontFile3")
            || asciiView.contains("/CIDFontType2")
            || asciiView.contains("/CIDFontType0")
            || asciiView.contains("/Subtype /Type0")
        let hasCJK = contentHasCJK([title, coupleLine] + chapters.flatMap { [$0.title, $0.body] })
        var warnings: [String] = []
        if hasCJK && !cjkEmbedded {
            warnings.append("CJK present but PDF lacks FontFile2/CIDFont markers — press_ready=false")
        }
        let structureOK = pageClosures.count >= 3
            && asciiView.contains("%PDF")
            && asciiView.contains("%%EOF")
        // Honest: CJK commercial press requires embed evidence in the PDF bytes.
        let pressReady = structureOK && (!hasCJK || cjkEmbedded)

        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return Result(
            pdfURL: outputURL,
            pageCount: pageClosures.count,
            cjkFontEmbedded: cjkEmbedded,
            pressReady: pressReady,
            warnings: warnings,
            sha256Hex: digest
        )
    }

    private static func makePageClosures(
        title: String,
        coupleLine: String,
        domainId: String,
        chapters: [Chapter]
    ) -> [(String, (CGContext) -> Void)] {
        var pages: [(String, (CGContext) -> Void)] = []

        pages.append(("Cover", { ctx in
            fill(ctx, color: (0.043, 0.043, 0.051))
            strokeTrim(ctx)
            drawText(ctx, title, font: boldFont(26), color: (0.788, 0.659, 0.416),
                     x: bleed + 40, y: mediaH - bleed - 120, width: trimW - 80, height: 80)
            drawText(ctx, coupleLine, font: bodyFont(14), color: (0.961, 0.945, 0.910),
                     x: bleed + 40, y: mediaH - bleed - 190, width: trimW - 80, height: 40)
            drawText(ctx, "AURUM DOMAIN: aurum://\(domainId)", font: bodyFont(10), color: (0.68, 0.65, 0.60),
                     x: bleed + 40, y: mediaH - bleed - 230, width: trimW - 80, height: 30)
            drawText(ctx, "AURUM IV · LIBER MEMORIAE · PRINT EDITION A5 · CoreText CJK Press",
                     font: bodyFont(9), color: (0.788, 0.659, 0.416),
                     x: bleed + 40, y: bleed + 36, width: trimW - 80, height: 24)
        }))

        pages.append(("TOC", { ctx in
            fill(ctx, color: (0.98, 0.97, 0.95))
            strokeTrim(ctx)
            drawText(ctx, "目录 · TABLE OF CONTENTS", font: boldFont(18), color: (0.12, 0.12, 0.14),
                     x: bleed + 36, y: mediaH - bleed - 48, width: trimW - 72, height: 30)
            var y = mediaH - bleed - 90
            for (i, ch) in chapters.enumerated() {
                guard y > bleed + 48 else { break }
                drawText(ctx, "\(i + 1). [\(ch.kind)] \(ch.title)", font: bodyFont(11), color: (0.15, 0.15, 0.18),
                         x: bleed + 36, y: y, width: trimW - 72, height: 20)
                y -= 22
            }
            drawText(ctx, "Page 2", font: bodyFont(9), color: (0.45, 0.45, 0.48),
                     x: mediaW / 2 - 20, y: bleed + 20, width: 80, height: 16)
        }))

        for (idx, ch) in chapters.enumerated() {
            pages.append(("Chapter \(idx + 1)", { ctx in
                fill(ctx, color: (0.99, 0.98, 0.96))
                strokeTrim(ctx)
                drawText(ctx, ch.title, font: boldFont(16), color: (0.45, 0.35, 0.18),
                         x: bleed + 36, y: mediaH - bleed - 48, width: trimW - 72, height: 36)
                drawText(ctx, ch.body, font: bodyFont(11), color: (0.12, 0.12, 0.14),
                         x: bleed + 36, y: mediaH - bleed - 90, width: trimW - 72, height: trimH - 140)
                drawText(ctx, "Page \(idx + 3)", font: bodyFont(9), color: (0.45, 0.45, 0.48),
                         x: mediaW / 2 - 20, y: bleed + 20, width: 80, height: 16)
            }))
        }

        let total = 2 + chapters.count + 1
        let spineMm = max(4.5, Double(total) * 0.12 + 1.5)
        pages.append(("Back", { ctx in
            fill(ctx, color: (0.043, 0.043, 0.051))
            strokeTrim(ctx)
            drawText(ctx, "BACK COVER & SPINE COLOPHON", font: boldFont(12), color: (0.788, 0.659, 0.416),
                     x: bleed + 48, y: mediaH / 2 + 40, width: trimW - 96, height: 24)
            drawText(ctx, String(format: "Pages: %d | Trim: 148x210mm A5 | Bleed: 3.0mm | Gutter: 18.0mm", total),
                     font: bodyFont(9), color: (0.90, 0.88, 0.84),
                     x: bleed + 48, y: mediaH / 2 + 10, width: trimW - 96, height: 20)
            drawText(ctx, String(format: "Spine: %.2fmm (100gsm) | CoreText CJK Press", spineMm),
                     font: bodyFont(9), color: (0.90, 0.88, 0.84),
                     x: bleed + 48, y: mediaH / 2 - 12, width: trimW - 96, height: 20)
            drawText(ctx, "Generated offline by AURUM IV · Apple CoreText Liber Press · Zero Python",
                     font: bodyFont(9), color: (0.90, 0.88, 0.84),
                     x: bleed + 48, y: mediaH / 2 - 34, width: trimW - 96, height: 20)
        }))

        return pages
    }

    private static func fill(_ ctx: CGContext, color: (CGFloat, CGFloat, CGFloat)) {
        ctx.setFillColor(red: color.0, green: color.1, blue: color.2, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: mediaW, height: mediaH))
    }

    private static func strokeTrim(_ ctx: CGContext) {
        ctx.setStrokeColor(red: 0.788, green: 0.659, blue: 0.416, alpha: 1)
        ctx.setLineWidth(0.6)
        ctx.stroke(CGRect(x: bleed, y: bleed, width: trimW, height: trimH))
    }

    private static func bodyFont(_ size: CGFloat) -> CTFont {
        for n in ["PingFangSC-Regular", "PingFangHK-Regular", "STHeitiSC-Light", "Helvetica"] as [CFString] {
            return CTFontCreateWithName(n, size, nil)
        }
        return CTFontCreateWithName("Helvetica" as CFString, size, nil)
    }

    private static func boldFont(_ size: CGFloat) -> CTFont {
        for n in ["PingFangSC-Semibold", "PingFangSC-Medium", "STHeitiSC-Medium", "Helvetica-Bold"] as [CFString] {
            return CTFontCreateWithName(n, size, nil)
        }
        return CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
    }

    private static func drawText(
        _ ctx: CGContext,
        _ string: String,
        font: CTFont,
        color: (CGFloat, CGFloat, CGFloat),
        x: CGFloat,
        y: CGFloat,
        width: CGFloat,
        height: CGFloat
    ) {
        let nsColor = NSColor(calibratedRed: color.0, green: color.1, blue: color.2, alpha: 1)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font as Any,
            .foregroundColor: nsColor,
        ]
        let attr = NSAttributedString(string: string, attributes: attrs)
        let frameSetter = CTFramesetterCreateWithAttributedString(attr)
        let path = CGPath(rect: CGRect(x: x, y: y - height + 14, width: width, height: height), transform: nil)
        let frame = CTFramesetterCreateFrame(frameSetter, CFRange(location: 0, length: attr.length), path, nil)
        ctx.saveGState()
        CTFrameDraw(frame, ctx)
        ctx.restoreGState()
    }
}
