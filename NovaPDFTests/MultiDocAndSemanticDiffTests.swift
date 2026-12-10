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

    func testPartitionedMyersReconstructsLongRevisionWithPageDrift() throws {
        var left = [SemanticParagraph](), right = [SemanticParagraph]()
        var expectedOld = [SemanticParagraph](), expectedNew = [SemanticParagraph]()
        var expectedKinds = [SemanticChangeKind]()
        for section in 0..<31 {
            if section.isMultiple(of: 3) {
                let deletion = paragraph("Amber zircon sunshine — archive \(section)", page: section + 1)
                let addition = paragraph("Violet quartz nocturne — annex \(section)", page: section + 21)
                left.append(deletion); right.append(addition)
                expectedOld.append(deletion); expectedNew.append(addition)
                expectedKinds += [.removed, .added]
            }
            for clause in 0..<10 {
                let old = paragraph("合同条款 \(section)-\(clause) · Café payable within 15 days.", page: section + 1)
                let new = paragraph("合同条款 \(section)-\(clause) · Café payable within 30 days.", page: section + 21)
                left.append(old); right.append(new)
                expectedOld.append(old); expectedNew.append(new)
                expectedKinds.append(.modified)
            }
            if section < 30 {
                left.append(paragraph("Café \(section) · 合同的通用法律条款与解释说明", page: section + 1))
                right.append(paragraph("Cafe\u{0301}   \(section) ·\n合同的通用法律条款与解释说明", page: section + 21))
                // Repeated boilerplate is still an ordinary exact match *within* each window.
                left.append(paragraph("Standard continuation of the previous chapter.", page: section + 1))
                right.append(paragraph("Standard continuation of the previous chapter.", page: section + 21))
            }
        }
        let result = try SemanticDocumentDiff.compare(left, right)
        XCTAssertEqual(result.unchanged, 60)
        XCTAssertEqual(result.count(.modified), 310)
        XCTAssertEqual(result.changes.map(\.kind), expectedKinds)
        XCTAssertEqual(result.changes.map(\.id), Array(expectedKinds.indices))
        XCTAssertEqual(result.changes.compactMap(\.left), expectedOld)
        XCTAssertEqual(result.changes.compactMap(\.right), expectedNew)
        for change in result.changes where change.kind == .modified {
            XCTAssertEqual(change.words, [.init(removed: ["15"], added: ["30"])])
            XCTAssertEqual(change.leftContext, change.left?.anchor)
            XCTAssertEqual(change.rightContext, change.right?.anchor)
        }
    }

    func testPartitionChoosesAnIncreasingSubsequenceOfCrossingAnchors() throws {
        let first = paragraph("Distinct tropical conservatory")
        let second = paragraph("Unrelated arctic navigation")
        let leftClauses = (0..<230).map { paragraph("Contract item \($0) incurs a fee of five dollars.") }
        let rightClauses = (0..<230).map { paragraph("Contract item \($0) incurs a fee of nine dollars.") }
        let left = Array(leftClauses.prefix(115)) + [first, second] + Array(leftClauses.suffix(115))
        let right = Array(rightClauses.prefix(115)) + [second, first] + Array(rightClauses.suffix(115))
        let result = try SemanticDocumentDiff.compare(left, right)
        XCTAssertEqual(result.unchanged, 1)
        XCTAssertEqual(result.count(.modified), 230)
        XCTAssertEqual(result.changes.filter { $0.kind == .removed }.compactMap(\.left), [first])
        XCTAssertEqual(result.changes.filter { $0.kind == .added }.compactMap(\.right), [first])
    }

    func testPartitionDoesNotUseRepeatedOrTooShortCommonParagraphsAsAnchors() {
        func verify(_ label: (Int) -> String, _ revisedLabel: (Int) -> String) {
            var left = [SemanticParagraph](), right = [SemanticParagraph]()
            for row in 0..<230 {
                left += [paragraph("Amber receipt \(row)"), paragraph(label(row))]
                right += [paragraph("Violet garden \(row)"), paragraph(revisedLabel(row))]
            }
            XCTAssertThrowsError(try SemanticDocumentDiff.compare(left, right)) { error in
                guard let failure = error as? SemanticDocumentDiff.Failure, case .tooDifferent = failure else {
                    return XCTFail("Expected the unanchored window to exceed the edit limit: \(error)")
                }
            }
        }
        verify({ _ in "Identical contract boilerplate" }, { _ in "Identical\ncontract boilerplate" })
        verify({ "第\($0)章简短标题" }, { "第\($0)章简短标题" })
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
