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
        var matches = [Int: [NSRange]]()
        for i in 0..<document.pageCount {
            guard let page = document.page(at: i), let text = page.string, !text.isEmpty else { continue }
            matches[i + 1] = regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).map(\.range)
        }
        return try applyRedactionMatches(matches)
    }

    func previewRedactionMatches(_ pattern: String, options: SearchOptions) async throws -> [Int: [NSRange]] {
        let expression = try options.expression(pattern)
        let revision = self.revision
        let worker = PageWorker()
        var matches = [Int: [NSRange]]()
        var total = 0
        for offset in 0..<count {
            try Task.checkCancellation()
            guard !sessionClosed, revision == self.revision else { throw WorkspaceError("文档已改变，请重新匹配。") }
            guard let source = session.searchSource(at: offset) else { continue }
            let ranges = await worker.search(expression, in: source)
            total += ranges.count
            guard total <= 10_000 else { throw WorkspaceError("匹配超过 10,000 处，请缩小条件。") }
            if !ranges.isEmpty { matches[offset + 1] = ranges }
        }
        return matches
    }

    func applyRedactionMatches(_ matches: [Int: [NSRange]]) throws -> Int {
        try checkEditing()
        var added = [(PDFPage, PDFAnnotation)]()
        for number in matches.keys.sorted() {
            let page = try page(number)
            for range in matches[number, default: []] where range.length > 0 {
                guard let selection = page.selection(for: range) else { continue }
                for line in selection.selectionsByLine() {
                    let rect = line.bounds(for: page)
                    if !rect.isEmpty { added.append((page, InkBuilder.redactionAnnotation(rect: rect.insetBy(dx: -1, dy: -1)))) }
                }
            }
        }
        guard !added.isEmpty else { throw WorkspaceError("未找到可标记的文字。") }
        add(added, title: "批量标记脱敏区域")
        return added.count
    }
}
