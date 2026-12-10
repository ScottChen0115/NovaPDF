import XCTest
import PDFKit
@testable import NovaPDF

final class StagedDiffTests: XCTestCase {
    @MainActor private func fixture(pages: Int = 3) throws -> PDFController {
        let url = DocumentFixture.url()
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentFixture.write(to: url, pages: pages)
        let document = try XCTUnwrap(PDFDocument(data: Data(contentsOf: url)))
        return PDFController(document: document, name: "staged.pdf", undo: UndoManager())
    }

    @MainActor private func quote(_ pdf: PDFController, _ number: Int) throws -> (PDFPage, CGRect, String) {
        let page = try pdf.page(number)
        let text = "Page \(number)"
        return (page, try pdf.exactSelection(text, on: page).bounds(for: page), text)
    }

    @MainActor private func note(page: Int = 1, text: String = "Review") -> ProposedHunk {
        let box = CGRect(x: 100, y: 100, width: 22, height: 22)
        return .init(pageNumber: page, anchorRect: box, rationale: "Reason", kind: .note(point: box.origin, text: text))
    }

    @MainActor func testReplacementCardGrowsForMultilineAndWrappedText() {
        let paper = CGRect(x: 0, y: 0, width: 500, height: 700)
        let source = CGRect(x: 10, y: 300, width: 120, height: 10)
        let oneLine = StagedReplacementCard.frame(for: "Short", source: source, paper: paper, flipped: true)
        XCTAssertEqual(oneLine.height, 36)
        let eightLines = Array(repeating: "Short", count: 8).joined(separator: "\n")
        let multiline = StagedReplacementCard.frame(for: eightLines, source: source, paper: paper, flipped: true)
        XCTAssertGreaterThan(multiline.height, 90)
        XCTAssertLessThan(multiline.height, 168)
        let wrapping = String(repeating: "text ", count: 20)
        let narrow = StagedReplacementCard.frame(for: wrapping, source: source, paper: paper, flipped: true)
        let wider = StagedReplacementCard.frame(for: wrapping, source: source.insetBy(dx: -95, dy: 0),
                                                paper: paper, flipped: true)
        XCTAssertGreaterThan(narrow.height, wider.height)
    }

    @MainActor func testReplacementCardCapsAtViewportAndStaysInsidePaper() {
        let longText = String(repeating: "draft line\n", count: 100)
        for height in [CGFloat(90), 700] {
            let paper = CGRect(x: 20, y: 45, width: 260, height: height)
            for flipped in [true, false] {
                let y = flipped ? paper.maxY - 9 : paper.minY + 2
                let source = CGRect(x: paper.maxX - 8, y: y, width: 100, height: 6)
                let card = StagedReplacementCard.frame(for: longText, source: source, paper: paper, flipped: flipped)
                XCTAssertEqual(card.height, min(168, paper.height * 0.42), accuracy: 0.01)
                XCTAssertTrue(paper.contains(card))
            }
        }
    }

    @MainActor func testStageAndWriteExcludeAllUnacceptedProposals() throws {
        let pdf = try fixture()
        let (first, box, text) = try quote(pdf, 1)
        let (_, redactionBox, _) = try quote(pdf, 2)
        pdf.stagedDiff.stage([
            .init(pageNumber: 1, anchorRect: box,
                  kind: .replaceText(targetRects: [box], oldText: text, newText: "Draft replacement", paragraphBounds: nil)),
            .init(pageNumber: 1, anchorRect: box,
                  kind: .markup(rects: [box], subtype: .highlight, ink: .mint, comment: "Draft comment")),
            note(),
            .init(pageNumber: 2, anchorRect: redactionBox, kind: .redaction(rects: [redactionBox], token: "[已脱敏]"))
        ])
        XCTAssertEqual(pdf.stagedDiff.hunks.count, 4)
        XCTAssertTrue(first.annotations.isEmpty)
        XCTAssertTrue(try pdf.page(2).annotations.isEmpty)
        XCTAssertFalse(pdf.undo.canUndo)
        XCTAssertEqual(pdf.revision, 0)
        let url = DocumentFixture.url()
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertTrue(pdf.document.write(to: url))
        let written = try XCTUnwrap(PDFDocument(url: url))
        for index in 0..<written.pageCount {
            XCTAssertTrue(try XCTUnwrap(written.page(at: index)).annotations.isEmpty)
        }
    }

    @MainActor func testNavigationWrapsAndRejectAcceptOnlyAffectActiveHunk() throws {
        let pdf = try fixture()
        let records = [note(page: 1, text: "Keep"), note(page: 2, text: "Reject")]
        pdf.stagedDiff.stage(records)
        XCTAssertEqual(pdf.stagedDiff.activeHunk, records[0])
        pdf.stagedDiff.step(-1)
        XCTAssertEqual(pdf.stagedDiff.activeHunk, records[1])
        pdf.stagedDiff.rejectCurrent()
        XCTAssertTrue(try pdf.page(2).annotations.isEmpty)
        XCTAssertEqual(pdf.stagedDiff.activeHunk, records[0])
        try pdf.stagedDiff.acceptCurrent(in: pdf)
        XCTAssertTrue(try pdf.page(1).annotations.contains { $0.contents == "Keep" })
        XCTAssertTrue(pdf.stagedDiff.hunks.isEmpty)
    }

    @MainActor func testAcceptAllIsAtomicAndOneUndoRedo() throws {
        let pdf = try fixture()
        let (_, box, _) = try quote(pdf, 2)
        pdf.stagedDiff.stage([note(page: 1), .init(pageNumber: 2, anchorRect: box,
                                                 kind: .redaction(rects: [box], token: "[已脱敏]"))])
        try pdf.stagedDiff.acceptAll(in: pdf)
        XCTAssertEqual(pdf.revision, 1)
        XCTAssertTrue(try pdf.page(1).annotations.contains { $0.type == "Text" })
        XCTAssertTrue(try pdf.page(2).annotations.contains(where: \.isRedaction))
        pdf.undo.undo()
        XCTAssertFalse(pdf.undo.canUndo)
        XCTAssertTrue(try pdf.page(1).annotations.isEmpty)
        XCTAssertTrue(try pdf.page(2).annotations.isEmpty)
        pdf.undo.redo()
        XCTAssertTrue(try pdf.page(1).annotations.contains { $0.contents == "Review" })
        XCTAssertTrue(try pdf.page(2).annotations.contains(where: \.isRedaction))
    }

    @MainActor func testFailedBatchLeavesUndoAndSourceUntouched() throws {
        let pdf = try fixture()
        pdf.stagedDiff.stage([note(), note(page: 900)])
        XCTAssertThrowsError(try pdf.stagedDiff.acceptAll(in: pdf))
        XCTAssertTrue(try pdf.page(1).annotations.isEmpty)
        XCTAssertFalse(pdf.undo.canUndo)
        XCTAssertEqual(pdf.stagedDiff.hunks.count, 2)
    }

    @MainActor func testRejectStaleHunksAfterManualEdit() throws {
        let pdf = try fixture()
        pdf.stagedDiff.stage([note()])
        _ = try pdf.note(on: pdf.page(1), at: CGPoint(x: 20, y: 20), text: "Manual", type: .text)
        XCTAssertThrowsError(try pdf.stagedDiff.acceptCurrent(in: pdf))
        XCTAssertFalse(try pdf.page(1).annotations.contains { $0.contents == "Review" })
        XCTAssertTrue(try pdf.page(1).annotations.contains { $0.contents == "Manual" })
    }

    @MainActor func testReplacementCannotReadOrDuplicateRedactedText() throws {
        let pdf = try fixture()
        let (page, box, text) = try quote(pdf, 3)
        page.addAnnotation(InkBuilder.redactionAnnotation(rect: box.insetBy(dx: -1, dy: -1)))
        XCTAssertThrowsError(try pdf.proposedMarkup(pageNumber: 3, quote: text, kind: .highlight, ink: .mint, comment: nil))
        XCTAssertThrowsError(try pdf.stageInlineText(pageNumber: 3, rects: [box], oldText: text, newText: "Draft"))
    }

    @MainActor func testBulkRedactionApprovalDoesNotApplyAndDenialStagesNothing() async throws {
        let pdf = try fixture(pages: 30)
        var approvals = [PendingApproval]()
        var allow = false
        let tool = PDFToolExecutor(pdf: pdf, approval: { request in approvals.append(request); return allow })
        let call = ToolCall(id: "redact", function: .init(name: "mark_redactions", arguments: #"{"query":"Page"}"#))
        _ = try await tool.execute(call)
        XCTAssertEqual(approvals.count, 1)
        guard let approval = approvals.first, case let .markRedactions(_, count) = approval else {
            return XCTFail("Expected bulk redaction approval")
        }
        XCTAssertGreaterThan(count, 50)
        XCTAssertTrue(pdf.stagedDiff.hunks.isEmpty)
        allow = true
        _ = try await tool.execute(call)
        XCTAssertEqual(approvals.count, 2)
        XCTAssertEqual(pdf.stagedDiff.hunks.count, count)
        XCTAssertTrue(try pdf.page(1).annotations.isEmpty)
        try pdf.stagedDiff.acceptAll(in: pdf)
        XCTAssertTrue(try pdf.page(1).annotations.contains(where: \.isRedaction))
    }

    @MainActor func testMockAgentStagesBatchBeforeAnyWrite() async throws {
        let pdf = try fixture()
        let agent = AgentSession(pdf: pdf) { _, messages, _, _, update in
            if let reply = messages.last, reply.role == "tool" {
                XCTAssertTrue(reply.content.contains("尚未写入 PDF"))
                await update("已暂存。", "")
                return .assistant("已暂存。", thinking: "", calls: [])
            }
            return .assistant("", thinking: "", calls: [.init(id: "batch", function: .init(name: "propose_document_edits",
                arguments: #"{"edits":[{"kind":"highlight","page_number":1,"exact_quote":"Page 1","color":"mint","comment":"Risk"},{"kind":"redaction","page_number":2,"exact_quote":"Page 2"}]}"#))])
        }
        let config = try APIConfiguration(base: "https://example.invalid", model: "fixture", key: UUID().uuidString)
        agent.start("Review and stage changes", config: config)
        let deadline = Date().addingTimeInterval(5)
        while agent.busy && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(agent.busy)
        XCTAssertNil(agent.notice)
        XCTAssertEqual(pdf.stagedDiff.hunks.count, 2)
        XCTAssertTrue(try pdf.page(1).annotations.isEmpty)
        XCTAssertTrue(try pdf.page(2).annotations.isEmpty)
    }
}
