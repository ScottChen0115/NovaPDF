import PDFKit
import Observation

@MainActor @Observable final class AnnotationRegistry {
    struct Section: Identifiable {
        let page: PDFPage
        let rows: [PDFAnnotation]
        var id: ObjectIdentifier { ObjectIdentifier(page) }
    }
    private(set) var sections = [Section]()
    @ObservationIgnored private var groups = [String: Set<PDFAnnotation>]()
    @ObservationIgnored private var pageGroups = [PDFPage: [String: Set<PDFAnnotation>]]()
    @ObservationIgnored private var cursor = 0

    func update(_ page: PDFPage) {
        for (key, items) in pageGroups.removeValue(forKey: page) ?? [:] {
            groups[key]?.subtract(items)
            if groups[key]?.isEmpty == true { groups[key] = nil }
        }
        var memberships = [String: Set<PDFAnnotation>]()
        var seen = Set<String>()
        var rows = [PDFAnnotation]()
        for item in page.annotations {
            if let key = item.userName, key.hasPrefix("NovaPDF.group.") {
                memberships[key, default: []].insert(item)
                if item.novaRole == "mask" || !seen.insert(key).inserted { continue }
            }
            if item.isEditableObject { rows.append(item) }
        }
        for (key, items) in memberships { groups[key, default: []].formUnion(items) }
        if !memberships.isEmpty { pageGroups[page] = memberships }
        if let index = sections.firstIndex(where: { $0.page === page }) {
            if rows.isEmpty { sections.remove(at: index) } else { sections[index] = Section(page: page, rows: rows) }
        } else if !rows.isEmpty {
            guard let document = page.document else { return }
            let position = document.index(for: page)
            let index = sections.last.map { document.index(for: $0.page) < position } == true
                ? sections.endIndex
                : sections.firstIndex { document.index(for: $0.page) > position } ?? sections.endIndex
            sections.insert(Section(page: page, rows: rows), at: index)
        }
    }

    func scanNext(in document: PDFDocument) -> Bool {
        guard cursor < document.pageCount else { return false }
        let index = cursor
        cursor += 1
        if let page = document.page(at: index) { update(page) }
        return true
    }

    func members(of item: PDFAnnotation, in document: PDFDocument) -> [PDFAnnotation] {
        guard let key = item.userName, key.hasPrefix("NovaPDF.group.") else { return [item] }
        while scanNext(in: document) {}
        return Array(groups[key] ?? [item])
    }

    func resetOrder() {
        cursor = 0
        pageGroups.removeAll()
        groups.removeAll()
        sections.removeAll()
    }
}
