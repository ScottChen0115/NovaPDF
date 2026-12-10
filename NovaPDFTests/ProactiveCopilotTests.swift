import AppKit
import PDFKit
import XCTest
@testable import NovaPDF

final class ProactiveCopilotTests: XCTestCase {
    @MainActor func testThreeDistinctHighlightsMustBeInSameChapterWithin180Seconds() {
        let state = ProactiveCopilot(isEnabled: { true })
        let start = Date(timeIntervalSince1970: 1_000)
        func mark(_ id: String, chapter: Int, seconds: TimeInterval) {
            state.recordHighlight(chapter: chapter, mark: .init(group: id, pages: [chapter]),
                                  at: start.addingTimeInterval(seconds))
        }
        mark("one", chapter: 1, seconds: 0)
        mark("one", chapter: 1, seconds: 1)
        mark("other", chapter: 2, seconds: 10)
        mark("two", chapter: 1, seconds: 120)
        XCTAssertNil(state.visible)
        mark("late", chapter: 1, seconds: 181)
        XCTAssertNil(state.visible)
        mark("three", chapter: 1, seconds: 290)
        guard case let .chapter(chapter, highlights) = state.take() else { return XCTFail("Expected chapter offer") }
        XCTAssertEqual(chapter, 1)
        XCTAssertEqual(highlights.map(\.group), ["two", "late", "three"])
        mark("four", chapter: 1, seconds: 291)
        XCTAssertNil(state.visible, "A chapter is offered at most once per session.")
    }

    @MainActor func testComparisonRequiresModifiedClausesAndSessionMuteIsSticky() {
        let state = ProactiveCopilot(isEnabled: { true })
        let first = UUID(), next = UUID()
        state.comparisonFinished(id: first, modified: 0)
        XCTAssertNil(state.visible)
        state.comparisonFinished(id: first, modified: 2)
        XCTAssertEqual(state.visible, .changes(comparisonID: first, count: 2))
        state.clearComparison(id: next)
        XCTAssertNotNil(state.visible)
        state.clearComparison(id: first)
        state.comparisonFinished(id: first, modified: 10)
        XCTAssertNil(state.visible)
        state.comparisonFinished(id: next, modified: 1)
        XCTAssertNotNil(state.visible)
        state.muteSession()
        state.didMarkSensitiveRegion(.email)
        XCTAssertTrue(state.mutedForSession)
        XCTAssertNil(state.visible)
    }

    @MainActor func testSettingsToggleClearsRecentHighlightsWithoutSending() {
        var enabled = true
        let state = ProactiveCopilot(isEnabled: { enabled })
        state.recordHighlight(chapter: 1, mark: .init(group: "1", pages: [1]))
        state.recordHighlight(chapter: 1, mark: .init(group: "2", pages: [1]))
        enabled = false
        state.settingsChanged(false)
        state.recordHighlight(chapter: 1, mark: .init(group: "3", pages: [1]))
        state.didMarkSensitiveRegion(.identity)
        XCTAssertNil(state.visible)
        enabled = true
        state.settingsChanged(true)
        state.recordHighlight(chapter: 1, mark: .init(group: "4", pages: [1]))
        XCTAssertNil(state.visible)
        XCTAssertFalse(state.mutedForSession)
    }

    @MainActor func testDetectOnlyCategoryAndUnrelatedNumbersStayQuiet() {
        XCTAssertEqual(SensitiveCategory.detect(in: "write to fixture@example.invalid"), .email)
        XCTAssertEqual(SensitiveCategory.detect(in: "Support (+852) +852 2234 5678"), .phone)
        XCTAssertEqual(SensitiveCategory.detect(in: "Reference A123456(7)"), .identity)
        XCTAssertEqual(SensitiveCategory.detect(in: "Invoice total HK$1,200.50"), .amount)
        XCTAssertNil(SensitiveCategory.detect(in: "Year 2026, page 7, version 1.3"))
    }

    @MainActor func testManualHighlightsDoNotSendUntilExplicitlyAdopted() throws {
        let pdf = try fixture()
        let page = try pdf.page(1)
        var sent = [String]()
        pdf.askAgent = { prompt in sent.append(prompt) }
        for line in ["First selected sentence", "Second selected sentence", "Third selected sentence"] {
            _ = try pdf.mark(pdf.exactSelection(line, on: page), type: .highlight, color: .mint)
        }
        XCTAssertTrue(sent.isEmpty)
        XCTAssertNotNil(pdf.copilot.visible)
        pdf.activateCopilotSuggestion()
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(sent.first?.contains("[p.1]") == true)
        XCTAssertTrue(sent.first?.contains("Second selected sentence") == true)
    }

    @MainActor func testExplicitSensitiveScanStagesButNeverSendsOrAnnotates() async throws {
        let pdf = try fixture()
        let page = try pdf.page(1)
        var sent = [String]()
        pdf.askAgent = { sent.append($0) }
        let selected = try pdf.exactSelection("first@example.invalid", on: page)
        pdf.add([(page, InkBuilder.redactionAnnotation(rect: selected.bounds(for: page)))], title: "已标记")
        let overlaysBefore = page.annotations.count
        pdf.copilot.didMarkSensitiveRegion(.email)
        XCTAssertEqual(pdf.copilot.visible, .redact(.email))
        XCTAssertTrue(pdf.stagedDiff.hunks.isEmpty)
        pdf.activateCopilotSuggestion()
        let deadline = Date().addingTimeInterval(5)
        while pdf.copilot.scanning, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(pdf.copilot.scanning)
        XCTAssertEqual(pdf.stagedDiff.hunks.count, 1)
        XCTAssertEqual(page.annotations.count, overlaysBefore)
        XCTAssertTrue(sent.isEmpty)
    }

    func testCanvasHUDResolvesExactlyOneWinnerForEveryOverlap() {
        let ordered: [CanvasHUD] = [.ocr, .export, .review, .scanning, .pendingRedactions, .agentBusy]
        for mask in 0..<(1 << ordered.count) {
            func has(_ bit: Int) -> Bool { mask & (1 << bit) != 0 }
            let winner = CanvasHUD.resolve(ocr: has(0), export: has(1), review: has(2),
                                           scanning: has(3), pendingRedactions: has(4), agentBusy: has(5))
            let index = ordered.indices.first(where: has)
            XCTAssertEqual(winner, index.map { ordered[$0] }, "mask: \(mask)")
            XCTAssertEqual(winner?.suppressesCopilot ?? false, index.map { $0 <= 2 } ?? false)
        }
    }

    @MainActor func testProgressTemporarilyHidesCanvasCopilotWithoutConsumingSuggestion() throws {
        let pdf = try fixture()
        pdf.copilot.didMarkSensitiveRegion(.email)
        XCTAssertEqual(pdf.canvasCopilotSuggestion, .redact(.email))
        pdf.ocrProgress = (1, 3)
        XCTAssertNil(pdf.canvasCopilotSuggestion)
        pdf.exportProgress = (2, 3)
        pdf.ocrProgress = nil
        XCTAssertNil(pdf.canvasCopilotSuggestion)
        XCTAssertEqual(pdf.copilot.visible, .redact(.email))
        pdf.exportProgress = nil
        XCTAssertEqual(pdf.canvasCopilotSuggestion, .redact(.email))
    }

    @MainActor private func fixture() throws -> PDFController {
        let bytes = RawLayoutFixture.data(streams: [RawLayoutFixture.textPage([
            (50, 700, 14, "First selected sentence"), (50, 650, 14, "Second selected sentence"),
            (50, 600, 14, "Third selected sentence"), (50, 550, 14, "first@example.invalid"),
            (50, 500, 14, "second@example.invalid")
        ])])
        let doc = try XCTUnwrap(PDFDocument(data: bytes))
        return PDFController(document: doc, name: "Copilot.pdf", undo: UndoManager(), copilot: ProactiveCopilot(isEnabled: { true }))
    }
}
