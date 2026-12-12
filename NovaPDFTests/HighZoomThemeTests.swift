import AppKit
import PDFKit
import XCTest
@testable import NovaPDF

final class HighZoomThemeTests: XCTestCase {
    @MainActor private func makeTextPageWithAnnotations() throws -> PDFPage {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 200, height: 160)
        let ctx = try XCTUnwrap(CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &box, nil))
        ctx.beginPDFPage(nil)
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(box)
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.fill(CGRect(x: 20, y: 20, width: 20, height: 20))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        ("Sharp Zoom Text" as NSString).draw(
            at: CGPoint(x: 24, y: 110),
            withAttributes: [.font: NSFont.systemFont(ofSize: 16), .foregroundColor: NSColor.black]
        )
        NSGraphicsContext.restoreGraphicsState()
        ctx.endPDFPage()
        ctx.closePDF()

        let doc = try XCTUnwrap(PDFDocument(data: data as Data))
        let page = try XCTUnwrap(doc.page(at: 0))
        // Add a neutral black FreeText annotation (should adopt dark theme without white patch).
        let neutralNote = VectorFreeTextAnnotation(
            bounds: CGRect(x: 20, y: 60, width: 120, height: 28),
            text: "Neutral Note",
            font: NSFont.systemFont(ofSize: 12),
            fontColor: .black
        )
        page.addAnnotation(neutralNote)
        return page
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

    @MainActor func testHighZoomClippedTileExceedsOldThreeXResolutionCap() throws {
        let page = try makeTextPageWithAnnotations()
        let tileRegion = CGRect(x: 0, y: 80, width: 120, height: 80)
        // 6.0x scale (300% zoom on 2x Retina) exceeds the old 3.0x cap.
        let frame = try PaperThemeRenderer.render(page, theme: .smart, scale: 6.0, force: false, clipDisplayRect: tileRegion)
        let image = try XCTUnwrap(frame.pixels)
        XCTAssertEqual(Double(image.width), 720, accuracy: 2)
        XCTAssertEqual(Double(image.height), 480, accuracy: 2)
    }

    @MainActor func testNeutralFreeTextBlendsIntoDarkThemeWithoutWhitePatch() throws {
        let page = try makeTextPageWithAnnotations()
        let frame = try PaperThemeRenderer.render(page, theme: .smart, scale: 1.0, force: false)
        let image = try XCTUnwrap(frame.pixels)

        // Check empty paper pixel inside the neutral FreeText bounds (x=130, y=72) — must be dark theme paper, NOT white!
        let insideNeutral = try sampleRGB(image, x: 130, y: 72)
        let expectedPaper = [PaperTheme.smart.paper >> 16, (PaperTheme.smart.paper >> 8) & 255, PaperTheme.smart.paper & 255]
        for ch in 0..<3 {
            XCTAssertEqual(Double(insideNeutral[ch]), Double(expectedPaper[ch]), accuracy: 4,
                           "Neutral FreeText background must match dark theme paper instead of white patch: \(insideNeutral)")
        }

        // Verify chromatic FreeText IS protected while neutral FreeText and masks are not.
        let chromatic = VectorFreeTextAnnotation(
            bounds: CGRect(x: 10, y: 10, width: 40, height: 20),
            text: "Red",
            font: NSFont.systemFont(ofSize: 12),
            fontColor: .systemRed
        )
        XCTAssertTrue(PaperThemeRenderer.shouldProtectAnnotation(chromatic))
        let neutral = VectorFreeTextAnnotation(
            bounds: CGRect(x: 10, y: 10, width: 40, height: 20),
            text: "Black",
            font: NSFont.systemFont(ofSize: 12),
            fontColor: .black
        )
        XCTAssertFalse(PaperThemeRenderer.shouldProtectAnnotation(neutral))
    }
}
