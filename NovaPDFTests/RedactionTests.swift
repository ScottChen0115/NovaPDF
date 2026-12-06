import PDFKit
import XCTest
@testable import NovaPDF

final class RedactionTests: XCTestCase {
    @MainActor private func makeSensitiveFixture() throws -> PDFDocument {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 420, height: 320)
        let ctx = try XCTUnwrap(CGContext(consumer: XCTUnwrap(CGDataConsumer(data: data)), mediaBox: &box, nil))
        let pages = [
            "CONFIDENTIAL_SECRET_9981\nPublic header on page 1",
            "Public vector text on page 2 remains searchable"
        ]
        for text in pages {
            ctx.beginPDFPage(nil)
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.fill(box)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            (text as NSString).draw(in: CGRect(x: 24, y: 180, width: 370, height: 100),
                                    withAttributes: [.font: NSFont.systemFont(ofSize: 18), .foregroundColor: NSColor.black])
            NSGraphicsContext.restoreGraphicsState()
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return try XCTUnwrap(PDFDocument(data: data as Data))
    }

    @MainActor func testSelectiveRedactionDestroysSecretAndPreservesCleanVectorPages() throws {
        let doc = try makeSensitiveFixture()
        let pdf = PDFController(document: doc, name: "机密合同.pdf", undo: UndoManager())

        // Batch mark secret token on page 1
        let marked = try pdf.markRedactions(matching: "CONFIDENTIAL_SECRET_9981")
        XCTAssertEqual(marked, 1)
        XCTAssertEqual(pdf.pendingRedactionCount, 1)

        let plan = RedactionPlanner.plan(for: doc, additionalTokens: ["CONFIDENTIAL_SECRET_9981"])
        XCTAssertEqual(plan.pageIndicesToSanitize, [0])

        let outURL = DocumentFixture.url()
        defer { try? FileManager.default.removeItem(at: outURL) }

        let report = try SanitizedPageWriter.writeSanitizedCopy(of: doc, plan: plan, to: outURL)
        XCTAssertTrue(report.passed)
        XCTAssertEqual(report.sanitizedPageCount, 1)
        XCTAssertEqual(report.vectorPreservedPageCount, 1)

        // Independent readback check
        let reopened = try XCTUnwrap(PDFDocument(url: outURL))
        XCTAssertEqual(reopened.pageCount, 2)
        // Page 1 must have zero extractable secret text and zero leftover annotations
        let p1 = try XCTUnwrap(reopened.page(at: 0))
        XCTAssertFalse((p1.string ?? "").contains("CONFIDENTIAL_SECRET_9981"))
        XCTAssertTrue((p1.string ?? "").isEmpty)
        XCTAssertTrue(p1.annotations.isEmpty)

        // Page 2 (clean page) must preserve crisp selectable vector text!
        let p2 = try XCTUnwrap(reopened.page(at: 1))
        XCTAssertTrue((p2.string ?? "").contains("Public vector text on page 2"))

        // Negative verification test: running ExportVerifier against the unredacted original must FAIL
        let unredactedURL = DocumentFixture.url()
        defer { try? FileManager.default.removeItem(at: unredactedURL) }
        XCTAssertTrue(doc.write(to: unredactedURL))
        let negativeReport = ExportVerifier.verify(url: unredactedURL, expectedPageCount: 2, plan: plan)
        XCTAssertFalse(negativeReport.passed)
    }
}
