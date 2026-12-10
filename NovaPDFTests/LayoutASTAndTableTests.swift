import PDFKit
import XCTest
@testable import NovaPDF

final class LayoutASTAndTableTests: XCTestCase {
    private let article: [(x: Int, y: Int, size: Int, text: String)] = [
        (238, 775, 8, "Running Journal Header"),
        (56, 705, 24, "Research Methods and Comparative Analysis"),
        (55, 651, 12, "Left section: start of the argument."),
        (346, 651, 12, "Right section: interpretation of data."),
        (55, 632, 12, "Left evidence uses qualitative measures."),
        (346, 632, 12, "Right observations expand on the model."),
        (55, 613, 12, "Left conclusion connects the examples."),
        (346, 613, 12, "Right conclusion notes the limitations."),
        (301, 23, 9, "7"),
    ]
    private let financial: [(x: Int, y: Int, size: Int, text: String)] = [
        (55, 705, 19, "Quarterly Results"),
        (55, 632, 12, "Name"), (210, 632, 12, "Total"), (362, 632, 12, "Comment"),
        (55, 609, 12, "Sales"), (210, 609, 12, "1,200"), (362, 609, 12, "North | West"),
        (55, 586, 12, "Costs"), (210, 586, 12, "325"), (362, 586, 12, "Quoted \"budget\""),
    ]

    @MainActor func testRawTwoColumnPDFRestoresColumnMajorOrderAndRemovesMarginText() throws {
        let doc = try XCTUnwrap(PDFDocument(data: RawLayoutFixture.data(streams: [RawLayoutFixture.textPage(article)])))
        let page = try XCTUnwrap(doc.page(at: 0))
        let layout = try PageLayoutAnalyzer.vectorPage(page, pageNumber: 1, marginSignatures: ["top:running journal header"])
        let margin = layout.blocks.filter { $0.kind == .headerFooter }
        XCTAssertEqual(margin.map(\.text), ["Running Journal Header", "7"])
        let body = layout.blocks.filter { $0.kind != .headerFooter }
        let left = body.filter { $0.text.contains("Left") }
        let right = body.filter { $0.text.contains("Right") }
        XCTAssertFalse(left.isEmpty)
        XCTAssertFalse(right.isEmpty)
        XCTAssertTrue(left.allSatisfy { l in right.allSatisfy { l.readingOrder < $0.readingOrder } })
        XCTAssertEqual(body.first?.kind, .heading)
        XCTAssertFalse(body.contains { $0.kind == .table })
    }

    @MainActor func testRawFinancialTableRoundTripsMarkdownAndCSV() throws {
        let doc = try XCTUnwrap(PDFDocument(data: RawLayoutFixture.data(streams: [RawLayoutFixture.textPage(financial)])))
        let page = try XCTUnwrap(doc.page(at: 0))
        let layout = try PageLayoutAnalyzer.vectorPage(page, pageNumber: 2)
        let diagnostic = try PageLayoutAnalyzer.vectorLines(page).map {
            "\($0.text.debugDescription): x=\($0.bounds.minX), y=\($0.bounds.midY), w=\($0.bounds.width)"
        }.joined(separator: " ; ")
        let block = try XCTUnwrap(layout.blocks.first { $0.kind == .table }, diagnostic)
        let grid = try XCTUnwrap(block.table)
        XCTAssertEqual(grid.rowCount, 3)
        XCTAssertEqual(grid.colCount, 3)
        XCTAssertEqual(grid.cells.count, 9)
        XCTAssertEqual(grid.toMarkdown(), [
            "| Name | Total | Comment |", "| --- | --- | --- |", "| Sales | 1,200 | North \\| West |",
            "| Costs | 325 | Quoted \"budget\" |",
        ].joined(separator: "\n"))
        XCTAssertEqual(grid.toCSV(), "Name,Total,Comment\r\nSales,\"1,200\",North | West\r\nCosts,325,\"Quoted \"\"budget\"\"\"")
        XCTAssertEqual(block.pageNumber, 2)
        XCTAssertTrue(CGRect(x: 0, y: 0, width: 1, height: 1).contains(block.bounds))
    }

    func testTableSerializerEscapesEmbeddedNewlinesAndSpansKeepSlots() {
        let values = TableGrid(rowCount: 2, colCount: 2, cells: [
            .init(row: 0, col: 0, rowSpan: 1, colSpan: 2, bounds: .zero, text: "First line\r\nsecond"),
            .init(row: 1, col: 1, rowSpan: 1, colSpan: 1, bounds: .zero, text: "A\\B|C"),
        ])
        XCTAssertEqual(values.toMarkdown(), "| First line<br>second |  |\n| --- | --- |\n|  | A\\\\B\\|C |")
        XCTAssertEqual(values.toCSV(), "\"First line\r\nsecond\",\r\n,A\\B|C")
    }

    func testIndexIgnoresMarginsAndKeepsWholeTableAndItsBounds() async throws {
        let rect = CGRect(x: 0.1, y: 0.2, width: 0.4, height: 0.2)
        let rows = TableGrid(rowCount: 1, colCount: 1,
                             cells: [.init(row: 0, col: 0, rowSpan: 1, colSpan: 1, bounds: rect,
                                           text: "Profit " + String(repeating: "audited ", count: 100) + "accruals")])
        let blocks = [
            LayoutBlock(id: UUID(), pageNumber: 4, readingOrder: 0, kind: .headerFooter, bounds: .zero,
                        lineRects: [], text: "HEADERONLYTOKEN", table: nil),
            LayoutBlock(id: UUID(), pageNumber: 4, readingOrder: 1, kind: .table, bounds: rect,
                        lineRects: [rect], text: rows.toMarkdown(), table: rows),
        ]
        let index = DocumentKnowledgeIndex(semantic: false)
        let stamp = DocumentKnowledgeIndex.Stamp(order: 0, page: 0)
        try await index.store(PageLayoutAST(pageNumber: 4, blocks: blocks), stamp: stamp)
        let offLimits = try await index.search("HEADERONLYTOKEN", stamps: [4: stamp])
        XCTAssertTrue(offLimits.isEmpty)
        let hits = try await index.search("Profit accruals", stamps: [4: stamp])
        let chunk = try XCTUnwrap(hits.first?.chunk)
        XCTAssertEqual(chunk.blockKind, .table)
        XCTAssertEqual(chunk.bounds, rect)
        XCTAssertGreaterThan(chunk.text.count, 540)
        XCTAssertTrue(chunk.text.contains("accruals"))
        XCTAssertEqual(hits.count, 1)
    }

    @MainActor func testWorkerLearnsRepeatedHeaderFromNeighboringSnapshotPage() async throws {
        let url = DocumentFixture.url()
        let first = RawLayoutFixture.textPage(article)
        let second = RawLayoutFixture.textPage([(238, 775, 8, "Running Journal Header"),
                                                 (64, 648, 12, "Second page evidence.")])
        try RawLayoutFixture.data(streams: [first, second]).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let lease = try SnapshotLease(copying: url)
        let layout = try await PageWorker().layout(.file(lease, 0), on: 1)
        XCTAssertTrue(layout.blocks.contains { $0.kind == .headerFooter && $0.text == "Running Journal Header" })
        XCTAssertFalse(layout.blocks.contains { $0.kind != .headerFooter && $0.text.contains("Running Journal Header") })
    }

    func testAnalyzerSeparatesFormulasAndListItems() {
        let lines = [
            LayoutLine(text: "Discussion text.", bounds: CGRect(x: 0.1, y: 0.20, width: 0.4, height: 0.03)),
            LayoutLine(text: "∑ x = ∫ y", bounds: CGRect(x: 0.31, y: 0.29, width: 0.13, height: 0.035)),
            LayoutLine(text: "• first point", bounds: CGRect(x: 0.13, y: 0.39, width: 0.3, height: 0.03)),
        ]
        let kinds = PageLayoutAnalyzer.analyze(pageNumber: 3, lines: lines).blocks.map(\.kind)
        XCTAssertEqual(kinds, [.paragraph, .formula, .listItem])
    }
}
