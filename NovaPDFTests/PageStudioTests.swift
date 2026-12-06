import PDFKit
import XCTest
@testable import NovaPDF

final class PageStudioTests: XCTestCase {
    func testPageRangeParsingAndValidation() throws {
        let groups = try PageRange.parseGroups("1-3, 5, 8-9", limit: 10)
        XCTAssertEqual(groups, [[1, 2, 3], [5], [8, 9]])
        XCTAssertThrowsError(try PageRange.parseGroups("5-3", limit: 10))
        XCTAssertThrowsError(try PageRange.parseGroups("1-11", limit: 10))
        XCTAssertThrowsError(try PageRange.parseGroups("   ", limit: 10))
    }

    @MainActor func testCropScopesRotatedPageAndUndo() throws {
        let url = DocumentFixture.url()
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentFixture.write(to: url, pages: 4)
        let doc = try XCTUnwrap(PDFDocument(url: url))
        try XCTUnwrap(doc.page(at: 1)).rotation = 90
        let pdf = PDFController(document: doc, name: "裁剪.pdf", undo: UndoManager())

        let p1 = try pdf.page(1), p2 = try pdf.page(2), p3 = try pdf.page(3), p4 = try pdf.page(4)
        let p2Orig = p2.bounds(for: .cropBox)
        let p1Orig = p1.bounds(for: .cropBox)

        // Crop even pages only (pages 2 and 4)
        try pdf.applyCrop(CropInsets(top: 20, bottom: 10, left: 15, right: 25), scope: .even)
        XCTAssertEqual(p1.bounds(for: .cropBox), p1Orig)
        XCTAssertEqual(p3.bounds(for: .cropBox), p1Orig)
        // Page 2 is rotated 90 deg, so display width was original height and display height was original width.
        let p2Geom = try PageGeometryEngine(p2)
        let origDisp = try PageGeometryEngine(crop: p2Orig, media: p2.bounds(for: .mediaBox), rotation: 90).displayedSize
        XCTAssertEqual(p2Geom.displayedSize.width, origDisp.width - 40, accuracy: 0.5)
        XCTAssertEqual(p2Geom.displayedSize.height, origDisp.height - 30, accuracy: 0.5)
        XCTAssertNotEqual(p4.bounds(for: .cropBox), p1Orig)

        pdf.undo.undo()
        XCTAssertEqual(p2.bounds(for: .cropBox), p2Orig)
        XCTAssertEqual(p4.bounds(for: .cropBox), p1Orig)
    }

    @MainActor func testSplitDocumentByRangesAndOutlineChapters() throws {
        let pdf = PDFController(document: FieldGuide.make(), name: "指南.pdf", undo: UndoManager())
        let outDir = FileManager.default.temporaryDirectory.appendingPathComponent("NovaSplit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outDir) }

        let chapters = pdf.outlineSplitGroups()
        XCTAssertEqual(chapters.count, 3)

        let files = try pdf.splitDocument(groups: chapters, into: outDir)
        XCTAssertEqual(files.count, 3)
        for file in files {
            let opened = try XCTUnwrap(PDFDocument(url: file))
            XCTAssertEqual(opened.pageCount, 1)
        }
    }
}
