import XCTest
import PDFKit
@testable import NovaPDF

final class WorkspaceTests: XCTestCase {
    func testNormalizedCoordinatesUseMediaBoxOrigin() throws {
        let box = CGRect(x: -100, y: 42, width: 400, height: 800)
        XCTAssertEqual(try PageGeometry.point(x: 0, y: 0, in: box), CGPoint(x: -100, y: 42))
        XCTAssertEqual(try PageGeometry.point(x: 1, y: 1, in: box), CGPoint(x: 300, y: 842))
        XCTAssertEqual(try PageGeometry.point(x: 0.25, y: 0.5, in: box), CGPoint(x: 0, y: 442))
        XCTAssertThrowsError(try PageGeometry.point(x: -0.1, y: 0.5, in: box))
        XCTAssertThrowsError(try PageGeometry.point(x: .nan, y: 0, in: box))
    }
    @MainActor func testPassageUndoRedoAndPDFRoundTrip() throws {
        let pdf = makeController()
        let page = try pdf.page(1)
        let selection = try pdf.exactSelection("纸上阅读    与编辑", on: page)
        pdf.undo.beginUndoGrouping()
        let marks = try pdf.mark(selection, type: .highlight, color: .mint, comment: "Review")
        pdf.undo.endUndoGrouping()
        XCTAssertGreaterThanOrEqual(marks.count, 2)
        pdf.undo.undo()
        XCTAssertTrue(page.annotations.isEmpty)
        pdf.undo.redo()
        let saved = try XCTUnwrap(pdf.document.dataRepresentation())
        let reread = try XCTUnwrap(PDFDocument(data: saved)?.page(at: 0))
        let highlights = reread.annotations.filter { $0.type == "Highlight" }
        XCTAssertEqual(highlights.count, marks.count)
        XCTAssertEqual(highlights.first?.contents, "Review")
        XCTAssertEqual(highlights.first?.quadrilateralPoints?.count, 4)
    }
    @MainActor func testMoveRotateDeleteAndUndo() throws {
        let pdf = makeController()
        let first = try pdf.page(1)
        pdf.undo.beginUndoGrouping()
        try pdf.organize("move", numbers: [1], destination: 3)
        try pdf.organize("rotate_ccw", numbers: [3])
        try pdf.organize("delete", numbers: [2])
        pdf.undo.endUndoGrouping()
        XCTAssertEqual(pdf.count, 2)
        XCTAssertTrue(try pdf.page(2) === first)
        XCTAssertEqual(first.rotation, 270)
        pdf.undo.undo()
        XCTAssertEqual(pdf.count, 3)
        XCTAssertEqual(first.rotation, 0)
        XCTAssertTrue(try pdf.page(1) === first)
        pdf.undo.redo()
        XCTAssertEqual(pdf.count, 2)
        XCTAssertTrue(try pdf.page(2) === first)
    }
    @MainActor func testAgentExecutesAndReplaysToolResults() async throws {
        let pdf = makeController()
        let agent = AgentSession(pdf: pdf) { _, history, _, _, update in
            if history.last?.role == "tool" {
                XCTAssertEqual(history.last?.tool_call_id, "note")
                XCTAssertEqual(history.dropLast().last?.reasoning_content, " retained\n")
                await update("Added", "")
                return .assistant("Added", thinking: "", calls: [])
            }
            return .assistant("", thinking: " retained\n", calls: [.init(id: "note", function:
                .init(name: "add_page_note", arguments: #"{"page_number":2,"x_ratio":0.5,"y_ratio":0.25,"note_text":"Check"}"#))])
        }
        agent.start("Add a note", config: try fixtureConfig())
        try await waitUntil { !agent.busy }
        XCTAssertNil(agent.notice)
        XCTAssertEqual(agent.rows.flatMap(\.actions).count, 1)
        XCTAssertEqual(agent.rows.last?.text, "Added")
        let page = try pdf.page(2)
        XCTAssertTrue(page.annotations.isEmpty)
        try pdf.stagedDiff.acceptCurrent(in: pdf)
        XCTAssertEqual(page.annotations.first { $0.type == "Text" }?.contents, "Check")
    }
    @MainActor func testStopWhileAwaitingDeletePreservesDocument() async throws {
        let pdf = makeController()
        let agent = AgentSession(pdf: pdf) { _, _, _, _, _ in
            .assistant("", thinking: "", calls: [.init(id: "del", function: .init(name: "organize_pages",
                arguments: #"{"operation":"delete","page_numbers":[2]}"#))])
        }
        agent.start("Delete page two", config: try fixtureConfig())
        try await waitUntil { agent.pendingDelete != nil }
        XCTAssertEqual(agent.pendingDelete, [2])
        agent.stop()
        try await waitUntil { !agent.busy }
        XCTAssertNil(agent.pendingDelete)
        XCTAssertEqual(pdf.count, 3)
        XCTAssertEqual(agent.notice, "已停止。")
    }
    @MainActor private func makeController() -> PDFController {
        PDFController(document: FieldGuide.make(), name: "Guide.pdf", undo: UndoManager())
    }
    @MainActor func testDocumentWindowUsesDocumentUndoManagerAndSavesEdits() throws {
        let file = WorkspaceDocument()
        let data = try XCTUnwrap(FieldGuide.make().dataRepresentation())
        try file.read(from: data, ofType: "com.adobe.pdf")
        file.makeWindowControllers()
        defer { file.close() }
        let controller = try XCTUnwrap(file.windowControllers.first as? WorkspaceWindow)
        let pdf = controller.pdf
        XCTAssertTrue(controller.window?.undoManager === pdf.undo)
        let page = try pdf.page(2)
        pdf.undo.beginUndoGrouping()
        _ = try pdf.note(on: page, at: CGPoint(x: 10, y: 12), text: "Saved", type: .text)
        pdf.undo.endUndoGrouping()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        try file.write(to: url, ofType: "com.adobe.pdf")
        let savedPage = try XCTUnwrap(PDFDocument(url: url)?.page(at: 1))
        XCTAssertTrue(savedPage.annotations.contains { $0.contents == "Saved" })
        controller.window?.undoManager?.undo()
        XCTAssertTrue(page.annotations.isEmpty)
    }
    @MainActor func testConfirmedDeleteAndReadRangeValidation() async throws {
        let pdf = makeController()
        let executor = PDFToolExecutor(pdf: pdf) { numbers in
            XCTAssertEqual(numbers, [2])
            return true
        }
        let old = try pdf.page(2)
        let delete = ToolCall(id: "delete", function: .init(name: "organize_pages", arguments: #"{"operation":"delete","page_numbers":[2]}"#))
        _ = try await executor.execute(delete)
        XCTAssertEqual(pdf.count, 3)
        try pdf.stagedDiff.acceptCurrent(in: pdf)
        XCTAssertEqual(pdf.count, 2)
        XCTAssertNil(pdf.number(of: old))
        pdf.undo.undo()
        XCTAssertTrue(try pdf.page(2) === old)
        do {
            _ = try await executor.execute(.init(id: "read", function: .init(name: "read_page_text", arguments: #"{"start_page":1,"end_page":7}"#)))
            XCTFail("The requested range exceeds the limit.")
        } catch { XCTAssertTrue(error.localizedDescription.contains("五")) }
    }
    @MainActor func testAgentResetAndCrossTurnReasoningPruning() async throws {
        let pdf = makeController()
        let agent = AgentSession(pdf: pdf) { config, history, thinking, tools, update in
            let turn = history.filter { $0.role == "user" }.count
            if turn == 2 {
                let oldReasoning = history.filter { $0.role == "assistant" }.compactMap(\.reasoning_content)
                XCTAssertTrue(oldReasoning.isEmpty)
                let request = try DeepSeekService.request(config: config, history: history, thinking: thinking, tools: tools)
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
                let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
                XCTAssertEqual(messages.first { $0["role"] as? String == "assistant" }?["reasoning_content"] as? String, "thought 1")
            }
            await update("OK \(turn)", "thought \(turn)")
            return .assistant("OK \(turn)", thinking: "thought \(turn)", calls: [])
        }
        agent.start("First", config: try fixtureConfig())
        try await waitUntil { !agent.busy }
        agent.start("Second", config: try fixtureConfig())
        try await waitUntil { !agent.busy }
        XCTAssertEqual(agent.rows.count, 4)
        agent.reset()
        XCTAssertTrue(agent.rows.isEmpty)
        XCTAssertNil(agent.notice)
    }
    @MainActor func testScannedPDFSearchHintsNoTextLayer() async throws {
        let source = makeController()
        let scanned = try XCTUnwrap(PDFDocument(data: PageRendering.flattened(source.document)))
        let pdf = PDFController(document: scanned, name: "扫描.pdf", undo: UndoManager())
        let executor = PDFToolExecutor(pdf: pdf) { _ in false }
        let res = try await executor.execute(.init(id: "s", function: .init(name: "search_in_pdf", arguments: #"{"query":"NovaPDF"}"#)))
        XCTAssertTrue(res.content.contains("has_text_layer"))
        XCTAssertTrue(res.content.contains("false"))
    }
    private func fixtureConfig() throws -> APIConfiguration {
        try APIConfiguration(base: "https://example.invalid", model: "fixture", key: UUID().uuidString)
    }
    @MainActor private func waitUntil(_ ready: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !ready() && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(ready())
    }
}

