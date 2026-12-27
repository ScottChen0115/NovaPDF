import PDFKit
import SwiftUI

enum CanvasTool: String {
    case pointer, original, text, rectangle, circle, line, arrow, pen, highlighterPen, mask, redaction, eraser, note, highlight, underline, strike
    var hint: String? {
        switch self {
        case .original: "单击改单行 · 双击或 ⌥+单击整段重排（⌘↩ 确认）"
        case .text: "点按页面以添加文字"
        case .rectangle, .circle, .mask: "连续拖出图形 · 按 Esc 或 V 返回指针"
        case .redaction: "连续拖出待脱敏区域 · 按 Esc 或 V 返回指针"
        case .line, .arrow: "连续拖动绘制线条 · 按 Esc 或 V 返回指针"
        case .pen: "按住并拖动以绘制平滑笔迹"
        case .highlighterPen: "按住并拖动以绘制荧光马克笔"
        case .eraser: "点按或拖过批注即可擦除"
        case .note: "点按页面以放置便签"
        case .highlight, .underline, .strike: "连续拖选标记文字 · 按 Esc 或 V 返回指针"
        case .pointer: nil
        }
    }
    var markup: PDFAnnotationSubtype? {
        switch self {
        case .highlight: .highlight
        case .underline: .underline
        case .strike: .strikeOut
        default: nil
        }
    }
}
enum EditorSheet: String, Identifiable {
    case signature, ocr, batchOCR, deletePages, clearPage, goToPage, crop, split
    var id: Self { self }
}
struct TextFormat: Equatable {
    var family = "PingFang SC"
    var size: CGFloat = 14
    var color = NSColor.black
    var bold = false
    var italic = false
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.family == rhs.family && abs(lhs.size - rhs.size) < 0.01 && lhs.bold == rhs.bold && lhs.italic == rhs.italic
            && lhs.color.usingColorSpace(.sRGB) == rhs.color.usingColorSpace(.sRGB)
    }
    var font: NSFont {
        let base: NSFont
        if family.hasPrefix(".") || family.isEmpty {
            base = NSFont.systemFont(ofSize: size, weight: bold ? .semibold : .regular)
        } else {
            base = NSFont(name: family, size: size) ?? NSFont.systemFont(ofSize: size)
        }
        var traits: NSFontTraitMask = []
        if bold { traits.insert(.boldFontMask) }
        if italic { traits.insert(.italicFontMask) }
        return traits.isEmpty ? base : NSFontManager.shared.convert(base, toHaveTrait: traits)
    }
    init() {}
    init(font: NSFont?, color: NSColor?, height: CGFloat) {
        let rawFamily = font?.familyName ?? "PingFang SC"
        family = rawFamily.hasPrefix(".") ? "PingFang SC" : rawFamily
        size = font?.pointSize ?? max(6, min(120, height * 0.82))
        self.color = color ?? .black
        if let font {
            let traits = NSFontManager.shared.traits(of: font)
            bold = traits.contains(.boldFontMask)
            italic = traits.contains(.italicFontMask)
        }
    }
}
struct InlineDraft {
    let page: PDFPage
    let bounds: CGRect
    var text: String
    let paper: NSColor?
    var existing: PDFAnnotation?
    var initialFormat: TextFormat?
    var paragraph: ParagraphEditTarget? = nil
    var baselineOrigin: CGPoint? = nil
    var isOriginalEdit: Bool = false
}
extension PDFAnnotation {
    var novaRole: String? { value(forAnnotationKey: .init(rawValue: "/NovaRole")) as? String }
    func tag(_ role: String) { setValue(role, forAnnotationKey: .init(rawValue: "/NovaRole")) }
    var isPageDecoration: Bool { novaRole == "watermark" || novaRole == "folio" }
    var isRedaction: Bool { novaRole == "redaction" }
    var isEditableObject: Bool { !["Link", "Widget", "Popup"].contains(type ?? "") }
    var isMarkup: Bool { ["Highlight", "Underline", "StrikeOut"].contains(type ?? "") }
    var isTransformableObject: Bool {
        guard isEditableObject, !isPageDecoration, !isMarkup else { return false }
        return ["Stamp", "FreeText", "Square", "Circle", "Line", "Ink", "Text"].contains(type ?? "")
    }
    var isResizableObject: Bool {
        isTransformableObject && type != "Text"
    }
    var caption: String {
        if novaRole == "mask" { return "局部擦除" }
        if novaRole == "redaction" { return "待脱敏区域" }
        if novaRole == "watermark" { return "水印" }
        if novaRole == "folio" { return "页眉页脚" }
        if novaRole == "highlighterPen" { return "荧光笔迹" }
        return [
            "Highlight": "高亮", "Underline": "下划线", "StrikeOut": "删除线", "Text": "便签", "FreeText": "文字框",
            "Stamp": "图片 / 印章", "Square": "矩形框", "Circle": "椭圆", "Line": "线条", "Ink": "笔迹",
        ][type ?? ""] ?? "批注"
    }
}
