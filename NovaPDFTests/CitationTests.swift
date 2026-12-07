import PDFKit
import XCTest
@testable import NovaPDF

final class CitationTests: XCTestCase {
    func testCitationLinksLeaveCodeUntouched() {
        let source = """
        ## Result

        [p.12]、[第12页]、[p.12 "短语"]、[P12]、`[p.12]`

        ```text
        [p.12]
        ```
        """
        let blocks = ReplyBlock.parse(source)
        let citations = blocks.flatMap { block in block.content.runs.compactMap { $0.link.flatMap(DocumentCitation.init(url:)) } }
        XCTAssertEqual(citations.map(\.page), [12, 12, 12, 12])
        XCTAssertEqual(citations[2].quote, "短语")
        let code = blocks.first { $0.style == .code("text") }
        XCTAssertEqual(code.map { String($0.content.characters).trimmingCharacters(in: .newlines) }, "[p.12]")
        XCTAssertTrue(code?.content.runs.allSatisfy { $0.link == nil } == true)
    }

    @MainActor func testCitationNavigationAndPulseUsePDFSelection() throws {
        let url = DocumentFixture.url()
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentFixture.write(to: url, pages: 2)
        let pdf = PDFController(document: try XCTUnwrap(PDFDocument(url: url)), name: "test", undo: UndoManager())
        defer { pdf.closeSession() }
        let page = try pdf.page(2)
        page.rotation = 90
        pdf.view.displayMode = .singlePage
        pdf.revealCitation(2, quote: "Column text")
        XCTAssertTrue(pdf.view.currentPage === page)
        XCTAssertTrue(pdf.view.citationPulse?.0 === page)
        XCTAssertFalse(try XCTUnwrap(pdf.view.citationPulse?.1).isEmpty)
    }
}
