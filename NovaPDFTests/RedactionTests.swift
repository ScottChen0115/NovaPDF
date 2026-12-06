import PDFKit
import XCTest
@testable import NovaPDF

final class RedactionTests: XCTestCase {
    @MainActor private func makeSensitiveFixture() throws -> PDFDocument {
        func stream(_ body: String) -> String {
            "<< /Length \(body.utf8.count) >>\nstream\n\(body)\nendstream"
        }
        let p1 = "1 1 1 rg 0 0 420 320 re f 0 0 0 rg BT /F 14 Tf 24 220 Td (CONFIDENTIAL_SECRET_9981) Tj 0 -28 Td (Public header on page 1) Tj ET"
        let p2 = "1 1 1 rg 0 0 420 320 re f 0 0 0 rg BT /F 14 Tf 24 220 Td (Public vector text on page 2 remains searchable) Tj ET"
        let objects = [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [4 0 R 6 0 R] /Count 2 >>",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 420 320] /Resources << /Font << /F 3 0 R >> >> /Contents 5 0 R >>",
            stream(p1),
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 420 320] /Resources << /Font << /F 3 0 R >> >> /Contents 7 0 R >>",
            stream(p2)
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
        XCTAssertTrue((p1.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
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
