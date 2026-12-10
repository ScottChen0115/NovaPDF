import PDFKit
import XCTest
@testable import NovaPDF

/// Measures *retrieval* after a real close/reopen in addition to the separate
/// first-window and screen-refresh benchmarks. The database is never seeded
/// with fabricated rows; the first controller indexes the entire fixture.
final class WarmWorkspacePerformanceTests: XCTestCase {
    @MainActor func testSecondOpenOf1500PagesRestoresAllRowsWithoutParsingPDF() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("synthetic-ledger.pdf")
        let db = root.appendingPathComponent("isolated.sqlite")
        let pages = Array(1...1500)
        let streams = pages.map { number in
            let text = number == 912 ? "ledger cobalt marker 912" : "ledger row number \(number)"
            return RawLayoutFixture.textPage([(40, 515, 12, text)])
        }
        try RawLayoutFixture.data(streams: streams).write(to: url)
        func open() throws -> PDFController {
            let (doc, lease) = try DocumentFileStore.open(url)
            let controller = PDFController(document: doc, name: "synthetic-ledger.pdf", undo: UndoManager(), lease: lease)
            controller.session.workspaceStore = WorkspaceStore(url: db)
            return controller
        }
        func probe() async throws -> (hits: [DocumentChunk], parsed: Int, restored: Int, commits: Int, elapsed: Double) {
            let start = ProcessInfo.processInfo.systemUptime
            let controller = try open()
            defer { controller.closeSession() }
            let hits = try await controller.retrieve("cobalt marker", pages: pages, top: 3).map(\.chunk)
            return (hits, await controller.session.knowledge.parsedPageCount,
                    await controller.session.knowledge.restoredPageCount, await controller.session.workspaceStore.committedPageTransactions,
                    ProcessInfo.processInfo.systemUptime - start)
        }
        let cold = try await probe()
        let warm = try await probe()
        XCTAssertTrue(cold.hits.contains { $0.pageNumber == 912 && $0.text.contains("cobalt") })
        XCTAssertEqual(cold.parsed, 1500)
        XCTAssertEqual(cold.restored, 0)
        XCTAssertEqual(cold.commits, 47)
        XCTAssertEqual(warm.hits, cold.hits)
        XCTAssertEqual(warm.parsed, 0)
        XCTAssertEqual(warm.restored, 1500)
        XCTAssertEqual(warm.commits, 0)
        print(String(format: "NovaPDF real SQLite 1500-page open+search: cold %.3fs, warm %.3fs; cold parsed %d, warm parsed %d/restored %d; page commits %d cold/%d warm",
                     cold.elapsed, warm.elapsed, cold.parsed, warm.parsed, warm.restored, cold.commits, warm.commits))
    }
}
