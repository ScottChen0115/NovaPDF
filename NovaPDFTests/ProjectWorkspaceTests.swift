import AppKit
import PDFKit
import XCTest
@testable import NovaPDF

final class ProjectWorkspaceTests: XCTestCase {
    @MainActor private func makePDF() -> PDFController {
        PDFController(document: FieldGuide.make(), name: "Main.pdf", undo: UndoManager())
    }

    @MainActor func testLinkIsReadOnlyImmutableGenerationAndDeduplicatesURL() async throws {
        let url = DocumentFixture.url()
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentFixture.write(to: url, pages: 2)
        let initial = try Data(contentsOf: url)
        let context = ProjectContext()
        let entry = try await context.attach(url)
        let repeatEntry = try await context.attach(url)
        XCTAssertEqual(entry.id, repeatEntry.id)
        XCTAssertEqual(context.documents.count, 1)
        XCTAssertTrue(entry.allowsCopying)
        XCTAssertEqual(entry.pageCount, 2)
        XCTAssertEqual(entry.fingerprint, try DocumentFingerprint.file(entry.lease.url))
        XCTAssertNotEqual(entry.lease.url, url)
        XCTAssertEqual(try Data(contentsOf: entry.lease.url), initial)
        try Data("Externally changed".utf8).write(to: url, options: .atomic)
        XCTAssertEqual(try Data(contentsOf: entry.lease.url), initial)
        XCTAssertNil(entry.source(at: 0))
        XCTAssertNil(entry.source(at: 3))
        let second = try XCTUnwrap(entry.source(at: 2))
        guard case let .file(lease, index) = second else { return XCTFail("Expected a lazy file page source") }
        XCTAssertTrue(lease === entry.lease)
        XCTAssertEqual(index, 1)
    }

    @MainActor func testMaximumAndFallbackNavigationDoNotTouchSource() async throws {
        let context = ProjectContext()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for i in 0..<ProjectContext.maximumDocuments {
            let file = dir.appendingPathComponent("Source\(i).pdf")
            try DocumentFixture.write(to: file, pages: 2)
            _ = try await context.attach(file)
        }
        XCTAssertEqual(context.documents.count, 20)
        let excess = dir.appendingPathComponent("More.pdf")
        try DocumentFixture.write(to: excess, pages: 2)
        do {
            try await context.attach(excess)
            XCTFail("The 21st attachment must be rejected.")
        } catch { XCTAssertTrue(error.localizedDescription.contains("20")) }
        let first = try XCTUnwrap(context.documents.first)
        let second = context.documents[1]
        context.select(first.id)
        context.showInSecondary(second.id)
        XCTAssertTrue(context.navigate(to: second.id, pageNumber: 2, quote: "Page 2"))
        XCTAssertEqual(context.navigation?.pane, .secondary)
        XCTAssertEqual(context.activeDocumentID, first.id)
        XCTAssertFalse(context.navigate(to: first.id, pageNumber: 3))
        context.rememberPage(2, for: first.id)
        XCTAssertEqual(context.activePageNumber, 2)
        context.remove(first.id)
        XCTAssertNil(context.activeDocumentID)
        XCTAssertEqual(context.secondaryDocumentID, second.id)
    }

    @MainActor func testLinkedTabNeverKeepsOrEditsRootPDFViewAsItsDocument() async throws {
        let url = DocumentFixture.url()
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentFixture.write(to: url, pages: 2)
        let pdf = makePDF()
        let original = pdf.document
        let linked = try await pdf.project.attach(url)
        pdf.switchProjectTab(linked.id)
        XCTAssertFalse(pdf.canPerformPrimaryActions)
        XCTAssertTrue(pdf.document === original)
        XCTAssertTrue(pdf.primary.document === original)
        let rootPage = try pdf.page(1)
        let initialOutline = pdf.outline.map(\.title)
        XCTAssertThrowsError(try pdf.note(on: rootPage, at: CGPoint(x: 60, y: 60), text: "Must not write", type: .text))
        XCTAssertThrowsError(try pdf.organize("rotate_cw", numbers: [1]))
        XCTAssertThrowsError(try pdf.addBookmark(title: "Must not write", page: rootPage))
        XCTAssertEqual(pdf.outline.map(\.title), initialOutline)
        XCTAssertTrue(rootPage.annotations.isEmpty)
        do {
            let executor = PDFToolExecutor(pdf: pdf) { _ in false }
            _ = try await executor.execute(.init(id: "note", function: .init(name: "add_page_note",
                arguments: #"{"page_number":1,"x_ratio":0.5,"y_ratio":0.5,"note_text":"Not main"}"#)))
            XCTFail("An agent request on a linked tab must not stage a primary edit.")
        } catch { XCTAssertTrue(error.localizedDescription.contains("只读")) }
        XCTAssertTrue(pdf.stagedDiff.hunks.isEmpty)
        pdf.displayProjectSplit(linked.id)
        XCTAssertNil(pdf.project.activeDocumentID)
        XCTAssertEqual(pdf.project.secondaryDocumentID, linked.id)
        XCTAssertTrue(pdf.primary.document === original)
        let preview = LinkedPDFView()
        preview.open(linked)
        XCTAssertFalse(preview.document === original)
        XCTAssertEqual(preview.document?.pageCount, 2)
        preview.reset()
        XCTAssertNil(preview.document)
    }

    @MainActor func testTabSwitchKeepsCompletedThreadsAndFencesLateProviderUpdates() async throws {
        let url = DocumentFixture.url()
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentFixture.write(to: url, pages: 2)
        let pdf = makePDF()
        defer { pdf.closeSession() }
        let linked = try await pdf.project.attach(url)
        let paused = ProviderGate()
        defer { paused.release() }
        let agent = AgentSession(pdf: pdf) { _, history, _, tools, update in
            let turns = history.filter { $0.role == "user" }.map(\.content)
            let prompt = try XCTUnwrap(turns.last)
            if prompt == "paused root" {
                XCTAssertEqual(turns, ["first root", "paused root"])
                await paused.wait()
                await update("obsolete stream", "obsolete thought")
                await paused.markReturned()
                return .assistant("obsolete final result", thinking: "", calls: [])
            }
            if prompt.hasPrefix("linked question") {
                XCTAssertEqual(turns.count, 1)
                XCTAssertFalse(history.contains { $0.content.contains("first root") })
                XCTAssertEqual(tools?.map(\.function.name), [ToolSchema.workspaceSearch.function.name])
                XCTAssertTrue(prompt.contains(linked.displayName))
            }
            if prompt == "root follow-up" { XCTAssertEqual(turns, ["first root", "root follow-up"]) }
            await update("Completed", "")
            return .assistant("Completed", thinking: "", calls: [])
        }
        let config = try APIConfiguration(base: "https://example.invalid", model: "fixture", key: "key")
        agent.start("first root", config: config)
        try await waitUntil { !agent.busy }
        let primaryThread = agent.threadID
        let primaryRows = agent.rows.map(\.id)
        agent.start("paused root", config: config)
        try await waitUntil { paused.entered }

        pdf.switchProjectTab(linked.id)
        XCTAssertFalse(agent.busy)
        XCTAssertTrue(agent.rows.isEmpty)
        XCTAssertEqual(agent.history.map(\.role), ["system"])
        let linkedThread = agent.threadID
        XCTAssertNotEqual(primaryThread, linkedThread)
        agent.start("linked question", config: config)
        try await waitUntil { !agent.busy }
        let linkedRows = agent.rows.map(\.id)
        paused.release()
        try await waitUntil { paused.returned }
        XCTAssertEqual(agent.rows.map(\.id), linkedRows)
        XCTAssertFalse(agent.markdownTranscript().contains("obsolete"))

        pdf.switchProjectTab(nil)
        XCTAssertEqual(agent.threadID, primaryThread)
        XCTAssertEqual(agent.rows.map(\.id), primaryRows)
        XCTAssertTrue(agent.notice?.contains("已保留之前的对话") == true)
        agent.start("root follow-up", config: config)
        try await waitUntil { !agent.busy }
        XCTAssertEqual(agent.rows.map(\.text), ["first root", "Completed", "root follow-up", "Completed"])

        pdf.switchProjectTab(linked.id)
        XCTAssertEqual(agent.threadID, linkedThread)
        XCTAssertEqual(agent.rows.map(\.id), linkedRows)
        pdf.project.remove(linked.id)
        XCTAssertEqual(agent.threadID, primaryThread)
        XCTAssertEqual(agent.rows.count, 4)
        let reattached = try await pdf.project.attach(url)
        pdf.switchProjectTab(reattached.id)
        XCTAssertNotEqual(agent.threadID, linkedThread)
        XCTAssertTrue(agent.rows.isEmpty)
    }

    @MainActor func testDeletingStoredThreadDoesNotResurrectQueuedSaveAcrossTabs() async throws {
        let source = DocumentFixture.url(), linkedURL = DocumentFixture.url()
        let database = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer {
            for url in [source, linkedURL, database] { try? FileManager.default.removeItem(at: url) }
        }
        try FileManager.default.createDirectory(at: database, withIntermediateDirectories: true)
        try DocumentFixture.write(to: source, pages: 1)
        try DocumentFixture.write(to: linkedURL, pages: 2)
        let (document, lease) = try DocumentFileStore.open(source)
        let pdf = PDFController(document: document, name: "Primary.pdf", undo: UndoManager(), lease: lease)
        let store = WorkspaceStore(url: database.appendingPathComponent("chat.sqlite"))
        pdf.session.workspaceStore = store
        defer { pdf.closeSession() }
        let linked = try await pdf.project.attach(linkedURL)
        let agent = AgentSession(pdf: pdf) { _, _, _, _, update in
            await update("stored response", "")
            return .assistant("stored response", thinking: "", calls: [])
        }
        let config = try APIConfiguration(base: "https://example.invalid", model: "fixture", key: "key")
        agent.start("stored root", config: config)
        try await waitUntil { agent.storedChats.count == 1 }
        let first = try XCTUnwrap(agent.storedChats.first)
        let fingerprint = try DocumentFingerprint.file(lease.url)

        pdf.switchProjectTab(linked.id)
        agent.start("linked only", config: config)
        try await waitUntil { !agent.busy }
        let linkedRows = agent.rows.map(\.id)
        pdf.switchProjectTab(nil)
        XCTAssertEqual(agent.threadID, first.id)
        agent.start("queued update", config: config)
        try await waitUntil { !agent.busy }
        await agent.deleteHistory(first)
        XCTAssertTrue(agent.rows.isEmpty)
        XCTAssertTrue(agent.storedChats.isEmpty)
        let leftOnDisk = try await store.chats(document: fingerprint)
        XCTAssertTrue(leftOnDisk.isEmpty)
        agent.openHistory(first)
        XCTAssertTrue(agent.rows.isEmpty)
        XCTAssertEqual(agent.history.map(\.role), ["system"])
        pdf.switchProjectTab(linked.id)
        XCTAssertEqual(agent.rows.map(\.id), linkedRows)
    }

    @MainActor private func waitUntil(_ predicate: () -> Bool) async throws {
        for _ in 0..<300 where !predicate() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(predicate(), "Timed out waiting for the agent.")
    }

    @MainActor private final class ProviderGate {
        private var continuation: CheckedContinuation<Void, Never>?
        private(set) var entered = false
        private(set) var returned = false

        func wait() async {
            entered = true
            await withCheckedContinuation { continuation = $0 }
        }

        func release() {
            continuation?.resume()
            continuation = nil
        }

        func markReturned() { returned = true }
    }

    @MainActor func testLinkedQuoteCannotRevealCoveredText() throws {
        let pdf = makePDF()
        let page = try pdf.page(1)
        let visible = try pdf.exactSelection("纸上阅读", on: page)
        XCTAssertTrue(LinkedPDFView.canExpose(visible))
        let bounds = visible.bounds(for: page)
        page.addAnnotation(InkBuilder.redactionAnnotation(rect: bounds))
        XCTAssertFalse(LinkedPDFView.canExpose(visible))
    }
}
