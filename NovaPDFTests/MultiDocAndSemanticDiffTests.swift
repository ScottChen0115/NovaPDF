import PDFKit
import XCTest
@testable import NovaPDF

final class MultiDocAndSemanticDiffTests: XCTestCase {
    private func paragraph(_ text: String, page: Int = 1) -> SemanticParagraph {
        .init(text: text, anchors: [.init(page: page, bounds: CGRect(x: 0.1, y: 0.2, width: 0.7, height: 0.03))],
              kind: .paragraph)
    }

    @MainActor private func read(_ document: PDFDocument) throws -> [SemanticParagraph] {
        let pages = try (0..<document.pageCount).map { index in
            try PageLayoutAnalyzer.vectorPage(XCTUnwrap(document.page(at: index)), pageNumber: index + 1)
        }
        return SemanticDocumentDiff.paragraphs(in: pages)
    }

    @MainActor func testContractPDFDetectsOneAdditionModificationAndDeletionAcrossPageDrift() throws {
        let clauseA = "Supplier invoices must identify the item and agreed delivery date."
        let clauseB = "All notices must use the current registered business address."
        let clauseC = "Late delivery incurs liquidated damages of 5 percent of the contract price."
        let changed = "Late delivery incurs liquidated damages of 7 percent of the contract price."
        let clauseD = "A confirmed payment receipt must be retained by both parties."
        let removed = "Marketing slogans are excluded from every warranty."
        let opening = "Recitals describe the infrastructure, operating territory and overall relationship."
        let old = RawLayoutFixture.data(streams: [
            RawLayoutFixture.textPage([(48, 620, 13, clauseA), (48, 506, 13, clauseB)]),
            RawLayoutFixture.textPage([(48, 645, 13, clauseC), (48, 518, 13, clauseD), (48, 384, 13, removed)]),
        ])
        let new = RawLayoutFixture.data(streams: [
            RawLayoutFixture.textPage([(48, 618, 13, opening)]),
            RawLayoutFixture.textPage([(48, 620, 13, clauseA), (48, 506, 13, clauseB)]),
            RawLayoutFixture.textPage([(48, 645, 13, changed), (48, 518, 13, clauseD)]),
        ])
        let a = try read(XCTUnwrap(PDFDocument(data: old))), b = try read(XCTUnwrap(PDFDocument(data: new)))
        let result = try SemanticDocumentDiff.compare(a, b)
        XCTAssertEqual(result.count(.added), 1)
        XCTAssertEqual(result.count(.removed), 1)
        XCTAssertEqual(result.count(.modified), 1)
        XCTAssertEqual(result.unchanged, 3)
        let edit = try XCTUnwrap(result.changes.first { $0.kind == .modified })
        XCTAssertEqual(edit.left?.anchor?.page, 2)
        XCTAssertEqual(edit.right?.anchor?.page, 3)
        XCTAssertEqual(edit.words, [.init(removed: ["5"], added: ["7"])])
        XCTAssertEqual(result.changes.first(where: { $0.kind == .added })?.right?.text, opening)
        XCTAssertEqual(result.changes.first(where: { $0.kind == .removed })?.left?.text, removed)
        let report = result.markdown(left: "Contract A.pdf", right: "Contract B.pdf")
        XCTAssertTrue(report.contains("[Contract A.pdf · p.2]"))
        XCTAssertTrue(report.contains("[Contract B.pdf · p.3]"))
        XCTAssertTrue(report.contains("新词：7"))
    }

    func testWhitespacePageReflowDoesNotCreateChanges() throws {
        let left = [paragraph("Invoice\t\t payment terms.\nNet 30 days.", page: 2),
                    paragraph("Delivery confirmation.", page: 7)]
        let right = [paragraph("Invoice payment terms. Net\n30 days.", page: 19),
                     paragraph("Delivery confirmation.", page: 20)]
        let report = try SemanticDocumentDiff.compare(left, right)
        XCTAssertTrue(report.changes.isEmpty)
        XCTAssertEqual(report.unchanged, 2)
    }

    func testInternalMatchesRemainAnchoredWhenBothEndsDifferAndTextRepeats() throws {
        let left = [paragraph("First unrelated orange."), paragraph("Shared repeat."), paragraph("Core phrase."),
                    paragraph("Shared repeat."), paragraph("Last unrelated crimson.")]
        let right = [paragraph("Remote geology strata."), paragraph("Prefix insertion."), paragraph("Shared repeat."),
                     paragraph("Core phrase."), paragraph("Shared repeat."), paragraph("Ocean tides flow.")]
        let report = try SemanticDocumentDiff.compare(left, right)
        XCTAssertEqual(report.unchanged, 3)
        XCTAssertEqual(report.count(.added), 3)
        XCTAssertEqual(report.count(.removed), 2)
        XCTAssertEqual(report.count(.modified), 0)
    }

    func testChineseContractNumericChangeProducesOnePreciseWordChange() throws {
        let a = [paragraph("若卖方逾期交货，买方可收取合同总额的10%作为违约金。", page: 1)]
        let b = [paragraph("若卖方逾期交货，买方可收取合同总额的12%作为违约金。", page: 3)]
        let result = try SemanticDocumentDiff.compare(a, b)
        XCTAssertEqual(result.count(.modified), 1)
        XCTAssertEqual(result.changes.first?.words, [.init(removed: ["10"], added: ["12"])])
    }

    func testWordOverlapBelowThresholdStaysDistinctAndBothPanesKnowNearbyAnchors() throws {
        let same = paragraph("Carry forward unchanged balance.", page: 5)
        let left = [same, paragraph("Client receipts are retained for inspection.", page: 6)]
        let right = [same, paragraph("A storm damaged ships and roads.", page: 9)]
        let changes = try SemanticDocumentDiff.compare(left, right).changes
        XCTAssertEqual(changes.map(\.kind), [.removed, .added])
        XCTAssertEqual(changes.first?.leftContext?.page, 6)
        XCTAssertEqual(changes.first?.rightContext?.page, 9)
        XCTAssertEqual(changes.last?.leftContext?.page, 6)
        XCTAssertEqual(changes.last?.rightContext?.page, 9)
    }

    func testRejoinsParagraphThatContinuesAcrossPageBoundary() throws {
        func block(_ text: String, page: Int, y: CGFloat) -> LayoutBlock {
            let box = CGRect(x: 0.1, y: y, width: 0.6, height: 0.036)
            return .init(id: UUID(), pageNumber: page, readingOrder: 0, kind: .paragraph,
                         bounds: box, lineRects: [box], text: text, table: nil)
        }
        let whole = paragraph("We record all reimbursements in audited ledgers.", page: 1)
        let split = [
            PageLayoutAST(pageNumber: 1, blocks: [block("We record all reimbursements", page: 1, y: 0.88)]),
            PageLayoutAST(pageNumber: 2, blocks: [block("in audited ledgers.", page: 2, y: 0.11)]),
        ]
        let right = SemanticDocumentDiff.paragraphs(in: split)
        XCTAssertEqual(right.map(\.text), [whole.text])
        XCTAssertEqual(right.first?.anchors.map(\.page), [1, 2])
        let report = try SemanticDocumentDiff.compare([whole], right)
        XCTAssertTrue(report.changes.isEmpty)
    }

    func testLargeMostlyIdenticalSequenceDoesNotExhaustFrontier() throws {
        let left = (0..<5_000).map { paragraph("Contract item number \($0) retains its clause.", page: $0 / 8 + 1) }
        var right = left
        right.insert(paragraph("Unrelated supplementary background."), at: 32)
        right[4_232] = paragraph("Contract item number 4231 revises its clause.")
        let result = try SemanticDocumentDiff.compare(left, right)
        XCTAssertEqual(result.unchanged, 4_999)
        XCTAssertEqual(result.count(.added), 1)
        XCTAssertEqual(result.count(.modified), 1)
    }

    func testUnrelatedHeavyInputFailsExplicitlyInsteadOfReportingNoChanges() {
        let left = (0..<350).map { paragraph("Amber receipt \($0)") }
        let right = (0..<350).map { paragraph("Violet garden \($0)") }
        XCTAssertThrowsError(try SemanticDocumentDiff.compare(left, right)) { error in
            XCTAssertTrue(error.localizedDescription.contains("分章节"))
        }
    }

    func testBoundedReportDoesNotPretendToCoverAllChanges() throws {
        let result = try SemanticDocumentDiff.compare([], [paragraph("One new condition."), paragraph("Second new condition.")])
        let text = result.markdown(left: "Original", right: "Revised", maximumChanges: 1)
        XCTAssertTrue(text.contains("仅提供前 1 处差异"))
        XCTAssertTrue(text.contains("One new condition."))
        XCTAssertFalse(text.contains("Second new condition."))
    }
}
