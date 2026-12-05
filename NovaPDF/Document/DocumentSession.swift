import PDFKit
import Observation

/// A page keeps its identity through moves, deletion and undo. Original source
/// indices are immutable; newly inserted or changed pages use a single-page snapshot.
@MainActor @Observable final class PageRecord: NSObject {
    let id = UUID()
    let sourceIndex: Int?
    var revision = 0
    init(sourceIndex: Int?) { self.sourceIndex = sourceIndex }
}

@MainActor @Observable final class DocumentSession {
    let id = UUID()
    var orderRevision = 0
    let document: PDFDocument
    let lease: SnapshotLease?
    let annotations = AnnotationRegistry()
    let previews = ThumbnailPool()
    let searchWorker = PageWorker()
    private let records = NSMapTable<PDFPage, PageRecord>.weakToStrongObjects()
    private var originalOrder = true

    init(document: PDFDocument, lease: SnapshotLease?) {
        self.document = document
        self.lease = lease
    }

    func record(for page: PDFPage) -> PageRecord {
        if let record = records.object(forKey: page) { return record }
        let index = originalOrder ? document.index(for: page) : NSNotFound
        let record = PageRecord(sourceIndex: index < document.pageCount ? index : nil)
        records.setObject(record, forKey: page)
        return record
    }

    func willChangeOrder(_ pages: [PDFPage]) {
        if originalOrder {
            for page in pages { _ = record(for: page) }
            originalOrder = false
        }
    }

    func invalidate(_ pages: [PDFPage]) {
        for page in Set(pages) {
            record(for: page).revision += 1
            annotations.update(page)
        }
    }

    func source(for page: PDFPage) -> PageSource? {
        let record = record(for: page)
        if let lease, let index = record.sourceIndex, record.revision == 0, !document.isEncrypted {
            return .file(lease, index)
        }
        return page.dataRepresentation.map(PageSource.memory)
    }
}
