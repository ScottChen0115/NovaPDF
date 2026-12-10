import PDFKit
import XCTest
@testable import NovaPDF

final class LayoutPrivacyIntegrationTests: XCTestCase {
    @MainActor private func open(_ data: Data) throws -> PDFController {
        let url = DocumentFixture.url()
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let (doc, lease) = try DocumentFileStore.open(url)
        let pdf = PDFController(document: doc, name: "Synthetic layout.pdf", undo: UndoManager(), lease: lease)
        pdf.session.workspaceStore = WorkspaceStore(url: nil)
        return pdf
    }

    @MainActor func testRotatedNegativeCropLayoutRemainsVisuallyAddressable() async throws {
        let stream = RawLayoutFixture.textPage([(55, 140, 16, "Landmark")])
        let pdf = try open(RawLayoutFixture.data(streams: [stream, stream, stream, stream],
            boxes: "/MediaBox [-80 -40 770 680] /CropBox [-30 40 670 560]", rotations: [0, 90, 180, 270]))
        defer { pdf.closeSession() }
        for number in 1...4 {
            let page = try pdf.page(number)
            let g = try PageGeometryEngine(page)
            XCTAssertEqual(g.crop.origin, CGPoint(x: -30, y: 40))
            let expected = try pdf.exactSelection("Landmark", on: page).bounds(for: page)
            let ast = try await pdf.pageLayout(number)
            let found = try XCTUnwrap(ast.blocks.first { $0.text.contains("Landmark") })
            for frame in [found.bounds] + found.lineRects {
                XCTAssertGreaterThan(frame.width, 0)
                XCTAssertGreaterThan(frame.height, 0)
                XCTAssertTrue(CGRect(x: -0.0001, y: -0.0001, width: 1.0002, height: 1.0002).contains(frame))
            }
            let hit = found.bounds.applying(g.visualToPage).standardized.insetBy(dx: -1, dy: -1)
            XCTAssertTrue(hit.contains(CGPoint(x: expected.midX, y: expected.midY)), "Wrong visual anchor for rotation \(page.rotation)")
        }
    }

    @MainActor func testNewRedactionCannotReappearFromCachedASTOrSearch() async throws {
        let secret = "SYNTHETICPRIVATE123"
        let stream = RawLayoutFixture.textPage([(48, 610, 16, secret), (48, 480, 13, "Public comparator")])
        let pdf = try open(RawLayoutFixture.data(streams: [stream]))
        defer { pdf.closeSession() }
        let before = try await pdf.pageLayout(1)
        XCTAssertTrue(before.blocks.contains { $0.text.contains(secret) })
        let first = try await pdf.retrieve(secret, pages: [1], top: 4)
        XCTAssertTrue(first.contains { $0.chunk.text.contains(secret) })
        _ = try pdf.markRedactions(matching: secret)
        let after = try await pdf.pageLayout(1)
        XCTAssertFalse(after.blocks.contains { $0.text.contains(secret) || $0.table?.toCSV().contains(secret) == true })
        let second = try await pdf.retrieve("comparator", pages: [1], top: 4)
        XCTAssertTrue(second.contains { $0.chunk.text.contains("comparator") })
        XCTAssertFalse(second.contains { $0.chunk.text.contains(secret) })
    }
}
