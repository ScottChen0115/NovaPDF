import PDFKit
import XCTest
@testable import NovaPDF

final class ThemeTests: XCTestCase {
    /// Independent PDF operators distinguish a neutral vector from a gray photograph.
    private func fixture(text: Bool = true, transparency: Bool = false) -> Data {
        func stream(_ data: String, dictionary: String = "") -> String {
            "<< \(dictionary) /Length \(data.utf8.count) >>\nstream\n\(data)\nendstream"
        }
        let textLine = text ? "BT /F 12 Tf 12 90 Td (Sample text) Tj ET" : ""
        let group = transparency ? "/Group << /S /Transparency /CS /DeviceRGB >>" : ""
        let contents = "0 g 12 18 14 14 re f \(textLine) q 24 0 0 20 50 30 cm /G Do Q q 20 0 0 20 95 30 cm /C Do Q"
        let image = "/Type /XObject /Subtype /Image /Width 1 /Height 1 /BitsPerComponent 8 /Filter /ASCIIHexDecode"
        let objects = [
            "<< /Type /Catalog /Pages 2 0 R >>", "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 160 120] \(group) /Resources << /Font << /F 4 0 R >> /XObject << /G 5 0 R /C 6 0 R >> >> /Contents 7 0 R /Annots [8 0 R] >>",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            stream("48>", dictionary: image + " /ColorSpace /DeviceGray"),
            stream("19AD65>", dictionary: image + " /ColorSpace /DeviceRGB"), stream(contents),
            "<< /Type /Annot /Subtype /Highlight /F 4 /Rect [82 78 148 94] /C [1 0.8 0.2] /QuadPoints [82 94 148 94 82 78 148 78] >>"
        ]
        var bytes = Data("%PDF-1.4\n".utf8), offsets = [Int]()
        for (i, obj) in objects.enumerated() {
            offsets.append(bytes.count); bytes.append(Data("\(i+1) 0 obj\n\(obj)\nendobj\n".utf8))
        }
        let start = bytes.count
        let xref = offsets.map { String(format: "%010d 00000 n \n", $0) }.joined()
        bytes.append(Data("xref\n0 9\n0000000000 65535 f \n\(xref)trailer\n<< /Size 9 /Root 1 0 R >>\nstartxref\n\(start)\n%%EOF\n".utf8))
        return bytes
    }
    private func pixel(_ image: CGImage, _ x: Int, _ y: Int) throws -> [Int] {
        let px = x * image.width / 160, py = (120-y) * image.height / 120
        let tile = try XCTUnwrap(image.cropping(to: CGRect(x: px, y: py, width: 1, height: 1)))
        let ctx = try PageRendering.context(width: 1, height: 1)
        ctx.draw(tile, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let data = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
        return (0..<3).map { Int(data[$0]) }
    }

    @MainActor func testPaperInkPhotosAndHighlightsOnEachTheme() throws {
        let doc = try XCTUnwrap(PDFDocument(data: fixture()))
        let page = try XCTUnwrap(doc.page(at: 0))
        let source = try PageRendering.image(page, scale: 1)
        let gray = try pixel(source, 60, 40), color = try pixel(source, 105, 40)
        XCTAssertGreaterThan(gray[0], 10); XCTAssertLessThan(gray[0], 200)
        XCTAssertGreaterThan(color[1], color[0]+60)
        let highlight = try pixel(source, 110, 85)
        XCTAssertGreaterThan(highlight[0], highlight[2]+30)
        for theme in PaperTheme.allCases {
            let frame = try PaperThemeRenderer.render(page, theme: theme, scale: 1, force: false)
            XCTAssertFalse(frame.complex)
            let shown = frame.pixels ?? source
            for (x, y) in [(60,40), (105,40), (110,85)] {
                XCTAssertEqual(try pixel(shown, x, y), try pixel(source, x, y), theme.rawValue)
            }
            for (x,y,hex) in [(152,108,theme.paper), (18,24,theme.ink)] {
                XCTAssertEqual(try pixel(shown,x,y), [hex >> 16, hex >> 8 & 255, hex & 255], theme.rawValue)
            }
        }
    }

    @MainActor func testScansAndTransparencyStayOriginalUntilExplicitOverride() throws {
        for data in [fixture(text: false), fixture(transparency: true)] {
            let document = try XCTUnwrap(PDFDocument(data: data))
            let page = try XCTUnwrap(document.page(at: 0))
            let safe = try PaperThemeRenderer.render(page, theme: .smart, scale: 1, force: false)
            XCTAssertTrue(safe.complex); XCTAssertNil(safe.pixels)
            XCTAssertNotNil(try PaperThemeRenderer.render(page, theme: .smart, scale: 1, force: true).pixels)
        }
    }

    @MainActor func testThemesNeverEnterSavePrintOrFlattenedExport() throws {
        let url = DocumentFixture.url(), saved = DocumentFixture.url(), printed = DocumentFixture.url()
        defer { for u in [url,saved,printed] { try? FileManager.default.removeItem(at: u) } }
        let data = fixture()
        try data.write(to: url)
        let document = WorkspaceDocument()
        try document.read(from: url, ofType: "PDF 文档")
        document.makeWindowControllers()
        defer { document.close() }
        let window = try XCTUnwrap(document.windowControllers.first as? WorkspaceWindow)
        let pdf = window.pdf, page = try pdf.page(1)
        let old = pdf.presentation.theme
        defer { pdf.presentation.theme = old }
        let original = try PageRendering.image(page, scale: 1)
        for theme in PaperTheme.allCases {
            pdf.presentation.theme = theme
            _ = try PaperThemeRenderer.render(page, theme: theme, scale: 1, force: false)
            try document.write(to: saved, ofType: "PDF 文档")
            let info = NSPrintInfo()
            info.paperSize = CGSize(width: 160, height: 120)
            info.topMargin = 0; info.bottomMargin = 0; info.leftMargin = 0; info.rightMargin = 0
            info.jobDisposition = .save
            info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = printed
            let op = try XCTUnwrap(pdf.document.printOperation(for: info, scalingMode: .pageScaleNone, autoRotate: false))
            op.showsPrintPanel = false; op.showsProgressPanel = false
            XCTAssertTrue(op.run())
            let flat = try PageRendering.flattened(pdf.document)
            for output in [PDFDocument(url: saved), PDFDocument(url: printed), PDFDocument(data: flat)] {
                let result = try XCTUnwrap(output?.page(at: 0))
                let image = try PageRendering.image(result, scale: 1)
                for (x,y) in [(152,108),(18,24),(60,40),(105,40),(110,85)] {
                    let expected = try pixel(original,x,y), actual = try pixel(image,x,y)
                    for i in 0..<3 { XCTAssertEqual(Double(actual[i]), Double(expected[i]), accuracy: 4, "\(theme) (\(x),\(y))") }
                }
            }
            XCTAssertEqual(try Data(contentsOf: url), data)
        }
    }
}
