import AppKit
import PDFKit
import XCTest
@testable import NovaPDF

final class SelectiveVectorRedactionTests: XCTestCase {
    @MainActor private func makeVectorAndImageMixedDoc() throws -> PDFDocument {
        func stream(_ body: String, extra: String = "") -> String {
            "<< \(extra) /Length \(body.utf8.count) >>\nstream\n\(body)\nendstream"
        }
        // Page 1: Pure vector text with secret + public text on separate lines.
        let p1 = "1 1 1 rg 0 0 420 320 re f 0 0 0 rg BT /F 14 Tf 24 240 Td (TOP_SECRET_ID_4421) Tj 0 -36 Td (Remaining vector clause stays selectable) Tj ET"
        // Page 2: Image XObject directly under a secret region (must safely trigger 4x raster fallback).
        let p2 = "1 1 1 rg 0 0 420 320 re f q 220 0 0 80 20 200 cm /Img Do Q 0 0 0 rg BT /F 14 Tf 24 240 Td (IMAGE_OVERLAP_SECRET_77) Tj ET"
        let imgDict = "/Type /XObject /Subtype /Image /Width 1 /Height 1 /BitsPerComponent 8 /ColorSpace /DeviceRGB /Filter /ASCIIHexDecode"
        let objects = [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [4 0 R 6 0 R] /Count 2 >>",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 420 320] /Resources << /Font << /F 3 0 R >> >> /Contents 5 0 R >>",
            stream(p1),
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 420 320] /Resources << /Font << /F 3 0 R >> /XObject << /Img 8 0 R >> >> /Contents 7 0 R >>",
            stream(p2),
            stream("DDEEFF>", extra: imgDict),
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

    @MainActor func testOperatorLevelRedactionPreservesVectorTextWhileImageOverlapFallsBackSafely() throws {
        let doc = try makeVectorAndImageMixedDoc()
        let pdf = PDFController(document: doc, name: "mixed_redact.pdf", undo: UndoManager())

        XCTAssertEqual(try pdf.markRedactions(matching: "TOP_SECRET_ID_4421"), 1)
        XCTAssertEqual(try pdf.markRedactions(matching: "IMAGE_OVERLAP_SECRET_77"), 1)

        let plan = RedactionPlanner.plan(
            for: doc,
            additionalTokens: ["TOP_SECRET_ID_4421", "IMAGE_OVERLAP_SECRET_77"]
        )
        let outURL = DocumentFixture.url()
        defer { try? FileManager.default.removeItem(at: outURL) }

        let report = try SanitizedPageWriter.writeSanitizedCopy(of: doc, plan: plan, to: outURL)
        XCTAssertTrue(report.passed)
        XCTAssertEqual(report.sanitizedPageCount, 2)
        // Page 1 used selective vector redaction; Page 2 safely fell back to 4x sanitized raster because of image overlap.
        XCTAssertEqual(report.selectiveVectorRedactedPageCount, 1)

        let reopened = try XCTUnwrap(PDFDocument(url: outURL))
        let p1 = try XCTUnwrap(reopened.page(at: 0))
        XCTAssertFalse((p1.string ?? "").contains("TOP_SECRET_ID_4421"))
        XCTAssertTrue((p1.string ?? "").contains("Remaining vector clause stays selectable"))
        XCTAssertTrue(p1.annotations.isEmpty)

        let p2 = try XCTUnwrap(reopened.page(at: 1))
        XCTAssertFalse((p2.string ?? "").contains("IMAGE_OVERLAP_SECRET_77"))
        XCTAssertTrue((p2.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        XCTAssertTrue(p2.annotations.isEmpty)
    }
}
