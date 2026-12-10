import PDFKit
import XCTest
@testable import NovaPDF

final class TableToolTests: XCTestCase {
    private func call(_ json: String) -> ToolCall {
        .init(id: "table-extraction", function: .init(name: "extract_tables_from_pages", arguments: json))
    }

    @MainActor private func controller() throws -> PDFController {
        let table = RawLayoutFixture.textPage([
            (50, 600, 11, "Item"), (220, 600, 11, "Region"), (410, 600, 11, "Total"),
            (50, 580, 11, "Alpha, Inc."), (220, 580, 11, "Hong Kong"), (410, 580, 11, "\"12\""),
            (50, 560, 11, "Beta"), (220, 560, 11, "Singapore"), (410, 560, 11, "20"),
            (50, 540, 11, "Gamma"), (220, 540, 11, "Sydney"), (410, 540, 11, "31"),
        ])
        let second = RawLayoutFixture.textPage([(40, 580, 11, "Only this line is on page two.")])
        let pdf = PDFController(document: try XCTUnwrap(PDFDocument(data: RawLayoutFixture.data(streams: [table, second]))),
                                name: "Table fixture.pdf", undo: UndoManager())
        pdf.session.workspaceStore = WorkspaceStore(url: nil)
        return pdf
    }

    func testExtractionSchemaExposesOptionalSingleTableAndRowContinuation() throws {
        let schema = ToolSchema.tableExtraction
        XCTAssertEqual(schema.function.name, "extract_tables_from_pages")
        XCTAssertEqual(schema.function.parameters.required, [])
        let args = try schema.decode(#"{"page_range":"1","format":"csv","table_number":1,"row_offset":2}"#)
        XCTAssertEqual(args.page_range, "1")
        XCTAssertEqual(args.format, "csv")
        XCTAssertEqual(args.table_number, 1)
        XCTAssertEqual(args.row_offset, 2)
        XCTAssertThrowsError(try schema.decode(#"{"format":"xls"}"#))
    }

    func testRowSliceRetainsRealEscapingAndOffsets() {
        let grid = TableGrid(rowCount: 3, colCount: 2, cells: [
            .init(row: 0, col: 0, rowSpan: 1, colSpan: 1, bounds: .zero, text: "Header"),
            .init(row: 1, col: 0, rowSpan: 1, colSpan: 1, bounds: .zero, text: "a,b"),
            .init(row: 1, col: 1, rowSpan: 1, colSpan: 1, bounds: .zero, text: "\"quoted\""),
            .init(row: 2, col: 0, rowSpan: 1, colSpan: 1, bounds: .zero, text: "two\nlines"),
        ])
        let slice = grid.extractionSlice(from: 1, through: 3)
        XCTAssertEqual(slice.rowCount, 2)
        XCTAssertEqual(slice.toCSV(), "\"a,b\",\"\"\"quoted\"\"\"\r\n\"two\nlines\",")
        XCTAssertTrue(slice.toMarkdown().contains("two<br>lines"))
        XCTAssertEqual(grid.extractionSlice(from: 0, through: 3), grid)
    }

    func testHoverGeometryMapsVisualCropBackToRotatedNativePage() throws {
        let crop = CGRect(x: -32, y: 42, width: 500, height: 650)
        let geometry = try PageGeometryEngine(crop: crop, media: crop.insetBy(dx: -20, dy: -20), rotation: 270)
        let normalized = CGRect(x: 0.12, y: 0.22, width: 0.42, height: 0.29)
        let table = TableGrid(rowCount: 1, colCount: 1, cells: [
            .init(row: 0, col: 0, rowSpan: 1, colSpan: 1, bounds: normalized, text: "Table")
        ])
        let layout = PageLayoutAST(pageNumber: 8, blocks: [
            .init(id: UUID(), pageNumber: 8, readingOrder: 0, kind: .table, bounds: normalized,
                  lineRects: [normalized], text: "Table", table: table)
        ])
        let hover = try XCTUnwrap(HoveredTable.entries(in: layout, geometry: geometry, revision: 6).first)
        XCTAssertEqual(hover.number, 1)
        XCTAssertEqual(hover.pageNumber, 8)
        XCTAssertEqual(hover.revision, 6)
        XCTAssertTrue(hover.bounds.contains(try geometry.point(x: 0.2, y: 0.3)))
        XCTAssertFalse(hover.bounds.contains(try geometry.point(x: 0.7, y: 0.8)))
    }

    @MainActor func testExecutorReturnsCanonicalCSVAndPageScopedCitation() async throws {
        let pdf = try controller()
        defer { pdf.closeSession() }
        let executor = PDFToolExecutor(pdf: pdf, confirm: { _ in false })
        let result = try await executor.execute(call(#"{"page_range":"1","format":"csv","table_number":1}"#))
        let response = try JSONDecoder().decode(TableExtractionResponse.self, from: Data(result.content.utf8))
        XCTAssertEqual(response.format, "csv")
        XCTAssertEqual(response.scannedPages, [1])
        XCTAssertEqual(response.tables.count, 1)
        XCTAssertNil(response.incomplete)
        let table = try XCTUnwrap(response.tables.first)
        XCTAssertEqual(table.pageNumber, 1)
        XCTAssertEqual(table.citation, "[p.1]")
        XCTAssertEqual(table.columnCount, 3)
        XCTAssertEqual(table.totalRows, 4)
        XCTAssertNil(table.nextRowOffset)
        XCTAssertTrue(table.data.contains("\"Alpha, Inc.\",Hong Kong,\"\"\"12\"\"\""))
        XCTAssertEqual(result.pill.page.flatMap(pdf.number(of:)), 1)
        XCTAssertNotNil(result.pill.rect)
        XCTAssertTrue(try pdf.page(1).annotations.isEmpty)
        XCTAssertFalse(pdf.undo.canUndo)
    }

    @MainActor func testExecutorContinuesASelectedTableFromAnExactRow() async throws {
        let pdf = try controller()
        defer { pdf.closeSession() }
        let result = try await PDFToolExecutor(pdf: pdf, confirm: { _ in false }).execute(
            call(#"{"page_range":"1","format":"csv","table_number":1,"row_offset":2}"#))
        let response = try JSONDecoder().decode(TableExtractionResponse.self, from: Data(result.content.utf8))
        let table = try XCTUnwrap(response.tables.first)
        XCTAssertEqual(table.rowOffset, 2)
        XCTAssertEqual(table.data, "Beta,Singapore,20\r\nGamma,Sydney,31")
    }

    @MainActor func testExecutorNeverReturnsTextOfRedactedCell() async throws {
        let pdf = try controller()
        defer { pdf.closeSession() }
        let executor = PDFToolExecutor(pdf: pdf, confirm: { _ in false })
        let input = call(#"{"page_range":"1","format":"markdown"}"#)
        let before = try await executor.execute(input)
        if !before.content.contains("Alpha, Inc.") {
            let page = try pdf.page(1)
            let native = page.selection(for: page.bounds(for: .cropBox))?.selectionsByLine() ?? []
            let original = native.map { line in
                "\(line.string ?? "?") @ \(line.bounds(for: page)); ranges=\((0..<line.numberOfTextRanges(on: page)).map { line.range(at: $0, on: page) })"
            }.joined(separator: "\n")
            let analyzed = try PageLayoutAnalyzer.vectorLines(page).map {
                "\($0.text) @ \($0.bounds)"
            }.joined(separator: "\n")
            let layout = try await pdf.pageLayout(1)
            let blocks = layout.blocks.map { "\($0.kind.rawValue): \($0.text)" }.joined(separator: "\n")
            XCTFail("Expected extracted fixture text.\nTool: \(before.content)\nPDFKit lines:\n\(original)\nDirect vector lines:\n\(analyzed)\nTool source layout:\n\(blocks)")
        }
        _ = try pdf.markRedactions(matching: "Alpha, Inc.")
        let after = try await executor.execute(input)
        XCTAssertFalse(after.content.contains("Alpha, Inc."))
    }

    @MainActor func testToolRejectsAmbiguousTableNumberAndReportsEmptyPage() async throws {
        let pdf = try controller()
        defer { pdf.closeSession() }
        let executor = PDFToolExecutor(pdf: pdf, confirm: { _ in false })
        do {
            _ = try await executor.execute(call(#"{"page_range":"1-2","table_number":1}"#))
            XCTFail("Table selectors must name one page")
        } catch { XCTAssertTrue(error.localizedDescription.contains("唯一一页")) }
        let empty = try await executor.execute(call(#"{"page_range":"2"}"#))
        let response = try JSONDecoder().decode(TableExtractionResponse.self, from: Data(empty.content.utf8))
        XCTAssertEqual(response.scannedPages, [2])
        XCTAssertTrue(response.tables.isEmpty)
        XCTAssertNil(response.incomplete)
    }
}
