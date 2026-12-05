import PDFKit

enum PageSource: Sendable {
    case file(SnapshotLease, Int)
    case memory(Data)
}

/// A worker never shares its PDFKit document with the window or another worker.
actor PageWorker {
    private var openLease: SnapshotLease?
    private var document: PDFDocument?

    private func page(_ source: PageSource) -> (PDFDocument, Int)? {
        switch source {
        case let .file(lease, index):
            if openLease !== lease {
                document = PDFDocument(url: lease.url)
                openLease = lease
            }
            return document.map { ($0, index) }
        case let .memory(data):
            return PDFDocument(data: data).map { ($0, 0) }
        }
    }

    func thumbnail(_ source: PageSource) -> CGImage? {
        guard !Task.isCancelled, let (doc, index) = page(source), let page = doc.page(at: index) else { return nil }
        return autoreleasepool {
            let interval = documentSignposts.beginInterval("Render thumbnail")
            defer { documentSignposts.endInterval("Render thumbnail", interval) }
            let image = page.thumbnail(of: NSSize(width: 224, height: 276), for: .cropBox)
            return image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
    }

    func search(_ needle: String, in source: PageSource) -> [NSRange] {
        guard !Task.isCancelled, let (doc, index) = page(source), let page = doc.page(at: index) else { return [] }
        return PDFController.ranges(of: needle, in: page.string ?? "")
    }
}

@MainActor final class ThumbnailPool {
    private let workers = [PageWorker(), PageWorker()]
    private let cache = NSCache<NSString, NSImage>()

    init() { cache.totalCostLimit = 64 * 1024 * 1024 }

    func image(for page: PDFPage, session: DocumentSession) async -> NSImage? {
        let record = session.record(for: page)
        let revision = record.revision
        let key = "\(record.id)-\(revision)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard !Task.isCancelled, let source = session.source(for: page) else { return nil }
        let worker = workers[record.id.hashValue.isMultiple(of: 2) ? 0 : 1]
        guard let pixels = await worker.thumbnail(source), !Task.isCancelled,
              record.revision == revision, session.document.index(for: page) < session.document.pageCount
        else { return nil }
        let image = NSImage(cgImage: pixels, size: .zero)
        cache.setObject(image, forKey: key, cost: pixels.bytesPerRow * pixels.height)
        return image
    }
}
