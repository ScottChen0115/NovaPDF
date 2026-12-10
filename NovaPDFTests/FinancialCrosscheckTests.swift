import PDFKit
import XCTest
@testable import NovaPDF

final class FinancialCrosscheckTests: XCTestCase {
    private func page(_ n: Int, _ data: [[String]] = [], _ prose: [String] = []) -> PageLayoutAST {
        var blocks = [LayoutBlock]()
        if let first = data.first {
            let grid = TableGrid(rowCount: data.count, colCount: first.count, cells: data.enumerated().flatMap { r, row in
                row.enumerated().map { c, s in TableCell(row: r, col: c, rowSpan: 1, colSpan: 1, bounds: .zero, text: s) }
            })
            blocks.append(.init(id: UUID(), pageNumber: n, readingOrder: 0, kind: .table, bounds: .zero, lineRects: [], text: "fixture", table: grid))
        }
        for s in prose {
            blocks.append(.init(id: UUID(), pageNumber: n, readingOrder: blocks.count, kind: .paragraph,
                                bounds: .zero, lineRects: [], text: s, table: nil))
        }
        return .init(pageNumber: n, blocks: blocks)
    }
    private func review(_ pages: [PageLayoutAST]) async -> FinancialCrosscheck.Report {
        let worker = FinancialCrosscheck.Worker(source: "Accounts.pdf")
        for p in pages { await worker.add(p) }
        return await worker.finish()
    }

    func testGroupedDecimalAndAccountingNegativeCrossFootBothAxes() async {
        let report = await review([page(4, [
            ["Metric (HKD)", "North", "South", "Total"],
            ["Sales", "1,100.10", "(100.05)", "1,000.05"],
            ["Fees", "4.20", "20.30", "24.50"],
            ["Total", "1,104.30", "(79.75)", "1,024.55"]
        ])])
        XCTAssertEqual(report.totals[.matched], 5)
        XCTAssertNil(report.totals[.discrepancy])
        XCTAssertTrue(report.markdown.contains("1024.55 HKD"))
        XCTAssertTrue(report.markdown.contains("[Accounts.pdf · p.4]"))
    }

    func testIncorrectTotalIsNotExcusedButMissingCellAndRoundingAreUnknown() async {
        let report = await review([page(1, [
            ["Category", "Amount", "Rounded", "Protected", "Currency"],
            ["Travel", "0.10", "6", "", "USD 10.50"],
            ["Meals", "0.20", "6", "7", "HKD 8.50"],
            ["Total", "0.45", "13", "7", "USD 19.00"]
        ])])
        XCTAssertEqual(report.totals[.discrepancy], 1)
        XCTAssertEqual(report.totals[.unknown], 3)
        XCTAssertNil(report.totals[.matched])
        XCTAssertTrue(report.markdown.contains("0.3"))
    }

    func testRelativeGrowthVersusPointsAndAdjacentCitation() async {
        let report = await review([page(2, [
            ["Metric", "FY 2024", "FY 2025"], ["Margin (%)", "20", "25"]
        ]), page(3, [], [
            "Margin increased by 5 percentage points from FY 2024 to FY 2025.",
            "Margin grew by 25% in FY 2025.",
            "Margin increased by 25 percentage points in FY 2025."
        ])])
        XCTAssertEqual(report.totals[.matched], 2)
        XCTAssertEqual(report.totals[.discrepancy], 1)
        XCTAssertTrue(report.findings.allSatisfy { $0.pages == [2, 3] })
        XCTAssertTrue(report.markdown.contains("5 pp"))
        XCTAssertTrue(report.markdown.contains("25 %"))
    }

    func testHeaderScaleConversionsAndChineseAmountDoNotCompareAcrossCurrencies() async {
        let report = await review([page(1, [
            ["Metric", "2025 (USD millions)"], ["收入", "1.25"], ["Fees", "0.5"]
        ], ["2025年，收入为美元125万。", "Fees totaled USD 500 thousand in 2025.",
            "Fees totaled HKD 500 thousand in 2025.", "Fees totaled USD 900 thousand in 2025."])])
        XCTAssertEqual(report.totals[.matched], 2)
        XCTAssertEqual(report.totals[.unknown], 1)
        XCTAssertEqual(report.totals[.discrepancy], 1)
        XCTAssertTrue(report.markdown.contains("1250000 USD"))
    }

    func testZeroBaseQualifiedPeriodsAndRepeatedMetricsRemainUnverified() async {
        let report = await review([page(1, [
            ["Metric", "2024", "2025"], ["Fees", "0", "5"], ["Revenue", "100", "110"], ["Revenue", "20", "28"]], [
            "Fees grew by 12% in 2025.", "Revenue increased by 10% in 2025.", "Fees was 5 in Q4 2025."
        ]), page(9, [], ["Fees was 5 in 2025."])])
        XCTAssertEqual(report.totals[.unknown], 4)
        XCTAssertNil(report.totals[.matched])
        XCTAssertNil(report.totals[.discrepancy])
        XCTAssertEqual(report.findings.last?.pages, [9])
    }

    func testNonComparableUnitsMalformedGroupingAndSubtotalsDoNotProduceFindingsOfError() async {
        let report = await review([page(8, [
            ["Metric", "Sales"], ["Apples (kg)", "10"], ["Subtotal", "10"],
            ["Other", "12,34"], ["Total", "1234"]
        ], ["Apples was 10.", "Other was 1234."])])
        XCTAssertNil(report.totals[.matched])
        XCTAssertNil(report.totals[.discrepancy])
        XCTAssertGreaterThanOrEqual(report.totals[.unknown, default: 0], 2)
    }

    @MainActor func testLiveProtectedPagesAreScannedOnlyWhenSelectedAndCannotLeak() async throws {
        let table = RawLayoutFixture.textPage([
            (50,600,11,"Item"), (220,600,11,"North"), (410,600,11,"South"),
            (50,580,11,"Fees"), (220,580,11,"1043"), (410,580,11,"10"),
            (50,560,11,"Sales"), (220,560,11,"100"), (410,560,11,"20"),
            (50,540,11,"Total"), (220,540,11,"1143"), (410,540,11,"30")
        ])
        let other = RawLayoutFixture.textPage([(50,580,11,"Only the second page was selected.")])
        let source = try XCTUnwrap(PDFDocument(data: RawLayoutFixture.data(streams: [table, other])))
        let pdf = PDFController(document: source, name: "Report.pdf", undo: UndoManager())
        defer { pdf.closeSession() }
        pdf.session.workspaceStore = WorkspaceStore(url: nil)
        let second = try await FinancialCrosscheck.run(pdf: pdf, pageRange: "2,2")
        XCTAssertEqual(second.scanned, 1)
        XCTAssertEqual(second.tables, 0)
        let before = try await FinancialCrosscheck.run(pdf: pdf, pageRange: "1")
        XCTAssertEqual(before.tables, 1)
        XCTAssertTrue(before.markdown.contains("1043"))
        _ = try pdf.markRedactions(matching: "1043")
        let after = try await FinancialCrosscheck.run(pdf: pdf, pageRange: nil)
        XCTAssertEqual(after.scanned, 2)
        XCTAssertFalse(after.markdown.contains("1043"))
        do {
            _ = try await FinancialCrosscheck.run(pdf: pdf, pageRange: "3")
            XCTFail("Invalid scope must not fall back to the entire book")
        } catch { XCTAssertFalse(error.localizedDescription.isEmpty) }
    }

    func testGroupBIsNotBillionAndUnknownUnitsDoNotBecomeScalars() async {
        let report = await review([page(1, [
            ["Metric", "A", "B", "Total"],
            ["Sales", "1", "2", "3"]
        ]), page(5, [
            ["Metric", "2025 (USD millions)"], ["Earnings", "USD 10"]
        ], ["Earnings was USD 10 million in 2025."]), page(9, [
            ["Metric", "2025 (widgets)"], ["Volume", "10"]
        ], ["Volume was 99 in 2025."]), page(13, [
            ["Metric", "2025 (SGD)"], ["Revenue", "25"]
        ], ["Revenue was SGD 25 in FY 2025.", "Revenue was CAD 25 in 2025."])])
        XCTAssertEqual(report.totals[.matched], 1)
        XCTAssertEqual(report.totals[.unknown], 4)
        XCTAssertNil(report.totals[.discrepancy])
    }

    @MainActor func testActiveLinkedPDFNeverReadsRootWithSamePageNumbers() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let root = dir.appendingPathComponent("Root.pdf"), linked = dir.appendingPathComponent("Linked.pdf")
        let grid = RawLayoutFixture.textPage([
            (50,600,11,"Item"), (220,600,11,"North"), (410,600,11,"South"),
            (50,580,11,"Fees"), (220,580,11,"45"), (410,580,11,"10"),
            (50,560,11,"Sales"), (220,560,11,"100"), (410,560,11,"20"),
            (50,540,11,"Total"), (220,540,11,"145"), (410,540,11,"30")
        ])
        try RawLayoutFixture.data(streams: [grid.replacingOccurrences(of: "Fees", with: "ROOTONLY")]).write(to: root)
        try RawLayoutFixture.data(streams: [grid]).write(to: linked)
        let (document, lease) = try DocumentFileStore.open(root)
        let pdf = PDFController(document: document, name: root.lastPathComponent, undo: UndoManager(), lease: lease)
        pdf.sourceURL = { root }
        pdf.session.workspaceStore = WorkspaceStore(url: nil)
        defer { pdf.closeSession() }
        let attachment = try await pdf.project.attach(linked)
        pdf.project.select(attachment.id)
        let result = try await FinancialCrosscheck.run(pdf: pdf, pageRange: "1")
        XCTAssertEqual(result.source, attachment.displayName)
        XCTAssertEqual(result.tables, 1)
        XCTAssertTrue(result.markdown.contains("Fees"))
        XCTAssertTrue(result.markdown.contains("[Linked.pdf · p.1]"))
        XCTAssertFalse(result.markdown.contains("ROOTONLY"))
        XCTAssertFalse(result.markdown.contains("[Root.pdf"))
        XCTAssertFalse(result.markdown.contains(dir.path))
    }
}
