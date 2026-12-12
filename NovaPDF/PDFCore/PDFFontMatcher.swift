import AppKit
import CoreText
import Foundation
import PDFKit

@MainActor enum PDFFontMatcher {
    /// Strips a 6-uppercase-letter PDF subset prefix like "ABCDEF+SongtiSC-Regular".
    static func stripSubsetPrefix(_ rawName: String) -> String {
        guard rawName.count > 7 else { return rawName }
        let idx = rawName.index(rawName.startIndex, offsetBy: 6)
        if rawName[idx] == "+" {
            let prefix = rawName[..<idx]
            if prefix.allSatisfy({ $0.isASCII && $0.isUppercase }) {
                return String(rawName[rawName.index(after: idx)...])
            }
        }
        return rawName
    }

    static func containsCJK(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v)
                || (0x3000...0x303F).contains(v) || (0xFF00...0xFFEF).contains(v) {
                return true
            }
        }
        return false
    }

    static func matchFont(pdfFontName rawName: String?, pointSize: CGFloat, textHint: String = "") -> (family: String, bold: Bool, italic: Bool) {
        let clampedSize = max(5, min(144, pointSize.isFinite ? pointSize : 12))
        let hasCJK = containsCJK(textHint)
        guard let rawName, !rawName.isEmpty else {
            return (hasCJK ? "PingFang SC" : "Helvetica Neue", false, false)
        }
        let cleaned = stripSubsetPrefix(rawName)
        let lower = cleaned.lowercased()

        let bold = lower.contains("bold") || lower.contains("semibold") || lower.contains("demi")
            || lower.contains("heavy") || lower.contains("black") || lower.contains("cmbx")
            || lower.contains("-bd") || lower.hasSuffix("bd")
        let italic = lower.contains("italic") || lower.contains("oblique") || lower.contains("slant")
            || lower.contains("cmti") || lower.contains("cmsl") || lower.contains("-it") || lower.hasSuffix("it")

        // 1. Try exact PostScript / family name installed on macOS (unless it's a hidden system font name like ".SFNS").
        if !cleaned.hasPrefix("."), let direct = NSFont(name: cleaned, size: clampedSize),
           let family = direct.familyName, !family.hasPrefix(".") {
            return (family, bold, italic)
        }

        // 2. Match CJK serif / kai / sans families.
        if lower.contains("song") || lower.contains("simsun") || lower.contains("nsimsun")
            || lower.contains("ming") || lower.contains("fangsong") || lower.contains("serif") && hasCJK {
            return (availableFamily(["Songti SC", "STSong", "PingFang SC"]), bold, italic)
        }
        if lower.contains("kai") || lower.contains("kaiti") {
            return (availableFamily(["Kaiti SC", "STKaiti", "Songti SC", "PingFang SC"]), bold, italic)
        }
        if lower.contains("pingfang") || lower.contains("heiti") || lower.contains("simhei")
            || lower.contains("yahei") || lower.contains("sourcehan") || lower.contains("notosanscjk")
            || lower.contains("hiragino") || lower.contains("yuanti") {
            return (availableFamily(["PingFang SC", "Hiragino Sans GB", "Heiti SC"]), bold, italic)
        }

        // 3. Match monospace fonts.
        if lower.contains("courier") || lower.contains("mono") || lower.contains("menlo")
            || lower.contains("consolas") || lower.contains("monaco") || lower.contains("cmtt")
            || lower.contains("code") {
            return (availableFamily(["Menlo", "Courier New", "Courier"]), bold, italic)
        }

        // 4. Match Latin serif fonts.
        if lower.contains("times") || lower.contains("georgia") || lower.contains("palatino")
            || lower.contains("garamond") || lower.contains("baskerville") || lower.contains("cambria")
            || lower.contains("cmr") || lower.contains("cmbx") || lower.contains("cmti")
            || lower.contains("nimbusrom") || lower.contains("serif") {
            if hasCJK { return (availableFamily(["Songti SC", "STSong", "PingFang SC"]), bold, italic) }
            return (availableFamily(["Times New Roman", "Georgia", "Times"]), bold, italic)
        }

        // 5. Match Latin sans-serif fonts.
        if lower.contains("helvetica") || lower.contains("arial") || lower.contains("calibri")
            || lower.contains("inter") || lower.contains("roboto") || lower.contains("segoe")
            || lower.contains("verdana") || lower.contains("tahoma") || lower.contains("sfns")
            || lower.contains("sfpro") || lower.contains("sans") {
            if hasCJK { return (availableFamily(["PingFang SC", "Helvetica Neue"]), bold, italic) }
            return (availableFamily(["Helvetica Neue", "Helvetica", "Arial"]), bold, italic)
        }

        return (hasCJK ? availableFamily(["PingFang SC", "Helvetica Neue"]) : availableFamily(["Helvetica Neue", "PingFang SC"]), bold, italic)
    }

    /// Resolves accurate TextFormat and baseline origin using PDFStreamParser first,
    /// falling back to PDFSelection attributedString and calibrated CoreText box metrics.
    static func resolveFormat(
        page: PDFPage,
        selection: PDFSelection?,
        rect: CGRect,
        analysis: PageContentAnalysis? = nil,
        textHint: String = ""
    ) -> (format: TextFormat, baselineOrigin: CGPoint?) {
        let content = analysis ?? PDFStreamParser.analyze(page)
        let hint = textHint.isEmpty ? (selection?.string ?? "") : textHint
        let attributed = selection?.attributedString
        let attrs = (attributed?.length ?? 0) > 0 ? attributed?.attributes(at: 0, effectiveRange: nil) : nil
        let attrFont = attrs?[.font] as? NSFont
        let attrColor = attrs?[.foregroundColor] as? NSColor

        if let dominant = content.dominantStyle(in: rect) {
            let size = max(5, min(144, dominant.fontSize))
            let matched = matchFont(pdfFontName: dominant.baseFontName ?? attrFont?.fontName,
                                    pointSize: size, textHint: hint)
            var format = TextFormat()
            format.family = matched.family
            format.size = size
            format.bold = matched.bold
            format.italic = matched.italic
            format.color = dominant.color.nsColor
            return (format, dominant.baselineOrigin)
        }

        let paper = PageRendering.paper(on: page, near: rect)
        let color = attrColor ?? PageRendering.lettering(on: page, in: rect, paper: paper)

        if let attrFont, attrFont.pointSize >= 4, attrFont.pointSize <= 144 {
            let matched = matchFont(pdfFontName: attrFont.fontName, pointSize: attrFont.pointSize, textHint: hint)
            var format = TextFormat()
            format.family = matched.family
            format.size = attrFont.pointSize
            format.bold = matched.bold
            format.italic = matched.italic
            format.color = color
            return (format, nil)
        }

        // Calibrate point size from bounding box height using actual CoreText metrics (scanned fallback).
        let family = containsCJK(hint) ? availableFamily(["PingFang SC", "Helvetica Neue"]) : availableFamily(["Helvetica Neue", "PingFang SC"])
        let calibrated = calibratedPointSize(forHeight: rect.height, family: family)
        var format = TextFormat()
        format.family = family
        format.size = calibrated
        format.color = color
        return (format, nil)
    }

    static func calibratedPointSize(forHeight height: CGFloat, family: String) -> CGFloat {
        guard height.isFinite, height > 2 else { return 12 }
        let sample = NSFont(name: family, size: 100) ?? NSFont.systemFont(ofSize: 100)
        let ctFont = sample as CTFont
        let lineMetric = CTFontGetAscent(ctFont) + CTFontGetDescent(ctFont)
        let ratio = lineMetric > 10 ? (100.0 / lineMetric) : 0.78
        return max(5, min(144, height * ratio))
    }

    private static func availableFamily(_ candidates: [String]) -> String {
        for name in candidates {
            if NSFont(name: name, size: 12) != nil { return name }
        }
        return "Helvetica Neue"
    }
}
