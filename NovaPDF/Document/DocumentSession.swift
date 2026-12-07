import PDFKit
import Observation

/// An edit and its undo cross the same invalidation boundary. Page references
/// stay on the main actor; rendering workers receive only immutable sources.
enum DocumentDelta {
    case content(Set<PDFPage>)
    case order(before: [PDFPage], after: [PDFPage])

    var inverse: Self {
        switch self {
        case .content: self
        case let .order(before, after): .order(before: after, after: before)
        }
    }
}

/// Identity survives moves and undo. Source indices describe the last saved generation.
@MainActor @Observable final class PageRecord: NSObject {
    let id = UUID()
    var sourceIndex: Int?
    // A visible sidebar cell may still own the latest image after NSCache evicts it.
    @ObservationIgnored weak var displayedPreview: NSImage?
    @ObservationIgnored var previewRevision: Int?
    var baselineRevision = 0
    var revision = 0
    init(sourceIndex: Int?) { self.sourceIndex = sourceIndex }
}

@MainActor @Observable final class DocumentSession {
    let id = UUID()
    var orderRevision = 0
    let document: PDFDocument
    private(set) var lease: SnapshotLease?
    let annotations = AnnotationRegistry()
    let previews = ThumbnailPool()
    let knowledge = DocumentKnowledgeIndex()
    func knowledgeStamp(at index: Int) -> DocumentKnowledgeIndex.Stamp {
        .init(order: orderRevision, page: slots[index]?.revision ?? 0)
    }
    let searchWorker = PageWorker()
    private let records = NSMapTable<PDFPage, PageRecord>.weakToStrongObjects()
    @ObservationIgnored private var slots = [Int: PageRecord]()
    private var originalOrder = true

    init(document: PDFDocument, lease: SnapshotLease?) {
        self.document = document
        self.lease = lease
    }

    func record(for page: PDFPage) -> PageRecord {
        if let record = records.object(forKey: page) { return record }
        let index = document.index(for: page)
        let inDocument = index < document.pageCount
        let record = (inDocument ? slots[index] : nil) ?? PageRecord(sourceIndex: originalOrder && inDocument ? index : nil)
        if inDocument { slots[index] = record }
        records.setObject(record, forKey: page)
        return record
    }

    func prepare(_ delta: DocumentDelta) {
        guard case let .order(before, _) = delta else { return }
        if originalOrder {
            for page in before { _ = record(for: page) }
            originalOrder = false
        }
        annotations.willReorder(in: document, lease: lease)
    }

    func commit(_ delta: DocumentDelta) {
        switch delta {
        case let .content(pages):
            invalidate(pages)
        case let .order(before, after):
            slots.removeAll(keepingCapacity: true)
            for (index, page) in after.enumerated() { slots[index] = record(for: page) }
            orderRevision += 1
            annotations.didReorder(from: before, to: after)
        }
    }

    func invalidate(_ pages: Set<PDFPage>) {
        for page in pages {
            record(for: page).revision += 1
            annotations.update(page)
        }
    }

    func rotateSnapshot(_ snapshot: SnapshotLease) {
        // Removed pages can still be retained by UndoManager. They have no
        // source in this generation until restored and saved again.
        for record in records.objectEnumerator()?.allObjects as? [PageRecord] ?? [] { record.sourceIndex = nil }
        for (index, record) in slots {
            record.sourceIndex = index
            record.baselineRevision = record.revision
        }
        originalOrder = true
        lease = snapshot
        annotations.rebase()
    }

    func searchSource(at index: Int) -> PageSource? {
        guard (0..<document.pageCount).contains(index) else { return nil }
        if let lease, !document.isEncrypted, slots[index]?.revision == slots[index]?.baselineRevision,
           let original = slots[index]?.sourceIndex ?? (originalOrder ? index : nil) {
            return .file(lease, original)
        }
        return document.page(at: index).flatMap(source(for:))
    }

    func source(for page: PDFPage) -> PageSource? {
        let record = record(for: page)
        if let lease, let index = record.sourceIndex, record.revision == record.baselineRevision, !document.isEncrypted {
            return .file(lease, index)
        }
        return page.dataRepresentation.map(PageSource.memory)
    }
}
