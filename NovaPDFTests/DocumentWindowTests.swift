import PDFKit
import XCTest
@testable import NovaPDF

final class DocumentWindowTests: XCTestCase {
    @MainActor func testCompatibilityWindowOpensAnIndependentNativeReader() throws {
        let url = DocumentFixture.url()
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentFixture.write(to: url, pages: 2)
        let reader = CompatibilityReader()
        let window = try reader.present(url)
        defer { window.close() }
        let view = try XCTUnwrap(window.contentView as? PDFView)
        XCTAssertFalse(view is ReadingView)
        let document = try XCTUnwrap(view.document)
        XCTAssertEqual(document.pageCount, 2)
        document.removePage(at: 0)
        XCTAssertEqual(PDFDocument(url: url)?.pageCount, 2)
        XCTAssertThrowsError(try reader.present(DocumentFixture.url()))
    }

    @MainActor func testFirstWindowFor1500PageDocument() throws {
        let source = DocumentFixture.url()
        defer { try? FileManager.default.removeItem(at: source) }
        try DocumentFixture.write(to: source, pages: 1500)
        for pass in ["first", "repeat"] {
            try autoreleasepool { try measureWindow(source, pass: pass) }
        }
    }

    @MainActor private func measureWindow(_ source: URL, pass: String) throws {
        func peakRSS() -> Int {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            return usage.ru_maxrss
        }
        let peakBefore = peakRSS()
        let start = ProcessInfo.processInfo.systemUptime
        let document = WorkspaceDocument()
        defer { document.close() }
        document.fileURL = source
        try document.read(from: source, ofType: "PDF 文档")
        document.makeWindowControllers()
        let workspace = try XCTUnwrap(document.windowControllers.first as? WorkspaceWindow)
        let window = try XCTUnwrap(workspace.window)
        window.orderFront(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        window.display()
        let deadline = Date().addingTimeInterval(5)
        while workspace.pdf.view.visiblePages.isEmpty && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        XCTAssertEqual(workspace.pdf.count, 1500)
        XCTAssertEqual(workspace.pdf.view.currentPage, workspace.pdf.document.page(at: 0))
        XCTAssertFalse(workspace.pdf.view.visiblePages.isEmpty)
        let seconds = ProcessInfo.processInfo.systemUptime - start
        print(String(format: "NovaPDF %@ window: %.3f s, peak RSS growth %.1f MiB", pass, seconds, Double(peakRSS() - peakBefore) / 1048576))
    }
}
