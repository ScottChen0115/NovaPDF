import AppKit
import PDFKit
import UniformTypeIdentifiers

struct Decoration: Codable, Equatable, Sendable {
    var text = "机密"
    var header = ""
    var footer = "第 {page} 页 / 共 {total} 页"
    var opacity = 0.22
    var rotation = -32.0
    var tiled = false
    var red = 0.34, green = 0.37, blue = 0.47
    var color: NSColor { NSColor(srgbRed: red, green: green, blue: blue, alpha: 1) }
    static let key = PDFAnnotationKey(rawValue: "/NovaDecoration")
    static func read(_ item: PDFAnnotation) -> Self? {
        guard let json = item.value(forAnnotationKey: key) as? String else { return nil }
        return try? JSONDecoder().decode(Self.self, from: Data(json.utf8))
    }
}
extension PDFController {
    func rectangle(_ rect: CGRect, fill: NSColor?, stroke: NSColor) -> PDFAnnotation {
        let a = PDFAnnotation(bounds: rect, forType: .square, withProperties: nil)
        a.color = stroke
        a.interiorColor = fill
        let border = PDFBorder()
        border.lineWidth = fill == nil ? 1.5 : 0
        a.border = border
        return a
    }
    func textObject(_ text: String, bounds: CGRect, format: TextFormat) -> PDFAnnotation {
        let a = PDFAnnotation(bounds: bounds, forType: .freeText, withProperties: nil)
        a.contents = text
        a.font = format.font
        a.fontColor = format.color
        a.color = .clear
        let border = PDFBorder()
        border.lineWidth = 0
        a.border = border
        a.tag("text")
        return a
    }
    func lineDraft(page: PDFPage, selection: PDFSelection) -> (InlineDraft, TextFormat) {
        let box = selection.bounds(for: page)
        let attributed = selection.attributedString
        let attributes = (attributed?.length ?? 0) > 0 ? attributed?.attributes(at: 0, effectiveRange: nil) : nil
        let paper = PageRendering.paper(on: page, near: box)
        let color =
            attributes?[.foregroundColor] as? NSColor ?? PageRendering.lettering(on: page, in: box, paper: paper)
        let style = TextFormat(font: attributes?[.font] as? NSFont, color: color, height: box.height)
        return (
            InlineDraft(page: page, bounds: box, text: selection.string ?? "", paper: paper, initialFormat: style),
            style
        )
    }
    func replacementObjects(_ draft: InlineDraft, format: TextFormat) -> [(PDFPage, PDFAnnotation)] {
        guard let geometry = try? PageGeometryEngine(draft.page) else { return [] }
        let start = draft.bounds.applying(geometry.toDisplay).standardized
        var rect = start
        let size = (draft.text as NSString).size(withAttributes: [.font: format.font])
        rect.size.width = min(geometry.displayedSize.width - rect.minX, max(rect.width, ceil(size.width) + 4))
        let wrapped = (draft.text as NSString).boundingRect(
            with: CGSize(width: max(1, rect.width - 3), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: format.font])
        rect.size.height = max(rect.height, max(size.height, ceil(wrapped.height)) + 2)
        rect.origin.y = start.maxY - rect.height
        rect = rect.intersection(geometry.displayBounds).applying(geometry.toDisplay.inverted()).standardized
        let text = textObject(draft.text, bounds: rect, format: format)
        text.setValue(geometry.rotation, forAnnotationKey: .init(rawValue: "/Rotate"))
        guard let paper = draft.paper else { return [(draft.page, text)] }
        let mask = rectangle(draft.bounds.insetBy(dx: -0.6, dy: -0.6), fill: paper, stroke: .clear)
        mask.tag("mask")
        let id = session.annotations.makeGroupID()
        mask.userName = id
        text.userName = id
        return [(draft.page, mask), (draft.page, text)]
    }
    func commitInline(_ text: String) throws {
        guard var draft = inline else { return }
        try checkEditing()
        if let target = draft.paragraph {
            guard text != target.text || format != draft.initialFormat else { return }
            let old = draft.existing.map(group) ?? []
            let existing = draft.existing.flatMap(ParagraphReflowMetadata.read)
            let (objects, overflow) = try prepareParagraphReflow(page: draft.page, target: target,
                newText: text, format: format, preserveGroup: draft.existing?.userName,
                preferredLineHeight: existing?.preferredLineHeight)
            try exchange(removing: old, adding: objects, title: "重排整段文字")
            select(objects.last?.1)
            paragraphNotice = overflow ? ParagraphReflowEngine.overflowNotice : nil
            return
        }
        if let item = draft.existing {
            let style = format
            let unchanged = (item.contents ?? "") == text
                && (draft.initialFormat == nil || draft.initialFormat == style)
            if unchanged { return }
            draft.text = text
            let before = (item.contents, item.font, item.fontColor, item.bounds)
            guard let bounds = replacementObjects(draft, format: style).last?.1.bounds else { throw WorkspaceError("文字边界无效。") }
            edit("编辑文字", pages: [draft.page]) {
                item.contents = text
                item.font = style.font
                item.fontColor = style.color
                item.bounds = bounds
            } revert: {
                item.contents = before.0
                item.font = before.1
                item.fontColor = before.2
                item.bounds = before.3
            }
        } else {
            if draft.paper == nil && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
            if draft.paper != nil && text == draft.text
                && (draft.initialFormat == nil || draft.initialFormat == format) { return }
            draft.text = text
            let objects = replacementObjects(draft, format: format)
            add(objects, title: draft.paper == nil ? "添加文字" : "编辑原文")
            select(objects.last?.1)
        }
    }
    func replacePDFText(pageNumber: Int, target: String, replacement: String, all: Bool) throws -> Int {
        try checkEditing()
        guard !target.isEmpty else { throw WorkspaceError("请输入要替换的文字。") }
        let pages = all ? (0..<count).compactMap(document.page(at:)) : [try page(pageNumber)]
        var inserts: [(PDFPage, PDFAnnotation)] = []
        var updates: [(PDFAnnotation, String, String)] = []
        var matches = 0
        for page in pages {
            let masks = page.annotations.filter { $0.novaRole == "mask" }
            for range in Self.ranges(of: target, in: page.string ?? "") {
                guard let selection = page.selection(for: range) else { continue }
                let lines = selection.selectionsByLine()
                guard let first = lines.first else { continue }
                let firstRect = first.bounds(for: page)
                if masks.contains(where: { $0.bounds.contains(CGPoint(x: firstRect.midX, y: firstRect.midY)) }) {
                    continue
                }
                var (draft, style) = lineDraft(page: page, selection: first)
                draft.text = replacement
                let objects = replacementObjects(draft, format: style)
                inserts += objects
                for line in lines.dropFirst() {
                    let rect = line.bounds(for: page)
                    let mask = rectangle(rect, fill: PageRendering.paper(on: page, near: rect), stroke: .clear)
                    mask.tag("mask")
                    mask.userName = objects.last?.1.userName
                    inserts.append((page, mask))
                }
                matches += 1
            }
            for item in page.annotations where item.type == "FreeText" && !item.isPageDecoration {
                let before = item.contents ?? ""
                let hits = Self.ranges(of: target, in: before)
                if !hits.isEmpty {
                    matches += hits.count
                    updates.append(
                        (
                            item, before,
                            before.replacingOccurrences(of: target, with: replacement, options: .caseInsensitive)
                        ))
                }
            }
        }
        guard matches > 0 else { throw WorkspaceError("没有找到可见的匹配文字。") }
        edit("替换文字", pages: inserts.map(\.0) + updates.compactMap { $0.0.page }) {
            for (page, item) in inserts { page.addAnnotation(item) }
            for (item, _, after) in updates { item.contents = after }
        } revert: {
            for (page, item) in inserts.reversed() { page.removeAnnotation(item) }
            for (item, before, _) in updates { item.contents = before }
        }
        return matches
    }
    @discardableResult func placeImage(_ image: CGImage, size: CGSize? = nil) throws -> PDFAnnotation {
        try checkEditing()
        let page = try page(pageNumber)
        let box = page.bounds(for: .cropBox)
        let desired = size ?? CGSize(width: 180, height: 180 * CGFloat(image.height) / CGFloat(image.width))
        let factor = min(1, box.width * 0.8 / desired.width, box.height * 0.8 / desired.height)
        let width = desired.width * factor
        let height = desired.height * factor
        let a = try ImageStamp.make(
            image, bounds: CGRect(x: box.midX - width / 2, y: box.midY - height / 2, width: width, height: height))
        add([(page, a)], title: "插入图像")
        tool = .pointer
        select(a)
        return a
    }
    func importImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg]
        panel.title = "插入图片或透明印章"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        attempt {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                let image = CGImageSourceCreateThumbnailAtIndex(
                    source, 0,
                    [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: 2400,
                    ] as CFDictionary)
            else { throw WorkspaceError("无法读取图片。") }
            _ = try placeImage(image)
        }
    }
    func applyDecoration(_ style: Decoration, role: String, range: ClosedRange<Int>, remove: Bool) throws {
        try checkEditing()
        guard range.lowerBound > 0, range.upperBound <= count, (0...1).contains(style.opacity), style.rotation.isFinite
        else {
            throw WorkspaceError("页码或透明度无效。")
        }
        var old = [PDFAnnotation]()
        var new = [(PDFPage, PDFAnnotation)]()
        for n in range {
            let page = try page(n)
            old += page.annotations.filter { $0.novaRole == role }
            if !remove { new += try decorations(style, role: role, page: page, number: n).map { (page, $0) } }
        }
        try exchange(removing: old, adding: new, title: role == "watermark" ? "设置水印" : "设置页眉页脚")
    }

    func decorations(_ style: Decoration, role: String, page: PDFPage, number n: Int) throws -> [PDFAnnotation] {
        let geometry = try PageGeometryEngine(page)
        let box = geometry.displayBounds
        let json = String(decoding: try JSONEncoder().encode(style), as: UTF8.self)
        var items: [PDFAnnotation] = []
        if role == "watermark" {
            guard !style.text.isEmpty else { throw WorkspaceError("请输入水印文字。") }
            let image = try ImageStamp.artwork(size: geometry.crop.size) {
                let pageToBitmap = CGAffineTransform(translationX: -geometry.crop.minX, y: -geometry.crop.minY)
                NSGraphicsContext.current?.cgContext.concatenate(geometry.toDisplay.inverted().concatenating(pageToBitmap))
                let font = NSFont.systemFont(ofSize: min(48, box.width / 8), weight: .semibold)
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: font, .foregroundColor: style.color.withAlphaComponent(style.opacity),
                ]
                let text = style.text as NSString
                let size = text.size(withAttributes: attrs)
                let columns = style.tiled ? 3 : 1
                let rows = style.tiled ? 4 : 1
                for row in 0..<rows {
                    for col in 0..<columns {
                        NSGraphicsContext.saveGraphicsState()
                        let transform = NSAffineTransform()
                        transform.translateX(
                            by: (CGFloat(col) + 0.5) * box.width / CGFloat(columns),
                            yBy: (CGFloat(row) + 0.5) * box.height / CGFloat(rows))
                        transform.rotate(byDegrees: style.rotation)
                        let factor = min(1, box.width / (CGFloat(columns) * max(1, size.width) * 1.12))
                        transform.scale(by: factor)
                        transform.concat()
                        text.draw(at: CGPoint(x: -size.width / 2, y: -size.height / 2), withAttributes: attrs)
                        NSGraphicsContext.restoreGraphicsState()
                    }
                }
            }
            items = [try ImageStamp.make(image, bounds: geometry.crop)]
        } else {
            for (key, template) in [("header", style.header), ("footer", style.footer)] where !template.isEmpty {
                var format = TextFormat()
                format.size = 10
                format.color = style.color
                let y = key == "header" ? box.maxY - 26 : box.minY + 10
                let a = textObject(
                    folio(template, n),
                    bounds: CGRect(x: box.minX + 12, y: y, width: max(1, box.width - 24), height: 16).applying(geometry.toDisplay.inverted()).standardized,
                    format: format)
                a.alignment = .center
                a.setValue(geometry.rotation, forAnnotationKey: .init(rawValue: "/Rotate"))
                a.setValue(template, forAnnotationKey: .init(rawValue: "/NovaTemplate"))
                items.append(a)
            }
        }
        for a in items {
            a.tag(role)
            a.setValue(json, forAnnotationKey: Decoration.key)
        }
        return items
    }
    func folio(_ template: String, _ n: Int) -> String {
        template.replacingOccurrences(of: "{page}", with: String(n)).replacingOccurrences(
            of: "{total}", with: String(document.pageCount))
    }
    func refreshFolios() {
        var changed = Set<PDFPage>()
        for (page, items) in session.annotations.folios {
            guard let n = number(of: page) else { continue }
            var dirty = false
            for item in items {
                guard let template = item.value(forAnnotationKey: .init(rawValue: "/NovaTemplate")) as? String else { continue }
                let value = folio(template, n)
                if item.contents != value {
                    item.contents = value
                    dirty = true
                }
            }
            if dirty { changed.insert(page) }
        }
        session.invalidate(changed)
    }
}
