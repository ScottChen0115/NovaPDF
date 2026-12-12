import AppKit
import CoreText
import PDFKit

struct ParagraphEditTarget: Equatable, Sendable {
    let bounds: CGRect
    let lineRects: [CGRect]
    let text: String
}

struct ParagraphReflowLayout: Equatable {
    let displayedBounds: CGRect
    let fontSize: CGFloat
    let requiredHeight: CGFloat
    let lineCount: Int
    let overflow: Bool
}

struct ParagraphReflowMetadata: Codable {
    let originalReplacementText: String
    let baseFontSize: CGFloat
    let preferredLineHeight: CGFloat

    private static let key = PDFAnnotationKey(rawValue: "/NovaReflow")
    static func read(_ item: PDFAnnotation) -> Self? {
        guard let text = item.value(forAnnotationKey: key) as? String else { return nil }
        return try? JSONDecoder().decode(Self.self, from: Data(text.utf8))
    }
    func write(to item: PDFAnnotation) throws {
        let value = String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
        item.setValue(value, forAnnotationKey: Self.key)
    }
}

@MainActor enum ParagraphReflowEngine {
    static let overflowNotice = "文字未完全装入原段落。内容已保留，可拖动文字框边角扩大后继续编辑。"

    static func layout(_ text: String, in displayBox: CGRect, format: TextFormat,
                       preferredLineHeight: CGFloat) throws -> ParagraphReflowLayout {
        guard displayBox.width > 5, displayBox.height > 2,
              [displayBox.minX, displayBox.minY, displayBox.width, displayBox.height, format.size, preferredLineHeight]
                .allSatisfy(\.isFinite), format.size > 0, text.utf16.count <= 40_000
        else { throw WorkspaceError("段落边界、字号或内容长度无效。") }
        let usable = CGSize(width: displayBox.width - 4, height: max(1, displayBox.height - 3))
        func measure(_ ratio: CGFloat) -> ParagraphReflowLayout {
            var scaled = format
            scaled.size *= ratio
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byWordWrapping
            let baseline = max(scaled.size, min(max(0, preferredLineHeight) * ratio, scaled.size * 1.4))
            paragraph.lineSpacing = max(0, baseline - scaled.size * 1.05)
            let inset = NSAttributedString(string: text.isEmpty ? " " : text, attributes: [
                .font: scaled.font, .paragraphStyle: paragraph
            ])
            let setter = CTFramesetterCreateWithAttributedString(inset as CFAttributedString)
            var fitted = CFRange()
            let size = CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRange(), nil,
                CGSize(width: usable.width, height: CGFloat.greatestFiniteMagnitude), &fitted)
            let path = CGPath(rect: CGRect(x: 0, y: 0, width: usable.width, height: usable.height), transform: nil)
            let frame = CTFramesetterCreateFrame(setter, CFRange(), path, nil)
            let visible = CTFrameGetVisibleStringRange(frame)
            let overflow = fitted.length < inset.length || visible.length < inset.length || size.height > usable.height + 0.25
            return .init(displayedBounds: displayBox, fontSize: scaled.size, requiredHeight: ceil(size.height) + 3,
                         lineCount: CFArrayGetCount(CTFrameGetLines(frame)), overflow: overflow)
        }
        let full = measure(1)
        if !full.overflow { return full }
        var best = measure(0.82)
        if best.overflow { return best }
        var low: CGFloat = 0.82
        var high: CGFloat = 1
        for _ in 0..<14 {
            let mid = (low + high) / 2
            let trial = measure(mid)
            if trial.overflow { high = mid }
            else { low = mid; best = trial }
        }
        return best
    }

    /// PDFKit's NSFont setter serializes /DA using whole-point sizes on macOS 15.
    /// Preserve its native font-resource selection and ink, changing only the
    /// numeric operand of the generated Tf operator.
    static func applyFont(_ font: NSFont, to annotation: PDFAnnotation) {
        annotation.font = font
        let key = PDFAnnotationKey(rawValue: "/DA")
        guard let appearance = annotation.value(forAnnotationKey: key) as? String,
              let pattern = try? NSRegularExpression(pattern: #"(?<![0-9.])[+-]?(?:[0-9]+(?:[.][0-9]*)?|[.][0-9]+)(?=\s+Tf\b)"#),
              let occurrence = pattern.firstMatch(in: appearance, range: NSRange(appearance.startIndex..., in: appearance)),
              let range = Range(occurrence.range, in: appearance) else { return }
        let size = String(format: "%.5f", locale: Locale(identifier: "en_US_POSIX"), font.pointSize)
        var corrected = appearance
        corrected.replaceSubrange(range, with: size)
        if corrected != appearance { annotation.setValue(corrected, forAnnotationKey: key) }
    }

    static func lineHeight(_ mode: [CGRect], geometry: PageGeometryEngine, fallback: CGFloat) -> CGFloat {
        let lines = mode.map { $0.applying(geometry.toDisplay).standardized }.sorted { $0.midY > $1.midY }
        let steps = zip(lines, lines.dropFirst()).map { abs($0.midY - $1.midY) }
            .filter { $0 >= fallback * 0.65 && $0 <= fallback * 2 }
            .sorted()
        return steps.isEmpty ? max(fallback, lines.first?.height ?? fallback) : steps[steps.count / 2]
    }
}

extension PDFController {
    func paragraphTarget(on page: PDFPage, at point: CGPoint) throws -> ParagraphEditTarget? {
        guard document.allowsCopying, let number = number(of: page) else { return nil }
        let geometry = try PageGeometryEngine(page)
        let visual = point.applying(geometry.pageToVisual)
        let ast = try PageLayoutAnalyzer.vectorPage(page, pageNumber: number)
        guard let block = ast.blocks.first(where: { block in
            (block.kind == .paragraph || block.kind == .listItem) && !block.lineRects.isEmpty
                && block.bounds.contains(visual) && !block.text.contains("[已脱敏]")
        }) else { return nil }
        let rects = block.lineRects.map { $0.applying(geometry.visualToPage).standardized }
        guard !rects.contains(where: { rect in
            hasProtectedArea(rect, on: page) || page.annotations.contains {
                $0.novaRole == "mask" && $0.bounds.intersects(rect)
            }
        }) else { return nil }
        let bounds = block.bounds.applying(geometry.visualToPage).standardized
        return .init(bounds: bounds, lineRects: rects, text: block.text)
    }

    func paragraphDraft(page: PDFPage, target: ParagraphEditTarget,
                        existing: PDFAnnotation? = nil) -> (InlineDraft, TextFormat) {
        let line = target.lineRects.first ?? target.bounds
        let selection = page.selection(for: line)
        let paper = PageRendering.paper(on: page, near: line)
        var format: TextFormat
        if let existing {
            format = TextFormat(font: existing.font, color: existing.fontColor, height: line.height)
            if let data = ParagraphReflowMetadata.read(existing) { format.size = data.baseFontSize }
        } else {
            format = PDFFontMatcher.resolveFormat(
                page: page, selection: selection, rect: line, textHint: target.text
            ).format
        }
        let draft = InlineDraft(page: page, bounds: target.bounds, text: target.text, paper: paper,
                                existing: existing, initialFormat: format, paragraph: target,
                                isOriginalEdit: existing == nil)
        return (draft, format)
    }

    func prepareParagraphReflow(page: PDFPage, target: ParagraphEditTarget, newText: String,
                                format: TextFormat, preserveGroup: String? = nil,
                                preferredLineHeight: CGFloat? = nil) throws -> ([(PDFPage, PDFAnnotation)], Bool) {
        let geometry = try PageGeometryEngine(page)
        let boxes = target.lineRects.map { $0.intersection(geometry.crop) }
        guard !target.lineRects.isEmpty, boxes.allSatisfy({ !$0.isEmpty }),
              !boxes.contains(where: { hasProtectedArea($0, on: page) }),
              !hasProtectedArea(target.bounds, on: page) else {
            throw WorkspaceError("段落与脱敏区域重叠或边界无效。")
        }
        let displayed = target.bounds.applying(geometry.toDisplay).standardized.intersection(geometry.displayBounds)
        let height = preferredLineHeight ?? ParagraphReflowEngine.lineHeight(boxes, geometry: geometry, fallback: format.size)
        let layout = try ParagraphReflowEngine.layout(newText, in: displayed, format: format, preferredLineHeight: height)
        let group = preserveGroup ?? session.annotations.makeGroupID()
        let masks = boxes.map { rect -> (PDFPage, PDFAnnotation) in
            let ink = rectangle(rect, fill: PageRendering.paper(on: page, near: rect), stroke: .clear)
            ink.tag("mask")
            ink.userName = group
            return (page, ink)
        }
        var fitted = format
        fitted.size = layout.fontSize
        let baselineSpacing = max(fitted.size, min(max(0, height) * (layout.fontSize / max(1, format.size)), fitted.size * 1.4))
        let lineSpacing = max(0, baselineSpacing - fitted.size * 1.05)
        let text = VectorFreeTextAnnotation(
            bounds: layout.displayedBounds.applying(geometry.toDisplay.inverted()).standardized,
            text: newText,
            font: fitted.font,
            fontColor: fitted.color,
            lineSpacing: lineSpacing,
            rotation: geometry.rotation
        )
        text.tag("text")
        text.userName = group
        ParagraphReflowEngine.applyFont(fitted.font, to: text)
        try ParagraphReflowMetadata(originalReplacementText: newText, baseFontSize: format.size,
                                    preferredLineHeight: height).write(to: text)
        return (masks + [(page, text)], layout.overflow)
    }

    func reopenParagraph(_ annotation: PDFAnnotation) -> (InlineDraft, TextFormat)? {
        guard let page = annotation.page, let data = ParagraphReflowMetadata.read(annotation) else { return nil }
        let masks = group(annotation).filter { $0.novaRole == "mask" && $0.page === page }.map(\.bounds)
        guard !masks.isEmpty else { return nil }
        return paragraphDraft(page: page, target: .init(bounds: annotation.bounds, lineRects: masks,
                                                         text: data.originalReplacementText), existing: annotation)
    }

    func paragraphResizeStyle(_ annotation: PDFAnnotation, on page: PDFPage) throws -> (NSFont, Bool)? {
        guard let data = ParagraphReflowMetadata.read(annotation) else { return nil }
        let geometry = try PageGeometryEngine(page)
        var style = TextFormat(font: annotation.font, color: annotation.fontColor, height: annotation.bounds.height)
        style.size = data.baseFontSize
        let displayed = annotation.bounds.applying(geometry.toDisplay).standardized.intersection(geometry.displayBounds)
        let fitted = try ParagraphReflowEngine.layout(data.originalReplacementText, in: displayed, format: style,
                                                       preferredLineHeight: data.preferredLineHeight)
        style.size = fitted.fontSize
        return (style.font, fitted.overflow)
    }
}
