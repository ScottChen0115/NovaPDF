import AppKit
import PDFKit

extension PDFController {
    func checkEditing() throws {
        try requirePrimaryDocument()
        guard document.allowsCommenting else { throw WorkspaceError("此文档限制编辑。") }
    }
    func group(_ item: PDFAnnotation) -> [PDFAnnotation] {
        session.annotations.members(of: item, in: document)
    }
    func select(_ item: PDFAnnotation?) {
        if item?.userName?.hasPrefix("NovaPDF.group.") == true { prepareAnnotationIndex() }
        selected = item
        if let item, item.type == "FreeText" {
            format = TextFormat(font: item.font, color: item.fontColor, height: item.bounds.height)
        }
        view.window?.makeFirstResponder(view)
        view.refreshAdornments()
    }
    func exchange(removing: [PDFAnnotation], adding: [(PDFPage, PDFAnnotation)], title: String) throws {
        try checkEditing()
        let removed = removing.flatMap { [$0] + ($0.popup.map { [$0] } ?? []) }
        let removedIDs = Set(removed.map(ObjectIdentifier.init))
        var pages = Set(adding.map(\.0))
        pages.formUnion(removed.compactMap(\.page))
        let states = pages.map { page in
            let before = page.annotations
            let after =
                before.filter { !removedIDs.contains(ObjectIdentifier($0)) } + adding.filter { $0.0 === page }.map(\.1)
            return (page, before, after)
        }
        guard !states.isEmpty else { return }
        // Restore order as well as membership: masks must stay beneath their replacement text.
        func restore(_ page: PDFPage, _ order: [PDFAnnotation]) {
            let before = page.annotations
            let prefix = zip(before, order).prefix { $0 === $1 }.count
            for item in before.dropFirst(prefix) { page.removeAnnotation(item) }
            for item in order.dropFirst(prefix) where !page.annotations.contains(item) { page.addAnnotation(item) }
        }
        if let selected, removedIDs.contains(ObjectIdentifier(selected)) { select(nil) }
        edit(title, pages: Array(pages)) {
            for (page, _, after) in states { restore(page, after) }
        } revert: {
            for (page, before, _) in states { restore(page, before) }
        }
    }
    func delete(_ item: PDFAnnotation) throws { try exchange(removing: group(item), adding: [], title: "删除批注") }
    func recolor(_ item: PDFAnnotation, ink: Ink) throws {
        try checkEditing()
        let supportedTypes: Set<String> = ["Text", "Ink", "Square", "Circle", "Line", "FreeText"]
        let items = group(item).filter { $0.isMarkup || supportedTypes.contains($0.type ?? "") }
        let snapshots = items.map { (annotation: $0, color: $0.color, fontColor: $0.fontColor) }
        guard !items.isEmpty else { return }
        edit("更改颜色", pages: items.compactMap(\.page)) {
            for a in items {
                if a.type == "FreeText" {
                    a.fontColor = ink.color.withAlphaComponent(1)
                } else if a.novaRole == "highlighterPen" {
                    a.color = ink.color.withAlphaComponent(0.42)
                } else if a.isMarkup || a.type == "Text" {
                    a.color = ink.color
                } else {
                    a.color = ink.color.withAlphaComponent(1)
                }
            }
        } revert: {
            for snap in snapshots {
                if snap.annotation.type == "FreeText" {
                    snap.annotation.fontColor = snap.fontColor
                } else {
                    snap.annotation.color = snap.color
                }
            }
        }
    }
    func comment(_ item: PDFAnnotation, text: String) throws {
        try checkEditing()
        let items = group(item).filter { $0.novaRole != "mask" }
        let snapshots = items.map { ($0, $0.contents, $0.popup, $0.popup?.contents) }
        edit("编辑备注", pages: items.compactMap(\.page)) { [weak self] in
            for item in items {
                guard let page = item.page else { continue }
                if item.type != "FreeText" { item.contents = text }
                if item.popup == nil { self?.attachPopup(to: item, page: page) }
                if let popup = item.popup {
                    popup.contents = text
                    if !page.annotations.contains(popup) { page.addAnnotation(popup) }
                }
            }
        } revert: {
            for (item, contents, previous, comment) in snapshots {
                if let popup = item.popup, popup !== previous { item.page?.removeAnnotation(popup) }
                item.popup = previous
                previous?.contents = comment
                item.contents = contents
            }
        }
    }
    func annotationsMatching(pageNumber: Int, filter: String) throws -> [PDFAnnotation] {
        let pages = pageNumber == 0 ? (0..<count).compactMap(document.page(at:)) : [try page(pageNumber)]
        let candidates = pages.flatMap(\.annotations).filter { $0.isEditableObject && $0.novaRole == nil }
        let needle = filter.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let aliases = [
            ("yellow", "黄", Ink.yellow), ("mint", "绿", .mint), ("sky", "蓝", .sky), ("rose", "粉", .rose),
            ("lavender", "紫", .lavender),
        ]
        let color = aliases.first { needle.contains($0.0) || needle.contains($0.1) }?.2
        let kinds = [
            ("highlight", "高亮", "Highlight"), ("underline", "下划线", "Underline"), ("strike", "删除线", "StrikeOut"),
            ("note", "便签", "Text"), ("ink", "笔迹", "Ink"),
        ]
        let kind = kinds.first { needle.contains($0.0) || needle.contains($0.1) }?.2
        let matched = candidates.filter { item in
            if needle.isEmpty || ["all", "全部", "*", "所有批注"].contains(needle) { return true }
            if let kind, kind != item.type { return false }
            if let color, let rgb = item.color.usingColorSpace(.sRGB) {
                let closest = Ink.allCases.min { a, b in
                    func distance(_ ink: Ink) -> CGFloat {
                        let c = ink.color
                        return pow(rgb.redComponent - c.redComponent, 2) + pow(rgb.greenComponent - c.greenComponent, 2)
                            + pow(rgb.blueComponent - c.blueComponent, 2)
                    }
                    return distance(a) < distance(b)
                }
                return closest == color
            }
            if kind != nil { return true }
            return [item.contents, item.popup?.contents, item.page?.selection(for: item.bounds)?.string]
                .compactMap { $0 }.contains { $0.localizedCaseInsensitiveContains(needle) }
        }
        let scope = Set(pages)
        let items = Set(matched.flatMap(group)).filter { $0.page.map(scope.contains) == true }
        return Array(items)
    }
    func clearAnnotations(pageNumber: Int, filter: String) throws -> Int {
        let items = try annotationsMatching(pageNumber: pageNumber, filter: filter)
        try exchange(removing: items, adding: [], title: "清除批注")
        return items.count
    }
    func setFormat(_ value: TextFormat) {
        format = value
        if inline != nil {
            view.updateInlineFont()
            return
        }
        guard let item = selected, item.type == "FreeText" else { return }
        let oldFont = item.font
        let oldColor = item.fontColor
        attempt {
            try checkEditing()
            edit("调整文字格式", pages: [item.page].compactMap { $0 }) {
                item.font = value.font
                item.fontColor = value.color
            } revert: {
                item.font = oldFont
                item.fontColor = oldColor
            }
        }
    }
}
