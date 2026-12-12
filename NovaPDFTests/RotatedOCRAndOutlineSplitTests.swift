import AppKit
import PDFKit
import XCTest
@testable import NovaPDF

final class RotatedOCRAndOutlineSplitTests: XCTestCase {
    @MainActor private func makeRotatedScanWithLink(rotation: Int) throws -> PDFPage {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 320, height: 220)
        let ctx = try XCTUnwrap(CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &box, nil))
        ctx.beginPDFPage(nil)
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(box)
        // Draw text rotated so that when page.rotation == rotation, it reads upright!
        ctx.saveGState()
        let geometry = try PageGeometryEngine(crop: box, media: box, rotation: rotation)
        ctx.concatenate(geometry.toDisplay.inverted())
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        ("ROTATED_SCAN_TEXT" as NSString).draw(
            at: CGPoint(x: 24, y: geometry.displayedSize.height * 0.55),
            withAttributes: [.font: NSFont.boldSystemFont(ofSize: 22), .foregroundColor: NSColor.black]
        )
        NSGraphicsContext.restoreGraphicsState()
        ctx.restoreGState()
        ctx.endPDFPage()
        ctx.closePDF()

        let vectorDoc = try XCTUnwrap(PDFDocument(data: data as Data))
        try XCTUnwrap(vectorDoc.page(at: 0)).rotation = rotation
        // Flatten to pure bitmap (unrotated) and then apply rotation to the scan page.
        let rasterDoc = try XCTUnwrap(PDFDocument(data: PageRendering.flattened(vectorDoc)))
        let scanPage = try XCTUnwrap(rasterDoc.page(at: 0))

        // Build a true rotated raw bitmap page (image rotated inversely, page.rotation = rotation) + Link annotation.
        let rotatedData = NSMutableData()
        var rawBox = CGRect(x: 0, y: 0, width: 320, height: 220)
        let rCtx = try XCTUnwrap(CGContext(consumer: CGDataConsumer(data: rotatedData)!, mediaBox: &rawBox, nil))
        let bitmap = try PageRendering.image(scanPage, scale: 2)
        let rGeom = try PageGeometryEngine(crop: rawBox, media: rawBox, rotation: rotation)
        rCtx.beginPDFPage(nil)
        rCtx.saveGState()
        rCtx.concatenate(rGeom.toDisplay.inverted())
        rCtx.draw(bitmap, in: rGeom.displayBounds)
        rCtx.restoreGState()
        rCtx.endPDFPage()
        rCtx.closePDF()

        let doc = try XCTUnwrap(PDFDocument(data: rotatedData as Data))
        let page = try XCTUnwrap(doc.page(at: 0))
        page.rotation = rotation
        let link = PDFAnnotation(bounds: CGRect(x: 10, y: 10, width: 60, height: 20), forType: .link, withProperties: nil)
        link.url = URL(string: "https://example.com")
        page.addAnnotation(link)
        return page
    }

    @MainActor func testRotated90ScanEmbedsAlignedInvisibleOCRTextAndPreservesLinks() async throws {
        let page = try makeRotatedScanWithLink(rotation: 90)
        XCTAssertTrue((page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        let lines = try await PageRendering.recognize(page)
        XCTAssertFalse(lines.isEmpty)

        let embedded = try PageRendering.embedTextLayer(on: page, lines: lines)
        XCTAssertEqual(embedded.rotation, 90)
        // Link annotation must be preserved!
        XCTAssertTrue(embedded.annotations.contains { $0.type == "Link" })
        let extracted = embedded.string ?? ""
        XCTAssertTrue(extracted.contains("ROTATED") || extracted.contains("SCAN"), "Expected OCR text on rotated page, got: \(extracted)")

        // Verify the embedded invisible text's bounding box aligns with the OCR line bounds on the 90-deg rotated page!
        if let firstLine = lines.first {
            let hit = embedded.selection(for: firstLine.bounds.insetBy(dx: -8, dy: -8))?.string ?? ""
            XCTAssertFalse(hit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                           "Invisible text layer on 90-degree rotated page must align with recognized visual bounds")
        }
    }

    @MainActor func testSplitDocumentAndExtractPagesPreserveFilteredOutlines() throws {
        let url = DocumentFixture.url()
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentFixture.write(to: url, pages: 4)
        let doc = try XCTUnwrap(PDFDocument(url: url))
        let pdf = PDFController(document: doc, name: "book.pdf", undo: UndoManager())

        // Add chapter bookmarks across all 4 pages, plus a child bookmark under Chapter 2.
        try pdf.addBookmark(title: "Chapter 1", page: try pdf.page(1))
        try pdf.addBookmark(title: "Chapter 2", page: try pdf.page(2))
        try pdf.addBookmark(title: "Section 2.1", page: try pdf.page(2), parentPath: [1])
        try pdf.addBookmark(title: "Chapter 3", page: try pdf.page(3))
        try pdf.addBookmark(title: "Chapter 4", page: try pdf.page(4))

        // 1. Split into [1, 2] and [3, 4] and verify each split PDF retains only its matching outline subtree.
        let outDir = FileManager.default.temporaryDirectory.appendingPathComponent("NovaOutlineSplit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outDir) }

        let files = try pdf.splitDocument(groups: [("part1", [1, 2]), ("part2", [3, 4])], into: outDir)
        XCTAssertEqual(files.count, 2)

        let part1 = try XCTUnwrap(PDFDocument(url: files[0]))
        let part1Root = try XCTUnwrap(part1.outlineRoot)
        XCTAssertEqual(part1Root.numberOfChildren, 2)
        XCTAssertEqual(part1Root.child(at: 0)?.label, "Chapter 1")
        XCTAssertEqual(part1Root.child(at: 1)?.label, "Chapter 2")
        XCTAssertEqual(part1Root.child(at: 1)?.numberOfChildren, 1)
        XCTAssertEqual(part1Root.child(at: 1)?.child(at: 0)?.label, "Section 2.1")

        let part2 = try XCTUnwrap(PDFDocument(url: files[1]))
        let part2Root = try XCTUnwrap(part2.outlineRoot)
        XCTAssertEqual(part2Root.numberOfChildren, 2)
        XCTAssertEqual(part2Root.child(at: 0)?.label, "Chapter 3")
        XCTAssertEqual(part2Root.child(at: 1)?.label, "Chapter 4")

        // 2. Extract pages [2, 4] and verify atomic write + filtered outline with nested child preserved!
        let extractedURL = outDir.appendingPathComponent("extracted_2_4.pdf")
        try pdf.extractPages([2, 4], to: extractedURL)
        let extractedDoc = try XCTUnwrap(PDFDocument(url: extractedURL))
        XCTAssertEqual(extractedDoc.pageCount, 2)
        let extractedRoot = try XCTUnwrap(extractedDoc.outlineRoot)
        XCTAssertEqual(extractedRoot.numberOfChildren, 2)
        XCTAssertEqual(extractedRoot.child(at: 0)?.label, "Chapter 2")
        XCTAssertEqual(extractedRoot.child(at: 0)?.child(at: 0)?.label, "Section 2.1")
        XCTAssertEqual(extractedRoot.child(at: 1)?.label, "Chapter 4")
    }
}
