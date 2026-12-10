import PDFKit
import XCTest
@testable import NovaPDF

final class MultiDocContextTests: XCTestCase {
    func testMentionUsesUTF16CaretAndDoesNotParseEmail() throws {
        let text = "📄 解释 @文档 A.pdf 后一段"
        let ns = text as NSString
        let range = ns.range(of: " 后一段")
        let draft = try XCTUnwrap(MentionDraft.parse(text, at: .init(location: range.location, length: 0)))
        XCTAssertEqual(draft.query, "文档 A.pdf")
        XCTAssertEqual(ns.substring(with: draft.range), "@文档 A.pdf")
        XCTAssertEqual(draft.removing(from: text), "📄 解释  后一段")
        let email = "a@example.com"
        XCTAssertNil(MentionDraft.parse(email, at: .init(location: (email as NSString).length, length: 0)))
    }

    func testPageRangesAndUTF8BudgetNeverSplitCharacters() {
        XCTAssertEqual(MentionSuggestions.pageRange("p4-11", limit: 20), 4...11)
        XCTAssertEqual(MentionSuggestions.pageRange("P 3", limit: 4), 3...3)
        XCTAssertNil(MentionSuggestions.pageRange("p0", limit: 8))
        XCTAssertNil(MentionSuggestions.pageRange("p3-91", limit: 8))
        XCTAssertEqual(ContextGraph.prefix("📄中文", utf8Bytes: 6), "📄")
        XCTAssertEqual(ContextGraph.prefix("📄中文", utf8Bytes: 7), "📄中")
    }

    @MainActor func testNamespacedCitationURLAndMarkdownLinkPreserveDocumentAndQuote() throws {
        let citation = DocumentCitation(page: 12, quote: "关键句#1", documentName: "Doc 中.pdf")
        XCTAssertEqual(DocumentCitation(url: try XCTUnwrap(citation.url)), citation)
        var span = AttributedString("先核对 [Doc 中.pdf · p.12 \"关键句#1\"] 再看 [第3页]。")
        DocumentCitation.link(&span)
        let matches = span.runs.compactMap { $0.link.flatMap(DocumentCitation.init(url:)) }
        XCTAssertEqual(matches, [citation, .init(page: 3, quote: nil)])
    }

    func testWorkspaceRankFusionKeepsSameCoordinatesFromDifferentDocuments() {
        let id = UUID()
        let a = WorkspaceRankHit(documentID: nil, documentName: "A.pdf", pageNumber: 1, chunkIndex: 0,
                                 snippet: "Source A", citation: "[A.pdf · p.1]", score: 0.02)
        let b = WorkspaceRankHit(documentID: id, documentName: "B.pdf", pageNumber: 1, chunkIndex: 0,
                                 snippet: "Source B", citation: "[B.pdf · p.1]", score: 0.03)
        let fused = MultiDocRetriever.fuse([[a], [b]], top: 2)
        XCTAssertEqual(fused.map(\.documentName), ["B.pdf", "A.pdf"])
        XCTAssertEqual(fused.map(\.pageNumber), [1, 1])
        XCTAssertEqual(fused.first?.documentID, id)
        XCTAssertGreaterThan(fused[0].score, fused[1].score)
    }

    @MainActor func testLinkedSearchAndCitationNeverJumpToTheComparableRootPage() async throws {
        let pdf = try controller()
        defer { pdf.closeSession() }
        let link = try await attach(pdf)
        let matches = try await MultiDocRetriever.search(pdf, query: "carbon monoxide",
                                                         names: [link.displayName], top: 5)
        let hit = try XCTUnwrap(matches.first)
        XCTAssertEqual(hit.documentID, link.id)
        XCTAssertEqual(hit.pageNumber, 2)
        XCTAssertEqual(hit.citation, "[\(link.displayName) · p.2]")
        XCTAssertTrue(hit.snippet.contains("carbon monoxide"))
        XCTAssertFalse(hit.snippet.contains("/"))
        pdf.project.showInSecondary(link.id)
        pdf.revealWorkspaceCitation(.init(page: 2, quote: "carbon monoxide", documentName: link.displayName))
        XCTAssertEqual(pdf.project.navigation?.documentID, link.id)
        XCTAssertEqual(pdf.project.navigation?.pageNumber, 2)
        XCTAssertEqual(pdf.pageNumber, 1)
    }

    @MainActor func testLinkedDefaultScopeProhibitsHiddenRootOnThisTurn() async throws {
        let pdf = try controller()
        defer { pdf.closeSession() }
        let link = try await attach(pdf)
        pdf.project.select(link.id)
        let executor = PDFToolExecutor(pdf: pdf, workspaceScope: Set<UUID?>([link.id]), approval: { _ in false })
        let scopes = #"{"query":"sodium","document_names":["Root.pdf"]}"#
        do {
            _ = try await executor.execute(.init(id: "blocked", function: .init(name: "search_workspace_documents", arguments: scopes)))
            XCTFail("Hidden root should not enter a linked-only turn")
        } catch { XCTAssertTrue(error.localizedDescription.contains("本轮选定")) }
        let results = try await MultiDocRetriever.search(pdf, query: "sodium", names: nil, top: 3)
        XCTAssertFalse(results.contains(where: { $0.documentID == nil }))
    }

    @MainActor func testContextGraphResolvesReferencesAndFailsClosedAfterRedaction() async throws {
        let pdf = try controller()
        defer { pdf.closeSession() }
        let link = try await attach(pdf)
        let mentions = [
            WorkspaceMention(documentID: link.id, scope: .pages(2...2), title: "p2"),
            WorkspaceMention(documentID: nil, scope: .pages(1...1), title: "p1"),
        ]
        let initial = try await ContextGraph(pdf: pdf).message(mentions: mentions, activeID: nil)
        XCTAssertTrue(initial?.contains("carbon monoxide") == true)
        XCTAssertTrue(initial?.contains("sodium chloride") == true)
        _ = try pdf.markRedactions(matching: "sodium chloride")
        let verified = try await ContextGraph(pdf: pdf).message(mentions: mentions, activeID: nil)
        let encoded = try XCTUnwrap(verified)
        let context = try JSONDecoder().decode(ContextGraph.Payload.self, from: Data(encoded.utf8))
        XCTAssertEqual(context.activeDocument, "Root.pdf")
        XCTAssertFalse(context.activeIsReadOnly)
        XCTAssertTrue(context.items.contains { $0.document == link.displayName && $0.page == 2 })
        XCTAssertFalse(encoded.contains("sodium chloride"))
        XCTAssertFalse(encoded.contains(link.fileURL.path))
    }

    @MainActor private func controller() throws -> PDFController {
        let root = RawLayoutFixture.textPage([(45, 400, 14, "Root sodium chloride packet")])
        let document = try XCTUnwrap(PDFDocument(data: RawLayoutFixture.data(streams: [root])))
        let pdf = PDFController(document: document, name: "Root.pdf", undo: UndoManager())
        pdf.session.workspaceStore = WorkspaceStore(url: nil)
        return pdf
    }

    @MainActor private func attach(_ pdf: PDFController) async throws -> ProjectDocument {
        let first = RawLayoutFixture.textPage([(45, 400, 14, "Linked sample cover")])
        let second = RawLayoutFixture.textPage([(45, 400, 14, "Linked carbon monoxide reading")])
        let url = DocumentFixture.url()
        try RawLayoutFixture.data(streams: [first, second]).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return try await pdf.project.attach(url)
    }
}
