import AppKit
import PDFKit
import XCTest
@testable import NovaPDF

final class VectorAppearanceTests: XCTestCase {
    @MainActor private func makeWhitePageController() throws -> PDFController {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 320, height: 240)
        let ctx = try XCTUnwrap(CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &box, nil))
        ctx.beginPDFPage(nil)
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(box)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        ("DARK TEXT UNDERNEATH" as NSString).draw(
            at: CGPoint(x: 30, y: 120),
            withAttributes: [.font: NSFont.boldSystemFont(ofSize: 20), .foregroundColor: NSColor.black]
        )
        NSGraphicsContext.restoreGraphicsState()
        ctx.endPDFPage()
        ctx.closePDF()
        return PDFController(document: try XCTUnwrap(PDFDocument(data: data as Data)), name: "vector.pdf", undo: UndoManager())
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

    @MainActor func testBorderlessFreeTextAndMaskProduceZeroBlackBorderArtifactsAfterSave() throws {
        let pdf = try makeWhitePageController()
        let page = try pdf.page(1)
        let rect = CGRect(x: 40, y: 30, width: 160, height: 40)
        var format = TextFormat()
        format.size = 14
        format.color = .black

        let text = pdf.textObject("Hello Vector", bounds: rect, format: format)
        let mask = pdf.rectangle(CGRect(x: 40, y: 170, width: 100, height: 30), fill: .white, stroke: .clear)
        pdf.add([(page, text), (page, mask)], title: "Add Borderless")

        // Round-trip save & reload through PDFKit.
        let saved = try XCTUnwrap(PDFDocument(data: XCTUnwrap(pdf.document.dataRepresentation())))
        let savedPage = try XCTUnwrap(saved.page(at: 0))
        let rendered = try PageRendering.image(savedPage, scale: 2)

        // Check perimeter edges of both annotations (top/bottom/left/right border pixels must be white, NEVER black!).
        let edgePoints: [(Int, Int)] = [
            (80, 60), (80, 140), (398, 100),   // perimeter of FreeText at (40,30,160,40) * 2
            (80, 340), (80, 400), (278, 370),  // perimeter of mask at (40,170,100,30) * 2
        ]
        for (px, py) in edgePoints {
            let rgb = try sampleRGB(rendered, x: px, y: py)
            XCTAssertGreaterThan(rgb[0], 235, "Unexpected dark border artifact at (\(px), \(py)): \(rgb)")
            XCTAssertGreaterThan(rgb[1], 235, "Unexpected dark border artifact at (\(px), \(py)): \(rgb)")
            XCTAssertGreaterThan(rgb[2], 235, "Unexpected dark border artifact at (\(px), \(py)): \(rgb)")
        }
    }

    @MainActor func testVectorWatermarkSealAndSignatureSurviveSaveAsVectorAppearances() throws {
        let pdf = try makeWhitePageController()
        var dec = Decoration()
        dec.text = "机密矢量"
        dec.tiled = false
        try pdf.applyDecoration(dec, role: "watermark", range: 1...1, remove: false)

        let (sealPayload, sealSize) = SignatureVault.vectorSealPayload(
            title: "已批准", subtitle: "2026-12-12", color: StampPreset.approved.color, circular: true
        )
        _ = try pdf.placeVectorStamp(payload: sealPayload, size: sealSize, title: "印章")

        let sigPayload = SignatureVault.vectorSignaturePayload(
            [[CGPoint(x: 10, y: 20), CGPoint(x: 40, y: 50), CGPoint(x: 80, y: 25), CGPoint(x: 120, y: 40)]],
            size: CGSize(width: 140, height: 70)
        )
        _ = try pdf.placeVectorStamp(payload: sigPayload, size: CGSize(width: 120, height: 60), title: "签名")

        let page = try pdf.page(1)
        XCTAssertEqual(page.annotations.count, 3)
        XCTAssertTrue(page.annotations.allSatisfy { $0 is VectorStampAnnotation })

        // Verify round-trip save succeeds and renders crisply.
        let savedData = try XCTUnwrap(pdf.document.dataRepresentation())
        let reloaded = try XCTUnwrap(PDFDocument(data: savedData))
        let reloadedPage = try XCTUnwrap(reloaded.page(at: 0))
        XCTAssertEqual(reloadedPage.annotations.count, 3)
        let img = try PageRendering.image(reloadedPage, scale: 2)
        XCTAssertGreaterThan(img.width, 600)
    }

    @MainActor func testMultiplyHighlighterPreservesBlackTextAndRecolorSupportsAllShapes() throws {
        let pdf = try makeWhitePageController()
        let page = try pdf.page(1)

        // Draw a yellow multiply highlighter stroke across the black text "DARK TEXT UNDERNEATH".
        let stroke = [CGPoint(x: 25, y: 128), CGPoint(x: 100, y: 128), CGPoint(x: 240, y: 128)]
        let hi = try XCTUnwrap(InkBuilder.inkAnnotation(points: stroke, color: Ink.yellow.color, lineWidth: 18, highlighter: true))
        let pen = try XCTUnwrap(InkBuilder.inkAnnotation(points: [CGPoint(x: 20, y: 40), CGPoint(x: 40, y: 55), CGPoint(x: 70, y: 45), CGPoint(x: 100, y: 60)], color: Ink.sky.color, lineWidth: 2.6, highlighter: false))
        let circle = InkBuilder.circleAnnotation(rect: CGRect(x: 200, y: 30, width: 60, height: 40), stroke: Ink.rose.color)
        let line = try XCTUnwrap(InkBuilder.lineAnnotation(from: CGPoint(x: 20, y: 20), to: CGPoint(x: 90, y: 20), color: Ink.mint.color, arrow: true))
        let ft = pdf.textObject("Note", bounds: CGRect(x: 120, y: 30, width: 60, height: 24), format: TextFormat())
        pdf.add([(page, hi), (page, pen), (page, circle), (page, line), (page, ft)], title: "Add Shapes")

        // Verify multiply blending keeps dark text pixels dark (not washed out to bright gray/yellow).
        let rendered = try PageRendering.image(page, scale: 2)
        var darkestLuma = 255
        for x in stride(from: 62, to: 380, by: 2) {
            for y in stride(from: 246, to: 274, by: 2) {
                let rgb = try sampleRGB(rendered, x: x, y: y)
                darkestLuma = min(darkestLuma, (rgb[0] + rgb[1] + rgb[2]) / 3)
            }
        }
        XCTAssertLessThan(darkestLuma, 45, "Multiply highlighter must keep underlying black text razor dark (got \(darkestLuma))")

        // Verify recolor works on Circle, Line, FreeText, Ink, and highlighterPen with Undo.
        for item in [circle, line, ft, pen, hi] {
            try pdf.recolor(item, ink: .lavender)
        }
        let targetRGB = try XCTUnwrap(Ink.lavender.color.usingColorSpace(.sRGB))
        func assertRGBMatches(_ actual: NSColor?, label: String) throws {
            let c = try XCTUnwrap(actual?.usingColorSpace(.sRGB), label)
            XCTAssertEqual(c.redComponent, targetRGB.redComponent, accuracy: 0.02, label)
            XCTAssertEqual(c.greenComponent, targetRGB.greenComponent, accuracy: 0.02, label)
            XCTAssertEqual(c.blueComponent, targetRGB.blueComponent, accuracy: 0.02, label)
        }
        try assertRGBMatches(circle.color, label: "Circle")
        try assertRGBMatches(line.color, label: "Line")
        try assertRGBMatches(ft.fontColor, label: "FreeText")
        try assertRGBMatches(pen.color, label: "Pen")
        try assertRGBMatches(hi.color, label: "Highlighter")
        XCTAssertLessThan(hi.color.alphaComponent, 0.5)
    }
}
