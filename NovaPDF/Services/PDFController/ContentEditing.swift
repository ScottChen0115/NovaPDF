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
        let strokeVisible = (stroke.usingColorSpace(.sRGB)?.alphaComponent ?? stroke.alphaComponent) > 0.01
        return VectorShapeHelper.makeRectangle(
            bounds: rect,
            fill: fill,
            stroke: strokeVisible ? stroke : nil,
            lineWidth: fill == nil ? 1.5 : 0
        )
    }

    func textObject(_ text: String, bounds: CGRect, format: TextFormat) -> PDFAnnotation {
        let a = VectorFreeTextAnnotation(
            bounds: bounds,
            text: text,
            font: format.font,
            fontColor: format.color
        )
        a.tag("text")
        return a
    }

    func lineDraft(page: PDFPage, selection: PDFSelection) -> (InlineDraft, TextFormat) {
        let box = selection.bounds(for: page)
        let paper = PageRendering.paper(on: page, near: box)
        let resolved = PDFFontMatcher.resolveFormat(
            page: page,
            selection: selection,
            rect: box,
            textHint: selection.string ?? ""
        )
        return (
            InlineDraft(
                page: page,
                bounds: box,
                text: selection.string ?? "",
                paper: paper,
                initialFormat: resolved.format,
                baselineOrigin: resolved.baselineOrigin,
                isOriginalEdit: true
            ),
            resolved.format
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

    func applyNativePageReplacements(
        _ replacements: [ObjectIdentifier: PDFPage],
        title: String,
        notice: String? = nil,
        extraApply: (@MainActor () -> Void)? = nil,
        extraRevert: (@MainActor () -> Void)? = nil
    ) {
        guard !replacements.isEmpty else { return }
        let original = (0..<count).compactMap(document.page(at:))
        let updated = original.map { replacements[ObjectIdentifier($0)] ?? $0 }
        let beforeOutline = OutlineSnapshot.capture(document.outlineRoot)
        func remap(_ node: OutlineSnapshot.Node) -> OutlineSnapshot.Node {
            let next = node.page.flatMap { replacements[ObjectIdentifier($0)] }
            return .init(title: node.title, page: next ?? node.page, point: node.point, children: node.children.map(remap))
        }
        let afterOutline = OutlineSnapshot(roots: beforeOutline.roots.map(remap))
        let hasOutline = !beforeOutline.roots.isEmpty
        let previousNotice = paragraphNotice

        edit(title, delta: .order(before: original, after: updated)) { [weak self] in
            self?.installOrder(updated)
            extraApply?()
            if hasOutline { self?.document.outlineRoot = afterOutline.buildOutline() }
            if let notice { self?.paragraphNotice = notice }
        } revert: { [weak self] in
            self?.installOrder(original)
            extraRevert?()
            if hasOutline { self?.document.outlineRoot = beforeOutline.buildOutline() }
            if notice != nil { self?.paragraphNotice = previousNotice }
        }
    }

    func commitInline(_ text: String) throws {
        guard var draft = inline else { return }
        try checkEditing()
        if let target = draft.paragraph {
            guard text != target.text || format != draft.initialFormat else { return }
            if let existingAnnotation = draft.existing {
                let old = group(existingAnnotation)
                let existing = ParagraphReflowMetadata.read(existingAnnotation)
                let (objects, overflow) = try prepareParagraphReflow(
                    page: draft.page, target: target,
                    newText: text, format: format, preserveGroup: existingAnnotation.userName,
                    preferredLineHeight: existing?.preferredLineHeight)
                try exchange(removing: old, adding: objects, title: "重排整段文字")
                select(objects.last?.1)
                paragraphNotice = overflow ? ParagraphReflowEngine.overflowNotice : nil
                return
            }
            // Native vector content-stream paragraph rewrite (zero mask/FreeText stickers).
            guard document.allowsDocumentAssembly else {
                let (objects, overflow) = try prepareParagraphReflow(
                    page: draft.page, target: target, newText: text, format: format)
                try exchange(removing: [], adding: objects, title: "重排整段文字")
                select(objects.last?.1)
                paragraphNotice = overflow ? ParagraphReflowEngine.overflowNotice : nil
                return
            }
            let geometry = try PageGeometryEngine(draft.page)
            let boxes = target.lineRects.map { $0.intersection(geometry.crop) }
            guard !target.lineRects.isEmpty, boxes.allSatisfy({ !$0.isEmpty }),
                  !boxes.contains(where: { hasProtectedArea($0, on: draft.page) }),
                  !hasProtectedArea(target.bounds, on: draft.page) else {
                throw WorkspaceError("段落与脱敏区域重叠或边界无效。")
            }
            let rewriteEdit = NativeTextEdit(
                targetRects: boxes,
                newText: text,
                format: format,
                paragraphBounds: target.bounds
            )
            let result = try PDFContentRewriter.replaceText(on: draft.page, edits: [rewriteEdit])
            let notice: String? = result.overflow
                ? ParagraphReflowEngine.overflowNotice
                : (result.usedScannedFallback ? PDFContentRewriter.scannedFallbackNotice : nil)
            applyNativePageReplacements(
                [ObjectIdentifier(draft.page): result.page],
                title: "重排整段文字",
                notice: notice
            )
            select(nil)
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
        } else if draft.isOriginalEdit || draft.paper != nil {
            if text == draft.text && (draft.initialFormat == nil || draft.initialFormat == format) { return }
            guard !hasProtectedArea(draft.bounds, on: draft.page) else {
                throw WorkspaceError("此区域已标记脱敏，不能编辑原文。")
            }
            if document.allowsDocumentAssembly {
                let rewriteEdit = NativeTextEdit(
                    targetRects: [draft.bounds],
                    newText: text,
                    format: format,
                    baselineOrigin: draft.baselineOrigin,
                    originalTargetText: draft.text
                )
                let result = try PDFContentRewriter.replaceText(on: draft.page, edits: [rewriteEdit])
                applyNativePageReplacements(
                    [ObjectIdentifier(draft.page): result.page],
                    title: "编辑原文",
                    notice: result.usedScannedFallback ? PDFContentRewriter.scannedFallbackNotice : nil
                )
                select(nil)
            } else {
                draft.text = text
                let objects = replacementObjects(draft, format: format)
                add(objects, title: "编辑原文")
                select(objects.last?.1)
            }
        } else {
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
            draft.text = text
            let objects = replacementObjects(draft, format: format)
            add(objects, title: "添加文字")
            select(objects.last?.1)
        }
    }

    func replacePDFText(pageNumber: Int, target: String, replacement: String, all: Bool) throws -> Int {
        try checkEditing()
        guard !target.isEmpty else { throw WorkspaceError("请输入要替换的文字。") }
        let pages = all ? (0..<count).compactMap(document.page(at:)) : [try page(pageNumber)]
        var pageEdits = [(page: PDFPage, edits: [NativeTextEdit])]()
        var annotationUpdates = [(annotation: PDFAnnotation, before: String, after: String)]()
        var matches = 0

        for page in pages {
            let analysis = PDFStreamParser.analyze(page)
            let masks = page.annotations.filter { $0.novaRole == "mask" }
            var editsForPage = [NativeTextEdit]()
            for range in Self.ranges(of: target, in: page.string ?? "") {
                guard let selection = page.selection(for: range) else { continue }
                let lines = selection.selectionsByLine()
                guard let first = lines.first else { continue }
                let lineRects = lines.map { $0.bounds(for: page) }.filter { !$0.isEmpty }
                guard let firstRect = lineRects.first else { continue }
                if masks.contains(where: { $0.bounds.contains(CGPoint(x: firstRect.midX, y: firstRect.midY)) }) {
                    continue
                }
                if lineRects.contains(where: { hasProtectedArea($0, on: page) }) { continue }
                let resolved = PDFFontMatcher.resolveFormat(
                    page: page, selection: first, rect: firstRect, analysis: analysis, textHint: first.string ?? target)
                editsForPage.append(NativeTextEdit(
                    targetRects: lineRects,
                    newText: replacement,
                    format: resolved.format,
                    baselineOrigin: resolved.baselineOrigin,
                    originalTargetText: selection.string ?? target
                ))
                matches += 1
            }
            if !editsForPage.isEmpty {
                pageEdits.append((page, editsForPage))
            }
            for item in page.annotations where item.type == "FreeText" && !item.isPageDecoration {
                let before = item.contents ?? ""
                let hits = Self.ranges(of: target, in: before)
                if !hits.isEmpty {
                    matches += hits.count
                    annotationUpdates.append((
                        item, before,
                        before.replacingOccurrences(of: target, with: replacement, options: .caseInsensitive)
                    ))
                }
            }
        }

        guard matches > 0 else { throw WorkspaceError("没有找到可见的匹配文字。") }

        if !pageEdits.isEmpty && document.allowsDocumentAssembly {
            var replacements = [ObjectIdentifier: PDFPage]()
            var usedScannedFallback = false
            for entry in pageEdits {
                let result = try PDFContentRewriter.replaceText(on: entry.page, edits: entry.edits)
                // Also apply FreeText annotation replacements on the copied annotations of this rewritten page.
                for item in result.page.annotations where item.type == "FreeText" && !item.isPageDecoration {
                    let before = item.contents ?? ""
                    if !Self.ranges(of: target, in: before).isEmpty {
                        item.contents = before.replacingOccurrences(of: target, with: replacement, options: .caseInsensitive)
                    }
                }
                replacements[ObjectIdentifier(entry.page)] = result.page
                usedScannedFallback = usedScannedFallback || result.usedScannedFallback
            }
            let untouchedAnnotationUpdates = annotationUpdates.filter { update in
                guard let page = update.annotation.page else { return false }
                return replacements[ObjectIdentifier(page)] == nil
            }
            applyNativePageReplacements(
                replacements,
                title: "替换文字",
                notice: usedScannedFallback ? PDFContentRewriter.scannedFallbackNotice : nil,
                extraApply: {
                    for u in untouchedAnnotationUpdates { u.annotation.contents = u.after }
                },
                extraRevert: {
                    for u in untouchedAnnotationUpdates { u.annotation.contents = u.before }
                }
            )
            return matches
        }

        // Annotation-only replacement (or assembly-restricted document fallback).
        var inserts = [(PDFPage, PDFAnnotation)]()
        for entry in pageEdits {
            for edit in entry.edits {
                guard let firstRect = edit.targetRects.first else { continue }
                let draft = InlineDraft(
                    page: entry.page, bounds: firstRect, text: edit.newText,
                    paper: PageRendering.paper(on: entry.page, near: firstRect),
                    initialFormat: edit.format
                )
                let objects = replacementObjects(draft, format: edit.format)
                inserts += objects
                for rect in edit.targetRects.dropFirst() {
                    let mask = rectangle(rect, fill: PageRendering.paper(on: entry.page, near: rect), stroke: .clear)
                    mask.tag("mask")
                    mask.userName = objects.last?.1.userName
                    inserts.append((entry.page, mask))
                }
            }
        }
        edit("替换文字", pages: inserts.map(\.0) + annotationUpdates.compactMap { $0.annotation.page }) {
            for (page, item) in inserts { page.addAnnotation(item) }
            for u in annotationUpdates { u.annotation.contents = u.after }
        } revert: {
            for (page, item) in inserts.reversed() { page.removeAnnotation(item) }
            for u in annotationUpdates { u.annotation.contents = u.before }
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

    @discardableResult func placeVectorStamp(payload: VectorStampPayload, size: CGSize, title: String = "插入签章") throws -> PDFAnnotation {
        try checkEditing()
        let page = try page(pageNumber)
        let box = page.bounds(for: .cropBox)
        let factor = min(1, box.width * 0.8 / max(1, size.width), box.height * 0.8 / max(1, size.height))
        let width = size.width * factor
        let height = size.height * factor
        let bounds = CGRect(x: box.midX - width / 2, y: box.midY - height / 2, width: width, height: height)
        let a = try ImageStamp.makeVector(bounds: bounds, role: "image", payload: payload)
        add([(page, a)], title: title)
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
                        kCGImageSourceThumbnailMaxPixelSize: 4096,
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
            let payload = VectorStampPayload.watermark(
                text: style.text,
                red: CGFloat(style.red),
                green: CGFloat(style.green),
                blue: CGFloat(style.blue),
                opacity: CGFloat(style.opacity),
                rotation: style.rotation,
                tiled: style.tiled,
                pageRotation: geometry.rotation,
                designWidth: geometry.crop.width,
                designHeight: geometry.crop.height
            )
            items = [try ImageStamp.makeVector(bounds: geometry.crop, role: role, payload: payload)]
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
