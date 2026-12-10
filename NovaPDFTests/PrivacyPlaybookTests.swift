import PDFKit
import XCTest
@testable import NovaPDF

final class PrivacyPlaybookTests: XCTestCase {
    private enum TestError: Error { case modelOffline }
    private actor CapturedHints {
        var hints = [PrivacyReviewHint]()
        func store(_ value: [PrivacyReviewHint]) { hints = value }
    }

    @MainActor private func controller(_ lines: [(x: Int, y: Int, size: Int, text: String)],
                                      second: Bool = false) throws -> PDFController {
        let stream = RawLayoutFixture.textPage(lines)
        let stable = RawLayoutFixture.textPage([(55, 570, 13, "Public inventory and office opening hours.")])
        let data = RawLayoutFixture.data(streams: second ? [stream, stable] : [stream])
        let document = try XCTUnwrap(PDFDocument(data: data))
        return PDFController(document: document, name: "Local only fixture.pdf", undo: UndoManager())
    }

    func testDetectsExpectedContactIdentityPaymentAndCaseTypes() throws {
        let sample = """
        Email: privacy-fixture@example.invalid
        Telephone: +852 9123 4567
        CN mobile: +86 138 0013 8000
        HKID: A123456(3)
        National ID: 11010519491231002X
        Payment card: 4111 1111 1111 1111
        IBAN: GB82 WEST 1234 5698 7654 32
        Confidential ID: CASE-009812
        """
        let matches = try LocalPrivacyDetector().candidates(in: sample)
        XCTAssertEqual(matches.map(\.kind), [.email, .hkPhone, .mainlandMobile, .hkID, .mainlandID, .cardNumber, .iban, .caseReference])
        XCTAssertEqual(matches[0].context, .contactField)
        XCTAssertEqual(matches[4].context, .identityField)
        XCTAssertEqual(matches[6].context, .paymentField)
        XCTAssertEqual(matches[7].context, .caseField)
    }

    func testRejectsWrongChecksumsUnboundedIdentifiersAndInvoiceDigits() throws {
        let clear = """
        Invoice 20260616
        bad..mail@example.invalid
        HKID: A123456(4)
        National ID: 110105194912310021
        Payment card: 4111111111111112
        IBAN: GB81 WEST 1234 5698 7654 32
        Random identifier RANDOMTEXT39
        """
        XCTAssertTrue(try LocalPrivacyDetector().candidates(in: clear).isEmpty)
    }

    func testMalformedIBANCannotBecomeAGroupedTelephoneButKeepsIndependentPhone() throws {
        let detector = try LocalPrivacyDetector()
        XCTAssertTrue(detector.candidates(in: "GB81 WEST 1234 5698 7654 32").isEmpty)
        let text = "GB81 WEST 1234 5698 7654 32 · Call +852 9123 4567"
        let result = detector.candidates(in: text)
        XCTAssertEqual(result.map(\.kind), [.hkPhone])
        XCTAssertEqual(result.map { (text as NSString).substring(with: $0.range) }, ["+852 9123 4567"])
    }

    func testBoundedDetectorDoesNotCollectMoreThanRequestedLimit() throws {
        let text = (0..<40).map { "fixture\($0)@example.invalid" }.joined(separator: "\n")
        let matches = try LocalPrivacyDetector().candidates(in: text, limit: 9)
        XCTAssertEqual(matches.count, 9)
        XCTAssertTrue(matches.allSatisfy { $0.kind == .email })
    }

    @MainActor func testStagesWithoutOriginalValueAndExportRequiresEndingReview() async throws {
        let pdf = try controller([(55, 659, 13, "Email: alpha-privacy@example.invalid"),
                                  (55, 588, 13, "Phone: +852 9123 4567")])
        defer { pdf.closeSession() }
        let page = try pdf.page(1)
        let initial = try XCTUnwrap(page.string)
        let report = try await PrivacyPlaybook.scanAndStage(in: pdf)
        XCTAssertEqual(report.proposedCount, 2)
        XCTAssertEqual(report.targetPages, [1])
        XCTAssertTrue(report.failedPages.isEmpty)
        XCTAssertTrue(page.annotations.isEmpty)
        XCTAssertEqual(initial, page.string)
        XCTAssertFalse(pdf.undo.canUndo)
        XCTAssertFalse(report.canExport(in: pdf))
        XCTAssertFalse(report.summary.contains("alpha-privacy"))
        for hunk in pdf.stagedDiff.hunks {
            guard case let .redaction(rectangles, token) = hunk.kind else { return XCTFail("Expected staged redaction") }
            XCTAssertEqual(token, "[已脱敏]")
            XCTAssertFalse(rectangles.isEmpty)
            XCTAssertFalse(hunk.rationale?.contains("alpha-privacy") ?? false)
        }
        try pdf.stagedDiff.acceptCurrent(in: pdf)
        XCTAssertTrue(report.hasAcceptedMarkers(in: pdf))
        XCTAssertFalse(report.canExport(in: pdf))
        pdf.stagedDiff.rejectAll()
        XCTAssertTrue(report.canExport(in: pdf))
        pdf.undo.undo()
        XCTAssertFalse(report.hasAcceptedMarkers(in: pdf))
    }

    @MainActor func testAmountsAreOnlyStagedForExplicitSameKindScope() async throws {
        let pdf = try controller([(60, 630, 13, "Annual revenue amounted to HK$12,345.20.")])
        defer { pdf.closeSession() }
        let ordinary = try await PrivacyPlaybook.scanAndStage(in: pdf)
        XCTAssertEqual(ordinary.proposedCount, 0)
        let scoped = try await PrivacyPlaybook.scanAndStage(in: pdf, only: [.financialAmount])
        XCTAssertEqual(scoped.proposedCount, 1)
        XCTAssertTrue(pdf.stagedDiff.hunks.first?.rationale?.contains("金额") == true)
    }

    @MainActor func testAlreadyProtectedAndAlreadyStagedGeometryIsNotDuplicated() async throws {
        let pdf = try controller([(55, 650, 13, "Email: premarked@example.invalid"),
                                  (55, 580, 13, "Email: remaining@example.invalid")])
        defer { pdf.closeSession() }
        _ = try pdf.markRedactions(matching: "premarked@example.invalid")
        let first = try await PrivacyPlaybook.scanAndStage(in: pdf, only: [.email])
        let second = try await PrivacyPlaybook.scanAndStage(in: pdf, only: [.email])
        XCTAssertEqual(first.proposedCount, 1)
        XCTAssertEqual(second.proposedCount, 0)
        XCTAssertEqual(pdf.stagedDiff.hunks.count, 1)
        XCTAssertEqual(try pdf.page(1).annotations.filter(\.isRedaction).count, 1)
    }

    @MainActor func testMarkedVectorPageOnlyFeedsUntouchedFragmentsAndSkipsCoveredFreeText() async throws {
        let hidden = "protected-native@example.invalid"
        let visible = "visible-neighbor@example.invalid"
        let hiddenAnnotation = "covered-annotation@example.invalid"
        let pdf = try controller([(55, 650, 13, "Email: \(hidden)"),
                                  (55, 550, 13, "Email: \(visible)")])
        defer { pdf.closeSession() }
        _ = try pdf.markRedactions(matching: hidden)
        let page = try pdf.page(1)
        let existing = try XCTUnwrap(page.annotations.first { $0.isRedaction })
        let note = PDFAnnotation(bounds: existing.bounds.insetBy(dx: 1, dy: 1), forType: .freeText, withProperties: nil)
        note.contents = hiddenAnnotation
        page.addAnnotation(note)

        let crop = try PageGeometryEngine(page).crop
        let covered = [existing.bounds.insetBy(dx: -1.5, dy: -1.5)]
        // This is the actual detector input on a protected vector page. It
        // must exclude the covered underlying text before rule/filter logic.
        let fragments = try PrivacyPageScanner.eligibleVectorFragments(on: page, crop: crop, covered: covered)
        XCTAssertTrue(fragments.contains { $0.text.contains(visible) })
        XCTAssertFalse(fragments.contains { $0.text.contains(hidden) || $0.text.contains(hiddenAnnotation) })
        XCTAssertTrue(page.string?.contains(hidden) == true)

        let capture = CapturedHints()
        let report = try await PrivacyPlaybook.scanAndStage(in: pdf, reviewer: { hints in
            await capture.store(hints)
            return [:]
        })
        let hints = await capture.hints
        XCTAssertEqual(hints.map(\.kind), [.email])
        XCTAssertEqual(report.proposedCount, 1)
        let hunk = try XCTUnwrap(pdf.stagedDiff.hunks.first)
        XCTAssertLessThan(hunk.anchorRect.maxY, existing.bounds.minY)
        XCTAssertTrue(hunk.rationale?.contains("未遮蔽") == true)
    }

    @MainActor func testOptionalReviewerReceivesOnlyOpaqueMetadataAndCannotAddCandidates() async throws {
        let pdf = try controller([(55, 635, 13, "Email: no-provider-copy@example.invalid")])
        defer { pdf.closeSession() }
        let captured = CapturedHints()
        let report = try await PrivacyPlaybook.scanAndStage(in: pdf, reviewer: { hints in
            await captured.store(hints)
            return Dictionary(uniqueKeysWithValues: hints.map { ($0.id, .uncertain) } + [(UUID(), .likely)])
        })
        let hints = await captured.hints
        XCTAssertEqual(report.proposedCount, 1)
        XCTAssertTrue(report.reviewedByModel)
        let array = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(hints)) as? [[String: Any]])
        XCTAssertEqual(Set(try XCTUnwrap(array.first).keys), ["id", "kind", "context"])
        let payload = String(decoding: try JSONEncoder().encode(hints), as: UTF8.self)
        XCTAssertFalse(payload.contains("no-provider-copy"))
        XCTAssertFalse(payload.contains("Local only"))
        XCTAssertTrue(pdf.stagedDiff.hunks.first?.rationale?.contains("人工重点核对") == true)
    }

    @MainActor func testReviewerFailureFallsBackWithoutDroppingLocalProposal() async throws {
        let pdf = try controller([(55, 635, 13, "Email: offline-fixture@example.invalid")])
        defer { pdf.closeSession() }
        let report = try await PrivacyPlaybook.scanAndStage(in: pdf, reviewer: { _ in throw TestError.modelOffline })
        XCTAssertEqual(report.proposedCount, 1)
        XCTAssertFalse(report.reviewedByModel)
        XCTAssertTrue(try pdf.page(1).annotations.isEmpty)
    }

    @MainActor func testDocumentEditDuringOptionalReviewAbortsBeforeStaging() async throws {
        let pdf = try controller([(55, 635, 13, "Email: revision-fixture@example.invalid"),
                                  (55, 560, 12, "Public note")])
        defer { pdf.closeSession() }
        do {
            _ = try await PrivacyPlaybook.scanAndStage(in: pdf, reviewer: { _ in
                _ = try await MainActor.run { try pdf.markRedactions(matching: "Public note") }
                return [:]
            })
            XCTFail("Expected live revision refusal")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("已变化"))
            XCTAssertTrue(pdf.stagedDiff.hunks.isEmpty)
        }
    }

    @MainActor func testChosenPrivacyMarkersFeedVerifiedSanitizedCopyWithoutChangingSource() async throws {
        let literal = "delete-from-export@example.invalid"
        let pdf = try controller([(55, 655, 15, "Email: \(literal)")], second: true)
        defer { pdf.closeSession() }
        let report = try await PrivacyPlaybook.scanAndStage(in: pdf, pages: 1...1)
        XCTAssertEqual(report.proposedCount, 1)
        try pdf.stagedDiff.acceptAll(in: pdf)
        XCTAssertTrue(report.canExport(in: pdf))
        let original = try pdf.page(1)
        XCTAssertTrue(original.string?.contains(literal) == true)
        let destination = DocumentFixture.url()
        defer { try? FileManager.default.removeItem(at: destination) }
        let plan = RedactionPlanner.plan(for: pdf.document)
        let verification = try SanitizedPageWriter.writeSanitizedCopy(of: pdf.document, plan: plan, to: destination)
        XCTAssertTrue(verification.passed)
        let copy = try XCTUnwrap(PDFDocument(url: destination))
        XCTAssertFalse(copy.page(at: 0)?.string?.contains(literal) == true)
        XCTAssertTrue(copy.page(at: 1)?.string?.contains("Public inventory") == true)
        XCTAssertTrue(original.string?.contains(literal) == true)
    }
}
