import PDFKit
import XCTest

@testable import NovaPDF

final class EditingTests: XCTestCase {
    @MainActor private func fixture() -> PDFController {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 300, height: 240)
        let ctx = CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &box, nil)!
        for _ in 0..<2 {
            ctx.beginPDFPage(nil)
            ctx.setFillColor(NSColor(srgbRed: 0.92, green: 0.86, blue: 0.71, alpha: 1).cgColor)
            ctx.fill(box)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            ("ORIGINAL" as NSString).draw(
                at: CGPoint(x: 20, y: 120),
                withAttributes: [.font: NSFont.systemFont(ofSize: 28), .foregroundColor: NSColor.black])
            ("Second line" as NSString).draw(
                at: CGPoint(x: 20, y: 84),
                withAttributes: [.font: NSFont.systemFont(ofSize: 18), .foregroundColor: NSColor.black])
            NSGraphicsContext.restoreGraphicsState()
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return PDFController(document: PDFDocument(data: data as Data)!, name: "测试.pdf", undo: UndoManager())
    }
    @MainActor private func transact(_ pdf: PDFController, _ f: () throws -> Void) rethrows {
        pdf.undo.beginUndoGrouping()
        defer { pdf.undo.endUndoGrouping() }
        try f()
    }
    private func pixel(_ image: CGImage, x: Int, y: Int) throws -> [Int] {
        let ctx = try PageRendering.context(width: image.width, height: image.height)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
        let offset = ((image.height - 1 - y) * image.width + x) * 4
        return (0..<3).map { Int(bytes[offset + $0]) }
    }
    @MainActor func testGroupedHighlightClickEditsSurviveReopenAndUndo() throws {
        let initial = fixture()
        let page = try initial.page(1)
        let selection = try XCTUnwrap(page.selection(for: NSRange(location: 0, length: page.numberOfCharacters)))
        let marks = try initial.mark(selection, type: .highlight, color: .lavender)
        XCTAssertGreaterThan(marks.count, 1)
        let reopened = try XCTUnwrap(PDFDocument(data: XCTUnwrap(initial.document.dataRepresentation())))
        let pdf = PDFController(document: reopened, name: "已保存.pdf", undo: UndoManager())
        let first = try XCTUnwrap(try pdf.page(1).annotations.first)
        XCTAssertEqual(pdf.group(first).count, marks.count)
        try transact(pdf) {
            try pdf.recolor(first, ink: .mint)
            try pdf.comment(first, text: "一起检查")
        }
        XCTAssertTrue(pdf.group(first).allSatisfy { $0.contents == "一起检查" })
        try transact(pdf) { try pdf.delete(first) }
        XCTAssertTrue(try pdf.page(1).annotations.isEmpty)
        pdf.undo.undo()
        XCTAssertEqual(pdf.group(first).count, marks.count)
        pdf.undo.redo()
        XCTAssertTrue(try pdf.page(1).annotations.isEmpty)
    }
    @MainActor func testFlattenedMaskContainsOnlyPaintedPixels() throws {
        let pdf = fixture()
        let page = try pdf.page(1)
        let rect = try pdf.exactSelection("ORIGINAL", on: page).bounds(for: page)
        let sample = PageRendering.paper(on: page, near: rect)
        XCTAssertGreaterThan(sample.redComponent - sample.blueComponent, 0.1)
        XCTAssertEqual(try pdf.replacePDFText(pageNumber: 1, target: "ORIGINAL", replacement: "", all: false), 1)
        let editable = try XCTUnwrap(PDFDocument(data: XCTUnwrap(pdf.document.dataRepresentation())))
        // Native content-stream rewriting removes ORIGINAL directly without slapping mask annotations.
        XCTAssertFalse(editable.page(at: 0)?.string?.contains("ORIGINAL") == true)
        XCTAssertTrue(editable.page(at: 0)?.string?.contains("Second line") == true)
        XCTAssertTrue(editable.page(at: 0)?.annotations.filter { $0.novaRole == "mask" }.isEmpty == true)
        let flat = try XCTUnwrap(PDFDocument(data: PageRendering.flattened(editable)))
        XCTAssertEqual(flat.pageCount, 2)
        let baked = try XCTUnwrap(flat.page(at: 0))
        XCTAssertTrue((baked.string ?? "").isEmpty)
        XCTAssertTrue(baked.annotations.isEmpty)
        let image = try PageRendering.image(baked, scale: 1)
        let paper = try pixel(image, x: 5, y: 5)
        var maximumDifference = 0
        for y in Int(rect.minY + 2)..<Int(rect.maxY - 2) {
            for x in stride(from: Int(rect.minX + 2), to: Int(rect.maxX - 2), by: 6) {
                let color = try pixel(image, x: x, y: y)
                maximumDifference = max(maximumDifference, zip(color, paper).map { abs($0 - $1) }.max()!)
            }
        }
        XCTAssertLessThan(maximumDifference, 12, "Original glyphs must also be visually absent.")
    }
    @MainActor func testImageAppearanceAndTransparencySurviveSaveResizeAndFlatten() throws {
        let pdf = fixture()
        let page = try pdf.page(1)
        let image = try ImageStamp.artwork(size: CGSize(width: 40, height: 40)) {
            NSColor.red.setFill()
            NSBezierPath(rect: CGRect(x: 0, y: 0, width: 20, height: 40)).fill()
        }
        let stamp = try pdf.placeImage(image, size: CGSize(width: 40, height: 40))
        stamp.bounds = CGRect(x: 180, y: 20, width: 80, height: 80)
        let saved = try XCTUnwrap(PDFDocument(data: XCTUnwrap(pdf.document.dataRepresentation())))
        XCTAssertEqual(saved.page(at: 0)?.annotations.first?.novaRole, "image")
        let flat = try XCTUnwrap(PDFDocument(data: PageRendering.flattened(saved)))
        let rendered = try PageRendering.image(XCTUnwrap(flat.page(at: 0)), scale: 1)
        let red = try pixel(rendered, x: 190, y: 42)
        let clear = try pixel(rendered, x: 247, y: 42)
        XCTAssertGreaterThan(red[0], 220)
        XCTAssertLessThan(red[1], 35)
        XCTAssertGreaterThan(clear[1], 160)
        try transact(pdf) { try pdf.delete(stamp) }
        XCTAssertTrue(page.annotations.isEmpty)
        pdf.undo.undo()
        XCTAssertTrue(page.annotations.contains(stamp))
    }
    @MainActor func testWatermarkFolioChangesAndUndo() throws {
        let pdf = fixture()
        var s = Decoration()
        s.text = "复核"
        s.tiled = true
        try transact(pdf) { try pdf.applyDecoration(s, role: "watermark", range: 1...2, remove: false) }
        s.header = "共 {total} 页"
        s.footer = "第 {page} 页"
        try transact(pdf) { try pdf.applyDecoration(s, role: "folio", range: 1...2, remove: false) }
        let page = try pdf.page(1)
        try transact(pdf) { try pdf.organize("move", numbers: [1], destination: 2) }
        XCTAssertTrue(page.annotations.contains { $0.contents == "第 2 页" })
        pdf.undo.undo()
        XCTAssertTrue(page.annotations.contains { $0.contents == "第 1 页" })
        try transact(pdf) { try pdf.applyDecoration(s, role: "watermark", range: 1...1, remove: true) }
        XCTAssertFalse(page.annotations.contains { $0.novaRole == "watermark" })
        pdf.undo.undo()
        XCTAssertEqual(page.annotations.filter { $0.novaRole == "watermark" }.count, 1)
    }
    @MainActor func testOfflineOCRAndAgentReadingOfScannedPDF() async throws {
        let source = fixture()
        let scanned = try XCTUnwrap(PDFDocument(data: PageRendering.flattened(source.document)))
        let pdf = PDFController(document: scanned, name: "扫描.pdf", undo: UndoManager())
        let executor = PDFToolExecutor(pdf: pdf) { _ in false }
        let result = try await executor.execute(
            .init(id: "ocr", function: .init(name: "read_page_text", arguments: #"{"start_page":1,"end_page":1}"#)))
        XCTAssertTrue(result.content.contains("ORIGINAL"))
    }
    @MainActor func testCanvasHitTestingDeleteKeysAndEraserStroke() throws {
        let pdf = fixture()
        let page = try pdf.page(1)
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 600, height: 530), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pdf.view
        defer {
            pdf.select(nil)
            window.contentView = nil
            window.close()
        }
        pdf.view.layoutSubtreeIfNeeded()
        pdf.view.go(to: page)
        let range = NSRange(location: 0, length: page.numberOfCharacters)
        let marked = try pdf.mark(page.selection(for: range), type: .highlight, color: .yellow)
        let item = try XCTUnwrap(marked.first)
        func mouse(_ type: NSEvent.EventType, at point: CGPoint) throws -> Bool {
            let p = pdf.view.convert(pdf.view.convert(point, from: page), to: nil)
            let event = try XCTUnwrap(
                NSEvent.mouseEvent(
                    with: type, location: p, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            return pdf.view.handleCanvasEvent(event)
        }
        let middle = CGPoint(x: item.bounds.midX, y: item.bounds.midY)
        for code: UInt16 in [51, 117] {
            XCTAssertTrue(try mouse(.leftMouseDown, at: middle))
            XCTAssertTrue(pdf.selected === item)
            let event = try XCTUnwrap(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: "\u{7f}",
                    charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: code))
            XCTAssertTrue(pdf.view.handleCanvasEvent(event))
            XCTAssertTrue(page.annotations.isEmpty)
            pdf.undo.undo()
            XCTAssertEqual(page.annotations.count, marked.count)
        }
        pdf.tool = .eraser
        let start = CGPoint(x: item.bounds.minX - 8, y: middle.y)
        XCTAssertTrue(try mouse(.leftMouseDown, at: start))
        XCTAssertTrue(try mouse(.leftMouseDragged, at: middle))
        XCTAssertTrue(try mouse(.leftMouseUp, at: middle))
        XCTAssertTrue(page.annotations.isEmpty)
        pdf.undo.undo()
        XCTAssertEqual(page.annotations.count, marked.count)
    }
    @MainActor func testRotateCropFlattenAndEditableReplacement() async throws {
        let pdf = fixture()
        try pdf.page(1).setBounds(CGRect(x: 12, y: 30, width: 268, height: 172), for: .cropBox)
        XCTAssertEqual(try pdf.replacePDFText(pageNumber: 1, target: "ORIGINAL", replacement: "UPDATED", all: false), 1)
        let rewritten = try pdf.page(1)
        let text = try await pdf.recognize(page: rewritten).map(\.text).joined(separator: " ")
        XCTAssertTrue(text.contains("UPDATED"), text)
        XCTAssertFalse(text.contains("ORIGINAL"), text)
        rewritten.rotation = 90
        let export = try XCTUnwrap(PDFDocument(data: PageRendering.flattened(pdf.document)))
        let baked = try XCTUnwrap(export.page(at: 0))
        XCTAssertEqual(baked.bounds(for: .mediaBox).width, 172, accuracy: 0.1)
        XCTAssertEqual(baked.bounds(for: .mediaBox).height, 268, accuracy: 0.1)
        XCTAssertTrue(baked.annotations.isEmpty)
        XCTAssertTrue((baked.string ?? "").isEmpty)
    }
    @MainActor func testAgentColorFilterAndReplacementTransaction() async throws {
        let pdf = fixture()
        let page = try pdf.page(1)
        let executor = PDFToolExecutor(pdf: pdf) { _ in false }
        for (word, color) in [("ORIGINAL", Ink.yellow), ("Second", .mint)] {
            _ = try pdf.mark(pdf.exactSelection(word, on: page), type: .highlight, color: color)
        }
        _ = try await executor.execute(
            .init(
                id: "remove",
                function: .init(
                    name: "remove_annotations", arguments: #"{"page_number":1,"filter_type_or_text":"黄色高亮"}"#)))
        XCTAssertEqual(page.annotations.count, 2)
        try pdf.stagedDiff.acceptCurrent(in: pdf)
        XCTAssertEqual(page.annotations.count, 1)
        _ = try await executor.execute(
            .init(
                id: "replace",
                function: .init(
                    name: "replace_pdf_text",
                    arguments: #"{"page_number":1,"target_text":"ORIGINAL","new_text":"更新","apply_all_pages":true}"#)))
        for n in 1...2 {
            XCTAssertFalse((try pdf.page(n).string ?? "").contains("更新"))
            XCTAssertTrue((try pdf.page(n).string ?? "").contains("ORIGINAL"))
        }
        try pdf.stagedDiff.acceptAll(in: pdf)
        for n in 1...2 {
            let text = try pdf.page(n).string ?? ""
            XCTAssertTrue(text.contains("更新"), "Page \(n) should contain native vector replacement text: \(text)")
            XCTAssertFalse(text.contains("ORIGINAL"))
            XCTAssertTrue(try pdf.page(n).annotations.filter { $0.novaRole == "mask" }.isEmpty)
        }
    }
    @MainActor func testInlineNoOpAndEmptyTextDoNotPolluteDocument() throws {
        let pdf = fixture()
        let page = try pdf.page(1)
        let selection = try pdf.exactSelection("ORIGINAL", on: page)
        let (draft, style) = pdf.lineDraft(page: page, selection: selection)
        pdf.inline = draft
        pdf.format = style
        try pdf.commitInline(draft.text)
        XCTAssertTrue(page.annotations.isEmpty)
        XCTAssertFalse(pdf.canUndo)

        pdf.inline = InlineDraft(page: page, bounds: CGRect(x: 10, y: 10, width: 100, height: 20), text: "", paper: nil)
        try pdf.commitInline("   ")
        XCTAssertTrue(page.annotations.isEmpty)
    }
    @MainActor func testEmbedInvisibleOCRTextLayerAndUndo() async throws {
        let source = fixture()
        let scanned = try XCTUnwrap(PDFDocument(data: PageRendering.flattened(source.document)))
        let pdf = PDFController(document: scanned, name: "扫描.pdf", undo: UndoManager())
        XCTAssertFalse(pdf.hasTextLayer)
        let page = try pdf.page(1)
        let lines = try await pdf.recognize(page: page)
        XCTAssertFalse(lines.isEmpty)
        try pdf.embedOCRTextLayer([(page, lines)])
        XCTAssertTrue(pdf.hasTextLayer)
        XCTAssertTrue(try pdf.page(1).string?.contains("ORIGINAL") == true)
        pdf.undo.undo()
        XCTAssertFalse(pdf.hasTextLayer)
    }
    @MainActor func testAsyncFlattenedExportReportsProgress() async throws {
        let pdf = fixture()
        let snapshot = try XCTUnwrap(pdf.document.dataRepresentation())
        var steps: [(Int, Int)] = []
        let data = try await PageRendering.flattenedAsync(snapshot: snapshot) { current, total in
            steps.append((current, total))
        }
        let flat = try XCTUnwrap(PDFDocument(data: data))
        XCTAssertEqual(flat.pageCount, 2)
        XCTAssertEqual(steps.count, 2)
        XCTAssertEqual(steps.last?.0, 2)
        XCTAssertEqual(steps.last?.1, 2)
    }
}
