import PDFKit
import Observation

@MainActor @Observable final class AnnotationRegistry {
    @MainActor @Observable final class Section: Identifiable {
        let page: PDFPage
        var rows: [PDFAnnotation]
        init(page: PDFPage, rows: [PDFAnnotation]) {
            self.page = page
            self.rows = rows
        }
    }
    private(set) var sections = [Section]()
    @ObservationIgnored private var groups = [String: Set<PDFAnnotation>]()
    @ObservationIgnored private(set) var folios = [PDFPage: [PDFAnnotation]]()
    @ObservationIgnored private var pageGroups = [PDFPage: [String: Set<PDFAnnotation>]]()
    @ObservationIgnored private var cursor = 0
    @ObservationIgnored private var completeGroups = Set<String>()
    @ObservationIgnored private var sectionsByPage = [PDFPage: Section]()

    @ObservationIgnored private var source: SourceAnnotationIndex?
    @ObservationIgnored private var indexing: Task<SourceAnnotationIndex?, Never>?
    @ObservationIgnored private var originalOrder = true
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private(set) var pageReads = 0

    func prepare(_ lease: SnapshotLease?) async {
        guard originalOrder, source == nil, let lease else { return }
        let token = generation
        let task = indexing ?? Task.detached(priority: .utility) { SourceAnnotationIndex.read(lease) }
        indexing = task
        let result = await task.value
        guard generation == token else { return }
        if originalOrder { source = result }
        indexing = nil
    }

    func discardSourceIndex() {
        generation = UUID()
        originalOrder = false
        source = nil
        indexing?.cancel()
        indexing = nil
    }

    func rebase() {
        discardSourceIndex()
        originalOrder = true
        cursor = 0
    }

    func makeGroupID() -> String {
        let key = "NovaPDF.group." + UUID().uuidString
        completeGroups.insert(key)
        return key
    }

    func indexedMembers(of item: PDFAnnotation) -> Set<PDFAnnotation> {
        guard let key = item.userName else { return [item] }
        return groups[key] ?? [item]
    }

    private func removeMemberships(of page: PDFPage) {
        for (key, items) in pageGroups.removeValue(forKey: page) ?? [:] {
            groups[key]?.subtract(items)
            if groups[key]?.isEmpty == true { groups[key] = nil }
        }
    }

    func update(_ page: PDFPage) {
        pageReads += 1
        removeMemberships(of: page)
        var pageFolios = [PDFAnnotation]()
        var memberships = [String: Set<PDFAnnotation>]()
        var seen = Set<String>()
        var rows = [PDFAnnotation]()
        for item in page.annotations {
            if item.novaRole == "folio" { pageFolios.append(item) }
            if let key = item.userName, key.hasPrefix("NovaPDF.group.") {
                memberships[key, default: []].insert(item)
                if item.novaRole == "mask" || !seen.insert(key).inserted { continue }
            }
            if item.isEditableObject { rows.append(item) }
        }
        for (key, items) in memberships { groups[key, default: []].formUnion(items) }
        folios[page] = pageFolios.isEmpty ? nil : pageFolios
        if !memberships.isEmpty { pageGroups[page] = memberships }
        if let section = sectionsByPage[page] {
            if rows.isEmpty {
                sectionsByPage[page] = nil
                sections.removeAll { $0 === section }
            } else { section.rows = rows }
        } else if !rows.isEmpty {
            guard let document = page.document else { return }
            let position = document.index(for: page)
            let index = sections.last.map { document.index(for: $0.page) < position } == true
                ? sections.endIndex
                : sections.firstIndex { document.index(for: $0.page) > position } ?? sections.endIndex
            let section = Section(page: page, rows: rows)
            sectionsByPage[page] = section
            sections.insert(section, at: index)
        }
    }

    func scanNext(in document: PDFDocument) -> Bool {
        guard cursor < document.pageCount else { return false }
        let index: Int
        if let source {
            guard let candidate = source.editablePages.integerGreaterThanOrEqualTo(cursor) else {
                cursor = document.pageCount
                return false
            }
            index = candidate
        } else { index = cursor }
        cursor = index + 1
        if let page = document.page(at: index) { update(page) }
        return true
    }

    func members(of item: PDFAnnotation, in document: PDFDocument) -> [PDFAnnotation] {
        guard let key = item.userName, key.hasPrefix("NovaPDF.group.") else { return [item] }
        if !completeGroups.contains(key) {
            if let source {
                for index in source.groups[key] ?? IndexSet() {
                    if let page = document.page(at: index) { update(page) }
                }
                completeGroups.insert(key)
            } else { while scanNext(in: document) {} }
        }
        return Array(groups[key] ?? [item])
    }

    func willReorder(in document: PDFDocument, lease: SnapshotLease?) {
        if originalOrder, source == nil, let lease, !document.isEncrypted {
            source = SourceAnnotationIndex.read(lease)
        }
        if let source {
            for index in source.folioPages {
                if let page = document.page(at: index) { update(page) }
            }
            return
        }
        // Discover legacy page counters once. Later moves and undo reuse the index.
        while scanNext(in: document) {}
    }

    func didReorder(from before: [PDFPage], to after: [PDFPage]) {
        let oldSource = source
        discardSourceIndex()
        let remaining = Set(after)
        for page in before where !remaining.contains(page) {
            removeMemberships(of: page)
            folios[page] = nil
            sectionsByPage[page] = nil
        }
        sections = after.compactMap { sectionsByPage[$0] }
        let previous = Set(before)
        for page in after where !previous.contains(page) { update(page) }
        if let oldSource {
            let newIndex = Dictionary(uniqueKeysWithValues: after.enumerated().map { ($1, $0) })
            func remap(_ indices: IndexSet) -> IndexSet {
                IndexSet(indices.compactMap { before.indices.contains($0) ? newIndex[before[$0]] : nil })
            }
            var moved = SourceAnnotationIndex()
            moved.editablePages = remap(oldSource.editablePages)
            moved.folioPages = remap(oldSource.folioPages)
            moved.groups = oldSource.groups.mapValues(remap)
            source = moved
            cursor = 0
        } else { cursor = after.count }
    }
}
