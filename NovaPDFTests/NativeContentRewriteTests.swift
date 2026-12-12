import AppKit
import PDFKit
import SwiftUI
import XCTest
@testable import NovaPDF

final class NativeContentRewriteTests: XCTestCase {
    @MainActor private func makeGradientVectorFixture() throws -> PDFDocument {
        func stream(_ body: String) -> String {
            "<< /Length \(body.utf8.count) >>\nstream\n\(body)\nendstream"
        }
        // Colored cream/blue tinted background bands + two independent vector text lines.
        let content = """
        0.88 0.93 0.98 rg 0 0 420 300 re f
        0.10 0.14 0.22 rg
        BT /F 16 Tf 32 220 Td (Alpha Contract) Tj 0 -36 Td (Keep Untouched) Tj ET
        """
        let objects = [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [4 0 R] /Count 1 >>",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 420 300] /Resources << /Font << /F 3 0 R >> >> /Contents 5 0 R >>",
            stream(content),
        ]
        var bytes = Data("%PDF-1.4\n".utf8), offsets = [Int]()
        for (i, obj) in objects.enumerated() {
            offsets.append(bytes.count)
            bytes.append(Data("\(i + 1) 0 obj\n\(obj)\nendobj\n".utf8))
        }
        let start = bytes.count
        let xref = offsets.map { String(format: "%010d 00000 n \n", $0) }.joined()
        let size = objects.count + 1
        bytes.append(Data("xref\n0 \(size)\n0000000000 65535 f \n\(xref)trailer\n<< /Size \(size) /Root 1 0 R >>\nstartxref\n\(start)\n%%EOF\n".utf8))
        return try XCTUnwrap(PDFDocument(data: bytes))
    }

    private func sampleRGB(_ image: CGImage, x: Int, y: Int) throws -> [Int] {
        let ctx = try PageRendering.context(width: image.width, height: image.height)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
        let cy = max(0, min(image.height - 1, image.height - 1 - y))
        let cx = max(0, min(image.width - 1, x))
        let offset = (cy * image.width + cx) * 4
        return [Int(bytes[offset]), Int(bytes[offset + 1]), Int(bytes[offset + 2])]
    }

    @MainActor func testNativeVectorTextRewriteRemovesOriginalAndPreservesBackgroundWithoutMasks() throws {
        let pdf = PDFController(document: try makeGradientVectorFixture(), name: "native.pdf", undo: UndoManager())
        let page = try pdf.page(1)
        let selection = try pdf.exactSelection("Alpha Contract", on: page)
        let (draft, style) = pdf.lineDraft(page: page, selection: selection)

        // PDFStreamParser must recover exact 16pt font size rather than rough bounding-box fallback.
        XCTAssertEqual(style.size, 16, accuracy: 0.5)
        XCTAssertTrue(draft.isOriginalEdit)
        XCTAssertNotNil(draft.baselineOrigin)

        pdf.inline = draft
        pdf.format = style
        try pdf.commitInline("Beta Agreement")

        // Round-trip save & reload to prove native PDF content stream integrity.
        let savedData = try XCTUnwrap(pdf.document.dataRepresentation())
        let reloaded = try XCTUnwrap(PDFDocument(data: savedData))
        let reloadedPage = try XCTUnwrap(reloaded.page(at: 0))
        let text = reloadedPage.string ?? ""

        XCTAssertFalse(text.contains("Alpha Contract"), "Original text must be removed from content stream")
        XCTAssertTrue(text.contains("Beta Agreement"), "Replacement text must be crisp selectable vector text")
        XCTAssertTrue(text.contains("Keep Untouched"), "Untouched sibling text must remain intact")
        XCTAssertTrue(reloadedPage.annotations.isEmpty, "Native text editing must leave zero mask/FreeText stickers")

        // Raw PDF stream bytes must not retain the removed string.
        if let cgPage = reloadedPage.pageRef {
            let streams = PDFStreamParser.extractDecodedStreams(from: cgPage)
            let combined = streams.map { String(decoding: $0, as: UTF8.self) }.joined()
            XCTAssertFalse(combined.contains("Alpha Contract"))
        }

        // Background tint around the edited area must remain blue-tinted (NOT covered by a white rectangle).
        let rendered = try PageRendering.image(reloadedPage, scale: 1)
        let bgNearEdit = try sampleRGB(rendered, x: 250, y: 224)
        XCTAssertGreaterThan(bgNearEdit[2] - bgNearEdit[0], 15, "Blue-tinted paper background must stay intact: \(bgNearEdit)")

        // Undo & Redo cleanly restore original and rewritten vector pages.
        pdf.undo.undo()
        XCTAssertTrue((try pdf.page(1).string ?? "").contains("Alpha Contract"))
        XCTAssertFalse((try pdf.page(1).string ?? "").contains("Beta Agreement"))
        pdf.undo.redo()
        XCTAssertTrue((try pdf.page(1).string ?? "").contains("Beta Agreement"))
        XCTAssertFalse((try pdf.page(1).string ?? "").contains("Alpha Contract"))
    }

    @MainActor func testFontMatcherStripsSubsetPrefixesAndMapsStyles() {
        XCTAssertEqual(PDFFontMatcher.stripSubsetPrefix("ABCDEF+SongtiSC-Regular"), "SongtiSC-Regular")
        XCTAssertEqual(PDFFontMatcher.stripSubsetPrefix("Helvetica-Bold"), "Helvetica-Bold")

        let boldItalic = PDFFontMatcher.matchFont(pdfFontName: "XYZABC+TimesNewRomanPS-BoldItalic", pointSize: 12)
        XCTAssertTrue(boldItalic.bold)
        XCTAssertTrue(boldItalic.italic)

        let cjk = PDFFontMatcher.matchFont(pdfFontName: "QWEASD+SimSun", pointSize: 11, textHint: "中文合同")
        XCTAssertFalse(cjk.family.isEmpty)
        XCTAssertFalse(cjk.bold)

        let mono = PDFFontMatcher.matchFont(pdfFontName: "CourierNewPSMT", pointSize: 10)
        XCTAssertTrue(["Menlo", "Courier New", "Courier"].contains(mono.family))
    }

    @MainActor func testOptionAScannedPageRewriteUsesFeatheredPatchAndSetsNotice() throws {
        let vectorDoc = try makeGradientVectorFixture()
        let scannedData = try PageRendering.flattened(vectorDoc)
        let scannedDoc = try XCTUnwrap(PDFDocument(data: scannedData))
        let pdf = PDFController(document: scannedDoc, name: "scanned.pdf", undo: UndoManager())
        let page = try pdf.page(1)

        // Simulate editing a detected region on a pure scanned image page (0 text operators).
        let targetRect = CGRect(x: 30, y: 214, width: 130, height: 22)
        var style = TextFormat()
        style.size = 15
        pdf.inline = InlineDraft(
            page: page,
            bounds: targetRect,
            text: "Alpha Contract",
            paper: .white,
            initialFormat: style,
            isOriginalEdit: true
        )
        pdf.format = style
        try pdf.commitInline("Scanned Vector Fix")

        XCTAssertEqual(pdf.paragraphNotice, PDFContentRewriter.scannedFallbackNotice)
        let updated = try pdf.page(1)
        XCTAssertTrue((updated.string ?? "").contains("Scanned Vector Fix"))
        XCTAssertTrue(updated.annotations.isEmpty)
    }

    @MainActor func testFieldGuidePartialMultiLineEnglishTranslationWrapsWithoutOverlapOrClipping() throws {
        let pdf = PDFController(document: FieldGuide.make(), name: "guide.pdf", undo: UndoManager())
        let page2 = try pdf.page(2)
        let aiBounds = try pdf.exactSelection("AI", on: page2).bounds(for: page2)
        // Select from "的修改" through "接受。" (leaving "AI" unselected at the start of Line 1).
        let partialQuote = "的修改是一份提案，不会直接写进 PDF。先在画布上核对原句和新句，再决定是否接受。"
        let selection = try pdf.exactSelection(partialQuote, on: page2)
        let target = try XCTUnwrap(InlineEditTarget.fromSelection(selection))
        XCTAssertGreaterThan(target.lineRects.count, 1)

        let english = "The revisions are a proposal and will not be written directly into the PDF. Review the original and new wording on the canvas first, then decide whether to accept."
        try pdf.stageInlineText(
            pageNumber: 2,
            rects: target.lineRects,
            oldText: target.source,
            newText: english,
            paragraphBounds: target.bounds
        )
        try pdf.stagedDiff.acceptAll(in: pdf)

        let rewritten = try pdf.page(2)
        let text = rewritten.string ?? ""
        XCTAssertTrue(text.contains("AI"), "Unselected prefix AI must remain untouched")
        XCTAssertTrue(text.contains("The revisions are a proposal"), "Start of translation must be present")
        XCTAssertTrue(text.contains("decide whether to accept."), "End of translation must NOT be clipped mid-sentence: \(text)")
        XCTAssertFalse(text.contains("一份提案"), "Replaced Chinese text must be removed from content stream")

        // Verify the English translation wrapped cleanly across multiple lines (not compressed onto 1 line).
        let engSel = try pdf.exactSelection("The revisions are a proposal", on: rewritten)
        let endSel = try pdf.exactSelection("decide whether to accept.", on: rewritten)
        let firstLineRect = engSel.bounds(for: rewritten)
        let lastLineRect = endSel.bounds(for: rewritten)
        XCTAssertGreaterThan(firstLineRect.minY, lastLineRect.maxY - 2, "Long English translation must wrap onto multiple lines")
        XCTAssertGreaterThanOrEqual(firstLineRect.minX, aiBounds.maxX - 2, "First line must indent past unselected AI prefix without overlap")
    }

    @MainActor func testFieldGuideMidLineToMidLineTranslationReflowsTrailingSuffixWithoutOverlap() throws {
        let pdf = PDFController(document: FieldGuide.make(), name: "guide.pdf", undo: UndoManager())
        let page1 = try pdf.page(1)
        let midQuote = "分屏对照同一份文档。按 ⇧⌘P 直接打开命令面板；按 ⌘/"
        let selection = try pdf.exactSelection(midQuote, on: page1)
        let target = try XCTUnwrap(InlineEditTarget.fromSelection(selection))

        let english = "to split-screen compare the same document. Press ⇧⌘P to open the command palette directly. Press ⌘/"
        try pdf.stageInlineText(
            pageNumber: 1,
            rects: target.lineRects,
            oldText: target.source,
            newText: english,
            paragraphBounds: target.lineRects.count > 1 ? target.bounds : nil
        )
        try pdf.stagedDiff.acceptAll(in: pdf)

        let rewritten = try pdf.page(1)
        let text = rewritten.string ?? ""
        XCTAssertTrue(text.contains("按 ⌘F 找词"), "Unselected prefix must remain intact")
        XCTAssertTrue(text.contains("open the command palette directly"), "Full English translation must remain intact")
        XCTAssertTrue(text.contains("查看分类快捷键"), "Trailing Chinese suffix must reflow cleanly without loss")
        XCTAssertFalse(text.contains("分屏对照同一份文档"), "Replaced Chinese middle segment must be removed")
    }

    @MainActor func testSelectionCardToolbarSizesOnOneCrispRowWithoutVerticalWrapping() throws {
        let pdf = PDFController(document: FieldGuide.make(), name: "guide.pdf", undo: UndoManager())
        let agent = AgentSession(pdf: pdf)
        let page = try pdf.page(1)
        let selection = try pdf.exactSelection("这份指南", on: page)
        let region = SelectionRegion(
            page: page,
            bounds: selection.bounds(for: page),
            selection: selection,
            text: "这份指南",
            anchor: CGRect(x: 100, y: 200, width: 120, height: 18)
        )
        let host = NSHostingView(rootView: SelectionCard(region: region, pdf: pdf, agent: agent))
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        // Natural toolbar must be wide enough for all 5 dots + actions + ⌘K + 4 pills on ONE single row (<= 48pt tall).
        XCTAssertGreaterThan(size.width, 380, "SelectionCard toolbar must not collapse to cramped width: \(size)")
        XCTAssertLessThanOrEqual(size.height, 48, "SelectionCard pills must stay single-line and never wrap vertically: \(size)")
    }
}
