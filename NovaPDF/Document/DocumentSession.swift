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
    @ObservationIgnored var lastProtectedRects = [CGRect]()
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
    @ObservationIgnored var workspaceStore = WorkspaceStore.shared
    @ObservationIgnored private var fingerprintTask: Task<DocumentFingerprint?, Never>?
    @ObservationIgnored private var baselinePrivacyTask: Task<Bool, Never>?
    // Every saved generation can be indexed, even after an earlier redaction.
    // Drain this ledger whenever protection expands, including versions since
    // the last mark that are no longer the active lease.
    @ObservationIgnored private var fingerprintsToQuarantine = [Task<DocumentFingerprint?, Never>]()
    @ObservationIgnored private var previousFingerprintTask: Task<DocumentFingerprint?, Never>?
    @ObservationIgnored private var carriedPages = [Int: Int]()
    /// Once any redaction has been created, prior history can contain its old wording.
    private(set) var sensitiveEdits = false
    /// Synchronize the live model conversation with changes to protected geometry.
    @ObservationIgnored var onProtectionChanged: (() -> Void)?

    private func preparePersistence(for lease: SnapshotLease?) {
        guard let lease, !document.isEncrypted else {
            fingerprintTask = nil
            baselinePrivacyTask = nil
            return
        }
        let fingerprint = Task.detached(priority: .utility) { try? DocumentFingerprint.file(lease.url) }
        fingerprintTask = fingerprint
        fingerprintsToQuarantine.append(fingerprint)
        baselinePrivacyTask = nil
    }

    func persistentDocument() async -> DocumentFingerprint? {
        guard !document.isEncrypted, let lease, let fingerprintTask else { return nil }
        let fingerprint = await fingerprintTask.value
        return self.lease === lease ? fingerprint : nil
    }

    func chatDocument() async -> DocumentFingerprint? {
        guard !sensitiveEdits, !document.isEncrypted, let lease else { return nil }
        let scan = baselinePrivacyTask ?? Task.detached(priority: .utility) {
            // A parse failure is not permission to persist a conversation.
            SourceAnnotationIndex.read(lease)?.hasRedactions == false
        }
        baselinePrivacyTask = scan
        guard await scan.value, !sensitiveEdits, self.lease === lease else { return nil }
        let fingerprint = await persistentDocument()
        return !sensitiveEdits && self.lease === lease ? fingerprint : nil
    }

    func persistentPage(at index: Int) -> Bool {
        guard lease != nil, !document.isEncrypted else { return false }
        guard let slot = slots[index] else { return originalOrder }
        return slot.sourceIndex == index && slot.revision == slot.baselineRevision
    }

    func cachedPredecessor(at index: Int) async -> (DocumentFingerprint, Int)? {
        guard let lease, let previousFingerprintTask, let oldPage = carriedPages[index],
              let fingerprint = await previousFingerprintTask.value, self.lease === lease else { return nil }
        return (fingerprint, oldPage + 1)
    }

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
        preparePersistence(for: lease)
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
        var newlyProtected = false
        for page in pages {
            let record = record(for: page)
            let rects = page.annotations.filter(\.isRedaction).map(\.bounds)
            if rects.contains(where: { !record.lastProtectedRects.contains($0) }) { newlyProtected = true }
            record.lastProtectedRects = rects
        }
        if newlyProtected {
            sensitiveEdits = true
            // In-memory revision checks already invalidate the live page; purge older
            // persisted text and display history from before the redaction existed.
            let snapshots = fingerprintsToQuarantine
            fingerprintsToQuarantine.removeAll()
            if !snapshots.isEmpty {
                Task { [workspaceStore, snapshots] in
                    var quarantined = Set<DocumentFingerprint>()
                    for snapshot in snapshots.reversed() {
                        if let prior = await snapshot.value, quarantined.insert(prior).inserted {
                            try? await workspaceStore.quarantine(prior)
                        }
                    }
                }
            }
        }
        if newlyProtected { onProtectionChanged?() }
        for page in pages {
            record(for: page).revision += 1
            annotations.update(page)
        }
    }

    func rotateSnapshot(_ snapshot: SnapshotLease) {
        previousFingerprintTask = sensitiveEdits ? nil : fingerprintTask
        carriedPages.removeAll(keepingCapacity: true)
        if previousFingerprintTask != nil {
            for index in 0..<document.pageCount {
                if let record = slots[index] {
                    if record.revision == record.baselineRevision, let source = record.sourceIndex { carriedPages[index] = source }
                } else if originalOrder { carriedPages[index] = index }
            }
        }
        preparePersistence(for: snapshot)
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
