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

    func themed(_ source: PageSource, theme: PaperTheme, scale: CGFloat, force: Bool,
                clipDisplayRect: CGRect? = nil) -> ThemeFrame? {
        guard !Task.isCancelled, let (doc, index) = page(source), let page = doc.page(at: index) else { return nil }
        return autoreleasepool {
            try? PaperThemeRenderer.render(page, theme: theme, scale: scale, force: force, clipDisplayRect: clipDisplayRect)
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

    func recognize(_ source: PageSource, onlyScans: Bool = false) throws -> [OCRLine] {
        try Task.checkCancellation()
        recycleSearchReader(source)
        return try autoreleasepool {
            guard let (doc, index) = page(source), let pdfPage = doc.page(at: index) else {
                throw WorkspaceError("无法读取 OCR 页面。")
            }
            if onlyScans {
                if pdfPage.annotations.contains(where: { $0.type == "Widget" || $0.type == "Link" }) { return [] }
                if !(pdfPage.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return [] }
            }
            let bitmap = try PageRendering.sanitizedImage(pdfPage)
            let (box, transform) = try PageRendering.geometry(pdfPage)
            return try PageRendering.recognizeBitmap(bitmap, box: box, transform: transform)
        }
    }

    func visual(_ source: PageSource, crop: CGRect?) throws -> Data {
        try Task.checkCancellation()
        return try autoreleasepool {
            guard let (doc, index) = page(source), let pdfPage = doc.page(at: index) else {
                throw WorkspaceError("无法读取视觉页面。")
            }
            return try PageVision.jpeg(pdfPage, crop: crop)
        }
    }

    private var privacyDetector: LocalPrivacyDetector?

    func privacyFindings(_ source: PageSource, maximum: Int) throws -> PrivacyPageScan {
        try Task.checkCancellation()
        recycleSearchReader(source)
        return try autoreleasepool {
            guard let (doc, index) = page(source), let pdfPage = doc.page(at: index) else {
                throw WorkspaceError("无法读取隐私排查页面。")
            }
            let detector: LocalPrivacyDetector
            if let privacyDetector { detector = privacyDetector }
            else {
                detector = try LocalPrivacyDetector()
                privacyDetector = detector
            }
            return try PrivacyPageScanner.scan(pdfPage, detector: detector, maximum: maximum)
        }
    }

    func layout(_ source: PageSource, on number: Int, nearbyMarginSignatures: Set<String> = []) throws -> PageLayoutAST {
        try Task.checkCancellation()
        recycleSearchReader(source)
        return try autoreleasepool {
            guard let (doc, index) = page(source), let page = doc.page(at: index) else {
                throw WorkspaceError("无法读取页面版面。")
            }
            var margins = nearbyMarginSignatures
            if case .file = source {
                let nearby = [index - 1, index + 1]
                for neighbor in nearby where (0..<doc.pageCount).contains(neighbor) {
                    if let candidate = doc.page(at: neighbor), let lines = try? PageLayoutAnalyzer.vectorLines(candidate, marginsOnly: true) {
                        margins.formUnion(lines.compactMap(PageLayoutAnalyzer.marginSignature))
                    }
                }
            }
            var lines = try PageLayoutAnalyzer.vectorLines(page)
            if (page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                do {
                    let bitmap = try PageRendering.sanitizedImage(page)
                    let (box, transform) = try PageRendering.geometry(page)
                    let result = try PageRendering.recognizeBitmap(bitmap, box: box, transform: transform)
                    lines += try PageLayoutAnalyzer.recognizedLines(result, on: page)
                } catch is CancellationError { throw CancellationError() }
                catch {
                    // A Vision failure does not replace the available vector/annotation result.
                    try Task.checkCancellation()
                }
            }
            return PageLayoutAnalyzer.analyze(pageNumber: number, lines: lines, marginSignatures: margins)
        }
    }

    func knowledgeText(_ source: PageSource) throws -> String {
        try Task.checkCancellation()
        recycleSearchReader(source)
        return autoreleasepool {
            guard let (doc, position) = page(source), let page = doc.page(at: position) else { return "" }
            return Self.extractSanitizedText(from: page)
        }
    }

    static func extractSanitizedText(from page: PDFPage) -> String {
        let base = page.string ?? ""
        let covered = page.annotations.filter { $0.isRedaction || $0.novaRole == "mask" }
        let secretRects = covered.filter(\.isRedaction).map { $0.bounds.insetBy(dx: -1.5, dy: -1.5) }
        if !secretRects.isEmpty && base.isEmpty { return "[已脱敏]" }
        let mutable = NSMutableString(string: base)
        var spans = [(range: NSRange, placeholder: String)]()
        for item in covered {
            let placeholder = item.isRedaction ? "[已脱敏]" : ""
            guard let sel = page.selection(for: item.bounds.insetBy(dx: -1.5, dy: -1.5)) else {
                // If PDFKit cannot map a pending redaction, do not guess which
                // source glyphs are safe. Scanned content is read via burned-in OCR.
                if item.isRedaction && !base.isEmpty { return "[已脱敏]" }
                continue
            }
            let count = sel.numberOfTextRanges(on: page)
            if item.isRedaction && count == 0 && !base.isEmpty { return "[已脱敏]" }
            for i in 0..<count {
                let r = sel.range(at: i, on: page)
                if r.location != NSNotFound, r.length > 0, NSMaxRange(r) <= mutable.length {
                    spans.append((r, placeholder))
                } else if item.isRedaction { return "[已脱敏]" }
            }
        }
        // Merge overlapping covered ranges, prioritizing redaction placeholder over mask blanking.
        let sorted = spans.sorted { a, b in
            a.range.location == b.range.location ? a.range.length > b.range.length : a.range.location < b.range.location
        }
        var merged = [(range: NSRange, placeholder: String)]()
        for span in sorted {
            if let last = merged.last, span.range.location <= NSMaxRange(last.range) {
                let end = max(NSMaxRange(last.range), NSMaxRange(span.range))
                let combined = NSRange(location: last.range.location, length: end - last.range.location)
                let label = (last.placeholder.isEmpty && span.placeholder.isEmpty) ? "" : "[已脱敏]"
                merged[merged.count - 1] = (combined, label)
            } else {
                merged.append(span)
            }
        }
        for span in merged.reversed() {
            mutable.replaceCharacters(in: span.range, with: span.placeholder)
        }
        var result = mutable as String
        let replacements = page.annotations
            .filter { annotation in
                annotation.type == "FreeText" && !annotation.isRedaction && annotation.novaRole != "mask"
                    && annotation.novaRole != "watermark" && annotation.novaRole != "folio"
            }
            .filter { item in !secretRects.contains { $0.intersects(item.bounds) } }
            .compactMap { $0.contents?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !replacements.isEmpty {
            let joined = replacements.joined(separator: "\n")
            result = result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? joined : result + "\n" + joined
        }
        return result
    }

    private var filePagesSearched = 0

    func search(_ needle: String, in source: PageSource) -> [NSRange] {
        guard let expression = try? SearchOptions().expression(needle) else { return [] }
        return search(expression, in: source)
    }
    private func recycleSearchReader(_ source: PageSource) {
        if case .file = source {
            // PDFKit retains decoded page text with the document. Reopen the
            // immutable generation periodically to bound a long search's footprint.
            if filePagesSearched >= 48 {
                openLease = nil
                document = nil
                filePagesSearched = 0
            }
            filePagesSearched += 1
        }
    }

    func search(_ expression: NSRegularExpression, in source: PageSource) -> [NSRange] {
        recycleSearchReader(source)
        return autoreleasepool {
            guard !Task.isCancelled, let (doc, index) = page(source), let page = doc.page(at: index) else { return [] }
            let text = page.string ?? ""
            return expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).map(\.range).filter { $0.length > 0 }
        }
    }
}

@MainActor final class ThumbnailPool {
    private struct Key: Hashable {
        let id: UUID
        let revision: Int
        var cacheKey: NSString { "\(id)-\(revision)" as NSString }
    }

    private final class Request {
        let key: Key
        let page: PDFPage
        let session: DocumentSession
        var prefetch: Bool
        var result: NSImage?
        var waiters = [UUID: CheckedContinuation<Bool, Never>]()
        var task: Task<Void, Never>?

        init(_ key: Key, page: PDFPage, session: DocumentSession, prefetch: Bool) {
            self.key = key
            self.page = page
            self.session = session
            self.prefetch = prefetch
        }
    }

    func cachedImage(for record: PageRecord) -> NSImage? {
        guard !closed else { return nil }
        if record.previewRevision == record.revision, let displayed = record.displayedPreview { return displayed }
        return cache.object(forKey: Key(id: record.id, revision: record.revision).cacheKey)
    }

    private var freeWorkers = [PageWorker(), PageWorker()]
    private var requests = [Key: Request]()
    private var queue = [Request]()
    private let cache = NSCache<NSString, NSImage>()

    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
    private var workerLimit = 2
    private var closed = false

    init() {
        cache.totalCostLimit = 64 * 1024 * 1024
        pressure.setEventHandler { [weak self] in
            guard let self else { return }
            let normal = self.pressure.data.contains(.normal)
            self.workerLimit = normal ? 2 : 1
            self.cache.totalCostLimit = (normal ? 64 : 16) * 1024 * 1024
            if !normal { self.cache.removeAllObjects() }
            self.schedule()
        }
        pressure.resume()
    }

    func close() {
        closed = true
        pressure.cancel()
        for request in requests.values {
            request.task?.cancel()
            for waiter in request.waiters.values { waiter.resume(returning: false) }
            request.waiters.removeAll()
        }
        requests.removeAll()
        queue.removeAll()
        cache.removeAllObjects()
    }

    func image(for page: PDFPage, session: DocumentSession, prefetch: Bool = false) async -> NSImage? {
        guard !closed, !Task.isCancelled, session.document.index(for: page) < session.document.pageCount else { return nil }
        let record = session.record(for: page)
        let key = Key(id: record.id, revision: record.revision)
        if let image = cachedImage(for: record) { return image }
        let waiter = UUID()
        let request: Request
        if let existing = requests[key] {
            request = existing
            if !prefetch { request.prefetch = false }
        } else {
            let created = Request(key, page: page, session: session, prefetch: prefetch)
            requests[key] = created
            queue.append(created)
            request = created
        }
        let ready = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                request.waiters[waiter] = continuation
                schedule()
            }
        } onCancel: {
            Task { @MainActor in self.cancel(key, waiter: waiter) }
        }
        return ready ? (request.result ?? cachedImage(for: record)) : nil
    }

    private func cancel(_ key: Key, waiter: UUID) {
        guard let request = requests[key], let continuation = request.waiters.removeValue(forKey: waiter) else { return }
        continuation.resume(returning: false)
        guard request.waiters.isEmpty else { return }
        requests[key] = nil
        queue.removeAll { $0 === request }
        request.task?.cancel()
    }

    private func schedule() {
        while !queue.isEmpty, 2 - freeWorkers.count < workerLimit, let worker = freeWorkers.popLast() {
            let request = queue.remove(at: queue.firstIndex { !$0.prefetch } ?? 0)
            request.task = Task {
                var image: NSImage?
                // Capture edited pages only once a worker is free. Scrolling away
                // before a slot opens costs no PDF serialization or bitmap allocation.
                if !Task.isCancelled, isCurrent(request),
                   let source = request.session.source(for: request.page),
                   let pixels = await worker.thumbnail(source), !Task.isCancelled, isCurrent(request) {
                    let rendered = NSImage(cgImage: pixels, size: .zero)
                    let record = request.session.record(for: request.page)
                    record.previewRevision = request.key.revision
                    record.displayedPreview = rendered
                    cache.setObject(rendered, forKey: request.key.cacheKey, cost: pixels.bytesPerRow * pixels.height)
                    image = rendered
                }
                request.result = image
                if requests[request.key] === request { requests[request.key] = nil }
                for waiter in request.waiters.values { waiter.resume(returning: image != nil) }
                request.waiters.removeAll()
                request.task = nil
                freeWorkers.append(worker)
                schedule()
            }
        }
    }

    private func isCurrent(_ request: Request) -> Bool {
        let doc = request.session.document
        return doc.index(for: request.page) < doc.pageCount
            && request.session.record(for: request.page).revision == request.key.revision
    }
}

extension PageWorker {
    /// Local context for an explicitly selected annotation collection. Covered
    /// markup has no text, and a redaction is reported only as an aggregate.
    func contextAnnotations(_ source: PageSource) throws -> String {
        try Task.checkCancellation()
        recycleSearchReader(source)
        return try autoreleasepool {
            guard let (doc, index) = page(source), doc.allowsCopying, let page = doc.page(at: index) else { return "" }
            let crop = page.bounds(for: .cropBox)
            let protected = page.annotations.filter { $0.isRedaction || $0.novaRole == "mask" }
            var parts = [String]()
            let redactions = protected.filter(\.isRedaction).count
            if redactions != 0 { parts.append("[已脱敏]：\(redactions) 个待脱敏区域") }
            for item in page.annotations {
                try Task.checkCancellation()
                guard !item.isRedaction, !item.isPageDecoration, item.novaRole != "mask",
                      crop.contains(item.bounds), (item.isMarkup || ["FreeText", "Text"].contains(item.type ?? "")),
                      !protected.contains(where: {
                          $0 !== item && ($0.isRedaction || item.type != "FreeText")
                              && $0.bounds.insetBy(dx: -1.5, dy: -1.5).intersects(item.bounds)
                      }) else { continue }
                let selected: String?
                if item.isMarkup, let selection = page.selection(for: item.bounds) {
                    let rect = selection.bounds(for: page).standardized
                    selected = !rect.isEmpty && crop.contains(rect)
                        && !protected.contains(where: { $0.bounds.insetBy(dx: -1.5, dy: -1.5).intersects(rect) })
                        ? selection.string : nil
                } else { selected = nil }
                let note = item.contents ?? item.popup?.contents
                let detail = [selected, note].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                if !detail.isEmpty { parts.append(ContextGraph.prefix(detail, utf8Bytes: 850)) }
                if parts.count >= 30 { parts.append("此页其他批注因本地预算未包含。"); break }
            }
            return parts.joined(separator: "\n")
        }
    }
}
