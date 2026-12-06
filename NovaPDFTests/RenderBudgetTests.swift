import PDFKit
import XCTest
@testable import NovaPDF

final class RenderBudgetTests: XCTestCase {
    @MainActor func testSingleEditKeeps1499PageRecordsAndUnrelatedCachedImages() async throws {
        let file = DocumentFixture.url()
        defer { try? FileManager.default.removeItem(at: file) }
        try DocumentFixture.write(to: file, pages: 1500)
        let (doc, lease) = try DocumentFileStore.open(file)
        let pdf = PDFController(document: doc, name: "1500 页", undo: UndoManager(), lease: lease)
        let session = pdf.session
        let before = try (1...pdf.count).map { session.record(for: try pdf.page($0)).id }
        let first = try pdf.page(1), edited = try pdf.page(750), last = try pdf.page(1500)
        let firstImage = await session.previews.image(for: first, session: session)
        let oldImage = await session.previews.image(for: edited, session: session)
        let lastImage = await session.previews.image(for: last, session: session)
        XCTAssertNotNil(firstImage)
        XCTAssertNotNil(oldImage)
        XCTAssertNotNil(lastImage)
        let square = pdf.rectangle(CGRect(x: 40, y: 100, width: 140, height: 120), fill: .red, stroke: .clear)
        pdf.add([(edited, square)], title: "标记本页")
        for n in 1...pdf.count {
            let record = session.record(for: try pdf.page(n))
            XCTAssertEqual(record.id, before[n - 1])
            XCTAssertEqual(record.revision, n == 750 ? 1 : 0)
        }
        let sameFirst = await session.previews.image(for: first, session: session)
        let newImage = await session.previews.image(for: edited, session: session)
        let sameLast = await session.previews.image(for: last, session: session)
        XCTAssertTrue(sameFirst === firstImage)
        XCTAssertTrue(sameLast === lastImage)
        XCTAssertNotNil(newImage)
        XCTAssertNotEqual(try XCTUnwrap(oldImage?.tiffRepresentation), try XCTUnwrap(newImage?.tiffRepresentation))
        XCTAssertFalse(oldImage === newImage)
        try pdf.organize("move", numbers: [1500], destination: 1)
        let moved = try pdf.page(1)
        let movedImage = await session.previews.image(for: moved, session: session)
        XCTAssertTrue(moved === last)
        XCTAssertTrue(movedImage === lastImage)
        XCTAssertEqual(session.record(for: moved).sourceIndex, 1499)
        pdf.undo.undo()
        XCTAssertTrue(try pdf.page(1500) === moved)
    }

    @MainActor func testScrollCancellationAndOverlappingThumbnailSubscribers() async throws {
        let doc = FieldGuide.make()
        let session = DocumentSession(document: doc, lease: nil)
        let page = try XCTUnwrap(doc.page(at: 0))
        let pool = session.previews
        let requests = (0..<50).map { _ in Task { await pool.image(for: page, session: session) } }
        for request in requests.dropFirst(2) { request.cancel() }
        let one = await requests[0].value
        let two = await requests[1].value
        XCTAssertNotNil(one)
        XCTAssertTrue(one === two)
        for request in requests.dropFirst(2) {
            let image = await request.value
            XCTAssertNil(image)
        }
        let other = try XCTUnwrap(doc.page(at: 1))
        let pending = Task { await pool.image(for: other, session: session) }
        await Task.yield()
        doc.removePage(at: 1)
        let stale = await pending.value
        XCTAssertNil(stale)
    }
}

extension RenderBudgetTests {
    @MainActor func testDocumentCloseCancelsQueuedPreviews() async throws {
        let doc = FieldGuide.make()
        let session = DocumentSession(document: doc, lease: nil)
        let pages = (0..<doc.pageCount).compactMap(doc.page(at:))
        let requests = pages.map { page in Task { await session.previews.image(for: page, session: session) } }
        await Task.yield()
        session.previews.close()
        for request in requests { _ = await request.value }
        let closed = await session.previews.image(for: try XCTUnwrap(pages.first), session: session)
        XCTAssertNil(closed)
    }
}

extension RenderBudgetTests {
    @MainActor func testBackgroundSearchReachesTheLastPageOf1500() async throws {
        let source = DocumentFixture.url()
        defer { try? FileManager.default.removeItem(at: source) }
        try DocumentFixture.write(to: source, pages: 1500)
        let (doc, lease) = try DocumentFileStore.open(source)
        let pdf = PDFController(document: doc, name: "全文检索", undo: UndoManager(), lease: lease)
        defer { pdf.closeSession() }
        var before = rusage(), after = rusage()
        getrusage(RUSAGE_SELF, &before)
        let start = ProcessInfo.processInfo.systemUptime
        pdf.query = "Page 1500"
        while pdf.matches.isEmpty, ProcessInfo.processInfo.systemUptime - start < 60 {
            try await Task.sleep(for: .milliseconds(15))
        }
        getrusage(RUSAGE_SELF, &after)
        XCTAssertEqual(pdf.matches.count, 2)
        XCTAssertEqual(pdf.matches.compactMap { $0.pages.first.flatMap(pdf.number(of:)) }, [1500, 1500])
        print(String(format: "NovaPDF search: %.3f s, peak RSS growth %.1f MiB", ProcessInfo.processInfo.systemUptime - start,
                     Double(after.ru_maxrss - before.ru_maxrss) / 1048576))
    }
}

extension RenderBudgetTests {
    @MainActor func testThumbnailKeepsOldFrameOnlyForSamePage() {
        let id = UUID(), image = NSImage(size: CGSize(width: 10, height: 10))
        let frame = ThumbnailFrame(id: id, pixels: image)
        XCTAssertTrue(frame.image(for: id) === image)
        XCTAssertNil(frame.image(for: UUID()))
    }
}
