import AppKit
import PDFKit
import XCTest
@testable import NovaPDF

final class ParagraphReflowTests: XCTestCase {
    @MainActor private func pdfFixture() throws -> PDFController {
        let url = DocumentFixture.url()
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentFixture.write(to: url, pages: 1)
        let doc = try XCTUnwrap(PDFDocument(data: Data(contentsOf: url)))
        return PDFController(document: doc, name: "reflow.pdf", undo: UndoManager())
    }

    @MainActor private func syntheticTarget() -> ParagraphEditTarget {
        let lines = [CGRect(x: 40, y: 720, width: 205, height: 11),
                     CGRect(x: 40, y: 706, width: 180, height: 11),
                     CGRect(x: 40, y: 692, width: 160, height: 11)]
        return .init(bounds: lines.reduce(.null) { $0.union($1) }, lineRects: lines, text: "Old first line. Old second line. Old third line.")
    }

    @MainActor private func testStyle() -> TextFormat {
        .init(font: NSFont.systemFont(ofSize: 13), color: .black, height: 15)
    }

    @MainActor func testMeasuredReplacementWrapsAndKeepsParagraphWidth() throws {
        let box = CGRect(x: 0, y: 10, width: 206, height: 51)
        let text = "This is a substantially longer replacement paragraph that should naturally wrap across several lines."
        let layout = try ParagraphReflowEngine.layout(text, in: box, format: testStyle(), preferredLineHeight: 14)
        XCTAssertFalse(layout.overflow)
        XCTAssertGreaterThan(layout.lineCount, 1)
        XCTAssertEqual(layout.displayedBounds, box)
        XCTAssertLessThanOrEqual(layout.requiredHeight, box.height)
        XCTAssertGreaterThanOrEqual(layout.fontSize, 13 * 0.82 - 0.0001)
        XCTAssertLessThanOrEqual(layout.fontSize, 13)
    }

    @MainActor func testExtremeReplacementRetainsTextAndReportedOverflow() throws {
        let text = String(repeating: "The full replacement sentence is retained. ", count: 35)
        let pdf = try pdfFixture()
        let page = try pdf.page(1)
        let target = syntheticTarget()
        let (prepared, overflow) = try pdf.prepareParagraphReflow(page: page, target: target, newText: text, format: testStyle())
        XCTAssertTrue(overflow)
        XCTAssertTrue(page.annotations.isEmpty)
        let item = try XCTUnwrap(prepared.last?.1)
        XCTAssertEqual(item.bounds.minY, target.bounds.minY, accuracy: 0.0001)
        XCTAssertEqual(item.contents, text)
        XCTAssertEqual(ParagraphReflowMetadata.read(item)?.originalReplacementText, text)
        XCTAssertEqual(try XCTUnwrap(item.font).pointSize, 13 * 0.82, accuracy: 0.02)
    }

    @MainActor func testManualParagraphCommitMasksEveryLineAndReopensLatestTextAfterUndoRedo() throws {
        let pdf = try pdfFixture()
        let page = try pdf.page(1)
        let target = syntheticTarget()
        let replacement = "First revised line of prose.\nSecond revised line."
        let style = testStyle()
        pdf.inline = InlineDraft(page: page, bounds: target.bounds, text: target.text, paper: .white,
                                 existing: nil, initialFormat: style, paragraph: target)
        pdf.format = style
        try pdf.commitInline(replacement)
        let first = try XCTUnwrap(page.annotations.first { $0.type == "FreeText" })
        let masks = page.annotations.filter { $0.novaRole == "mask" }
        XCTAssertEqual(masks.count, target.lineRects.count)
        XCTAssertTrue(target.lineRects.allSatisfy { line in masks.contains { $0.bounds == line } })
        XCTAssertTrue(masks.allSatisfy { $0.userName == first.userName })
        XCTAssertEqual(first.bounds.minY, target.bounds.minY, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(pdf.reopenParagraph(first)).0.text, replacement)
        let second = "Second revision now reopens as one paragraph."
        let (draft, reopenedStyle) = try XCTUnwrap(pdf.reopenParagraph(first))
        pdf.inline = draft
        pdf.format = reopenedStyle
        try pdf.commitInline(second)
        let updated = try XCTUnwrap(page.annotations.first { $0.type == "FreeText" })
        XCTAssertEqual(try XCTUnwrap(pdf.reopenParagraph(updated)).0.text, second)
        pdf.undo.undo()
        XCTAssertEqual(try XCTUnwrap(pdf.reopenParagraph(first)).0.text, replacement)
        pdf.undo.undo()
        XCTAssertTrue(page.annotations.isEmpty)
        pdf.undo.redo()
        pdf.undo.redo()
        XCTAssertEqual(try XCTUnwrap(pdf.reopenParagraph(updated)).0.text, second)
    }

    @MainActor func testAIUsesSameReflowOnlyAfterAcceptance() throws {
        let pdf = try pdfFixture()
        let page = try pdf.page(1)
        let target = syntheticTarget()
        let text = "Accepted AI rewriting keeps the same paragraph geometry and native text."
        pdf.stagedDiff.stage([.init(pageNumber: 1, anchorRect: target.bounds,
            kind: .replaceText(targetRects: target.lineRects, oldText: target.text, newText: text, paragraphBounds: target.bounds))])
        XCTAssertTrue(page.annotations.isEmpty)
        try pdf.stagedDiff.acceptAll(in: pdf)
        let annotation = try XCTUnwrap(page.annotations.first { $0.type == "FreeText" })
        XCTAssertEqual(ParagraphReflowMetadata.read(annotation)?.originalReplacementText, text)
        XCTAssertEqual(page.annotations.filter { $0.novaRole == "mask" }.count, target.lineRects.count)
        pdf.undo.undo()
        XCTAssertTrue(page.annotations.isEmpty)
        pdf.undo.redo()
        XCTAssertTrue(page.annotations.contains { ParagraphReflowMetadata.read($0)?.originalReplacementText == text })
    }

    @MainActor func testParagraphGroupAndSourceSurvivePDFRoundTrip() throws {
        let pdf = try pdfFixture()
        let page = try pdf.page(1)
        let text = "A replacement that can be edited again after reopening the file."
        let (objects, _) = try pdf.prepareParagraphReflow(page: page, target: syntheticTarget(), newText: text, format: testStyle())
        pdf.add(objects, title: "Paragraph")
        let bytes = try XCTUnwrap(pdf.document.dataRepresentation())
        let reloaded = PDFController(document: try XCTUnwrap(PDFDocument(data: bytes)), name: pdf.name, undo: UndoManager())
        let actualPage = try reloaded.page(1)
        let item = try XCTUnwrap(actualPage.annotations.first { $0.type == "FreeText" })
        let (draft, _) = try XCTUnwrap(reloaded.reopenParagraph(item))
        XCTAssertEqual(draft.text, text)
        XCTAssertEqual(draft.paragraph?.lineRects.count, syntheticTarget().lineRects.count)
    }

    @MainActor func testResizeRestoresFittedFontWithoutMovingMasks() throws {
        let pdf = try pdfFixture()
        let page = try pdf.page(1)
        let target = syntheticTarget()
        let style = testStyle()
        let text = String(repeating: "Additional words to wrap. ", count: 8)
        let (objects, overflow) = try pdf.prepareParagraphReflow(page: page, target: target, newText: text, format: style)
        XCTAssertTrue(overflow)
        pdf.add(objects, title: "Paragraph")
        let new = try XCTUnwrap(objects.last?.1)
        let expanded = CGRect(x: 40, y: 570, width: 240, height: 160)
        new.bounds = expanded
        let (font, overflows) = try XCTUnwrap(pdf.paragraphResizeStyle(new, on: page))
        XCTAssertFalse(overflows)
        XCTAssertEqual(font.pointSize, style.size, accuracy: 0.01)
        let masks = page.annotations.filter { $0.novaRole == "mask" }
        XCTAssertEqual(masks.count, target.lineRects.count)
        XCTAssertTrue(target.lineRects.allSatisfy { line in masks.contains { $0.bounds == line } })
    }
}
