import AppKit
import PDFKit

enum ZOrderAction {
    case bringToFront, sendToBack
}

extension PDFController {
    var hasPendingRedactionsOrMasks: Bool {
        for i in 0..<document.pageCount {
            if let page = document.page(at: i),
               page.annotations.contains(where: { $0.isRedaction || $0.novaRole == "mask" }) {
                return true
            }
        }
        return false
    }

    var pendingRedactionCount: Int {
        var total = 0
        for i in 0..<document.pageCount {
            if let page = document.page(at: i) {
                total += page.annotations.filter(\.isRedaction).count
            }
        }
        return total
    }

    func copySelectedObject() -> Bool {
        guard let item = selected, item.isTransformableObject else { return false }
        copiedObject = ObjectGeometry.clone(item)
        return copiedObject != nil
    }

    @discardableResult
    func pasteCopiedObject() throws -> PDFAnnotation? {
        try checkEditing()
        guard let source = copiedObject else { return nil }
        let targetPage = try page(pageNumber)
        let box = targetPage.bounds(for: .cropBox)
        guard let clone = ObjectGeometry.clone(source, offset: CGPoint(x: 16, y: -16), in: box) else { return nil }
        add([(targetPage, clone)], title: "粘贴对象")
        select(clone)
        copiedObject = ObjectGeometry.clone(clone)
        return clone
    }

    @discardableResult
    func duplicateObject(_ item: PDFAnnotation, to rect: CGRect, on page: PDFPage) throws -> PDFAnnotation? {
        try checkEditing()
        guard let clone = ObjectGeometry.clone(item) else { return nil }
        let snap = ObjectGeometrySnapshot(annotation: clone)
        ObjectGeometry.apply(bounds: rect, to: clone, from: snap)
        add([(page, clone)], title: "复制对象")
        select(clone)
        return clone
    }

    func reorderObject(_ item: PDFAnnotation, action: ZOrderAction) throws {
        try checkEditing()
        guard let page = item.page, item.isTransformableObject else { return }
        let before = page.annotations
        guard let currentIndex = before.firstIndex(where: { $0 === item }) else { return }
        var after = before
        after.remove(at: currentIndex)
        switch action {
        case .bringToFront:
            // Keep interactive Widgets/Links intact at the top if any exist.
            let insertAt = after.firstIndex(where: { ["Widget", "Link"].contains($0.type ?? "") }) ?? after.endIndex
            after.insert(item, at: insertAt)
        case .sendToBack:
            // Keep page decorations and masks underneath normal objects.
            let insertAt = after.lastIndex(where: { $0.isPageDecoration || $0.novaRole == "mask" }).map { $0 + 1 } ?? 0
            after.insert(item, at: insertAt)
        }
        guard !zip(before, after).allSatisfy({ $0 === $1 }) else { return }
        func applyOrder(_ order: [PDFAnnotation]) {
            for a in page.annotations { page.removeAnnotation(a) }
            for a in order { page.addAnnotation(a) }
        }
        edit(action == .bringToFront ? "置于顶层" : "置于底层", pages: [page]) {
            applyOrder(after)
        } revert: {
            applyOrder(before)
        }
    }

    @discardableResult
    func markRedactions(matching query: String, options: SearchOptions = SearchOptions()) throws -> Int {
        try checkEditing()
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { throw WorkspaceError("请输入要脱敏标记的关键词。") }
        let regex = try options.expression(needle)
        var added = [(PDFPage, PDFAnnotation)]()
        for i in 0..<document.pageCount {
            guard let page = document.page(at: i), let text = page.string, !text.isEmpty else { continue }
            let full = NSRange(location: 0, length: (text as NSString).length)
            for match in regex.matches(in: text, range: full) where match.range.length > 0 {
                guard let sel = page.selection(for: match.range) else { continue }
                for line in sel.selectionsByLine() {
                    let rect = line.bounds(for: page)
                    guard !rect.isEmpty else { continue }
                    let mark = InkBuilder.redactionAnnotation(rect: rect.insetBy(dx: -1, dy: -1))
                    added.append((page, mark))
                }
            }
        }
        guard !added.isEmpty else { throw WorkspaceError("未找到匹配「\(needle)」的文字。") }
        add(added, title: "批量标记脱敏区域")
        return added.count
    }
}
