import PDFKit
import XCTest
@testable import NovaPDF

final class BatchOCRTests: XCTestCase {
    @MainActor func testScannedRangeProgressEmbeddingAndUndo() async throws {
        let url = DocumentFixture.url()
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentFixture.write(to: url, pages: 2)
        let original = try XCTUnwrap(PDFDocument(url: url))
        let scanned = try XCTUnwrap(PDFDocument(data: PageRendering.flattened(original)))
        let pdf = PDFController(document: scanned, name: "fixture", undo: UndoManager())
        let documentProgress = Progress(totalUnitCount: 2)
        let batches = try await BatchOCREngine().run(numbers: [1, 2], scansOnly: true) { number in
            try XCTUnwrap(pdf.session.searchSource(at: number - 1))
        } progress: { current, total in
            XCTAssertEqual(total, 2)
            documentProgress.completedUnitCount = Int64(current)
        }
        XCTAssertEqual(documentProgress.completedUnitCount, 2)
        XCTAssertEqual(batches.map(\.0), [1, 2])
        XCTAssertFalse(pdf.hasTextLayer)
        try pdf.embedOCRTextLayer(batches.map { (try pdf.page($0.0), $0.1) })
        XCTAssertTrue(pdf.hasTextLayer)
        pdf.undo.undo()
        XCTAssertFalse(pdf.hasTextLayer)
        let pagesBeforeCancel = try (1...2).map(pdf.page)
        let revisionBeforeCancel = pdf.revision
        var cancelledAt = [Int]()
        let job = Task { @MainActor in
            try await BatchOCREngine().run(numbers: [1, 2], scansOnly: true) { number in
                try XCTUnwrap(pdf.session.searchSource(at: number - 1))
            } progress: { completed, _ in
                cancelledAt.append(completed)
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do { _ = try await job.value; XCTFail("Expected cancellation") } catch is CancellationError {}
        XCTAssertEqual(cancelledAt, [1])
        XCTAssertEqual(pdf.revision, revisionBeforeCancel)
        for (index, originalPage) in pagesBeforeCancel.enumerated() {
            XCTAssertTrue(try pdf.page(index + 1) === originalPage)
        }
    }

    @MainActor func testEditingApprovalAndUndo() async throws {
        let url = DocumentFixture.url()
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentFixture.write(to: url, pages: 6)
        let document = try XCTUnwrap(PDFDocument(url: url))
        let pdf = PDFController(document: document, name: "fixture", undo: UndoManager())
        var approvals = [PendingApproval]()
        var allow = false
        let executor = PDFToolExecutor(pdf: pdf, approval: { request in approvals.append(request); return allow })
        func call(_ name: String, _ arguments: String) async throws {
            _ = try await executor.execute(.init(id: name, function: .init(name: name, arguments: arguments)))
        }
        let crop = #"{"page_range":"1-6","operation":"apply","insets":[8,0,0,0]}"#
        let initial = try pdf.page(1).bounds(for: .cropBox)
        try await call("crop_pages", crop)
        XCTAssertEqual(try pdf.page(1).bounds(for: .cropBox), initial)
        XCTAssertFalse(pdf.undo.canUndo)
        if case .cropPages(let pages, _) = approvals.last { XCTAssertEqual(pages, Array(1...6)) }
        else { XCTFail("Expected crop approval") }
        allow = true
        try await call("crop_pages", crop)
        XCTAssertEqual(try pdf.page(1).bounds(for: .cropBox), initial)
        try pdf.stagedDiff.acceptCurrent(in: pdf)
        XCTAssertEqual(try pdf.page(1).bounds(for: .cropBox).height, initial.height - 8)
        pdf.undo.undo()
        XCTAssertEqual(try pdf.page(1).bounds(for: .cropBox), initial)

        allow = false
        try await call("mark_redactions", #"{"query":"Page 2"}"#)
        XCTAssertFalse(try pdf.page(2).annotations.contains { $0.novaRole == "redaction" })
        XCTAssertEqual(approvals.last, .cropPages(pages: Array(1...6), insets: .init(top: 8, bottom: 0, left: 0, right: 0)))
        XCTAssertEqual(pdf.stagedDiff.hunks.count, 2)
        pdf.stagedDiff.rejectAll()
        allow = true
        try await call("mark_redactions", #"{"query":"Page [23]","regex":true}"#)
        XCTAssertFalse(try pdf.page(2).annotations.contains { $0.novaRole == "redaction" })
        try pdf.stagedDiff.acceptAll(in: pdf)
        XCTAssertTrue(try pdf.page(2).annotations.contains { $0.novaRole == "redaction" })
        XCTAssertTrue(try pdf.page(3).annotations.contains { $0.novaRole == "redaction" })
        pdf.undo.undo()
        XCTAssertFalse(try pdf.page(2).annotations.contains { $0.novaRole == "redaction" })

        try await call("edit_outline", #"{"operation":"add","page_number":3,"text":"Test chapter"}"#)
        XCTAssertTrue(pdf.outline.isEmpty)
        try pdf.stagedDiff.acceptCurrent(in: pdf)
        try await call("edit_outline", #"{"operation":"rename","path":[0],"text":"Renamed"}"#)
        XCTAssertEqual(pdf.outline.first?.title, "Test chapter")
        try pdf.stagedDiff.acceptCurrent(in: pdf)
        try await call("edit_outline", #"{"operation":"delete","path":[0]}"#)
        XCTAssertEqual(pdf.outline.first?.title, "Renamed")
        try pdf.stagedDiff.acceptCurrent(in: pdf)
        XCTAssertTrue(pdf.outline.isEmpty)
        pdf.undo.undo()
        XCTAssertEqual(pdf.outline.first?.title, "Renamed")
    }

    @MainActor func testBatchOCRSkipsInteractiveLinkPageWhileRecognizingPlainScanPages() async throws {
        let url = DocumentFixture.url()
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentFixture.write(to: url, pages: 2)
        let original = try XCTUnwrap(PDFDocument(url: url))
        let scanned = try XCTUnwrap(PDFDocument(data: PageRendering.flattened(original)))
        let link = PDFAnnotation(bounds: CGRect(x: 20, y: 20, width: 80, height: 20), forType: .link, withProperties: nil)
        link.url = URL(string: "https://example.com")
        try XCTUnwrap(scanned.page(at: 0)).addAnnotation(link)
        let pdf = PDFController(document: scanned, name: "interactive-scan", undo: UndoManager())
        let batches = try await BatchOCREngine().run(numbers: [1, 2], scansOnly: true) { number in
            try XCTUnwrap(pdf.session.searchSource(at: number - 1))
        } progress: { _, _ in }
        XCTAssertEqual(batches.map(\.0), [2])
        try pdf.embedOCRTextLayer(batches.map { (try pdf.page($0.0), $0.1) })
        XCTAssertTrue(try pdf.page(1).annotations.contains { $0.type == "Link" })
        XCTAssertFalse((try pdf.page(2).string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
}
