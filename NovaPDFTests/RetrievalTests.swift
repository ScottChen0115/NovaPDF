import PDFKit
import XCTest
@testable import NovaPDF

final class RetrievalTests: XCTestCase {
    func testChunkLengthsAndOverlap() {
        let text = String(repeating: "面向文档的知识检索与定位。 Background research and evidence.\n\n", count: 28)
        let chunks = DocumentKnowledgeIndex.chunks(text, on: 9)
        XCTAssertGreaterThan(chunks.count, 2)
        XCTAssertTrue(chunks.allSatisfy { $0.pageNumber == 9 && $0.text.count <= 540 })
        let pair = zip(chunks, chunks.dropFirst())
        XCTAssertTrue(pair.allSatisfy { $1.text.contains($0.text.suffix(45).trimmingCharacters(in: .whitespacesAndNewlines)) })
    }

    func testMixedRankingRangeChangeAndCancellation() async throws {
        let index = DocumentKnowledgeIndex(semantic: false)
        let initial = DocumentKnowledgeIndex.Stamp(order: 0, page: 0)
        let edited = DocumentKnowledgeIndex.Stamp(order: 0, page: 1)
        try await index.store("量子计算与量子纠错 quantum quantum error correction", on: 1, stamp: initial)
        try await index.store("研究背景：量子材料。 Quantum materials and physics.", on: 2, stamp: initial)
        let hit = try await index.search("量子纠错 quantum error correction", stamps: [1: initial, 2: initial])
        XCTAssertEqual(hit.first?.chunk.pageNumber, 1)
        XCTAssertGreaterThan(hit.first?.score ?? 0, hit.last?.score ?? 0)
        let filtered = try await index.search("quantum", stamps: [2: initial])
        XCTAssertEqual(filtered.map(\.chunk.pageNumber), [2])
        let stale = try await index.search("quantum", stamps: [1: edited])
        XCTAssertTrue(stale.isEmpty)
        let job = Task {
            try await Task.sleep(for: .milliseconds(30))
            try await index.store("cancelled text", on: 1, stamp: edited)
        }
        job.cancel()
        do { try await job.value; XCTFail("Expected cancellation") } catch is CancellationError {}
        let missing = await index.needsPage(1, stamp: edited)
        XCTAssertTrue(missing)
        try await index.store("Bayesian inference", on: 1, stamp: edited)
        let new = try await index.search("inference", stamps: [1: edited])
        XCTAssertEqual(new.first?.chunk.pageNumber, 1)
    }

    @MainActor func testSnapshotIndexInvalidatesAfterPageReorderAndUndo() async throws {
        let url = DocumentFixture.url()
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentFixture.write(to: url, pages: 3)
        let (doc, lease) = try DocumentFileStore.open(url)
        let pdf = PDFController(document: doc, name: "fixture", undo: UndoManager(), lease: lease)
        defer { pdf.closeSession() }
        let initial = try await pdf.retrieve("Page 3", pages: [1, 2, 3], top: 12)
        XCTAssertTrue(initial.contains { $0.chunk.pageNumber == 3 && $0.chunk.text.contains("Page 3") })
        try pdf.organize("move", numbers: [3], destination: 1)
        let moved = try await pdf.retrieve("Page 3", pages: [1], top: 12)
        XCTAssertTrue(moved.contains { $0.chunk.pageNumber == 1 && $0.chunk.text.contains("Page 3") })
        pdf.undo.undo()
        let undone = try await pdf.retrieve("Page 3", pages: [1], top: 12)
        XCTAssertFalse(undone.contains { $0.chunk.text.contains("Page 3") })
    }
}
