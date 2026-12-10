import CryptoKit
import PDFKit
import XCTest
@testable import NovaPDF

final class WorkspaceStoreTests: XCTestCase {
    private func directory() throws -> URL {
        let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func chunk(_ text: String = "Vector search") -> WorkspaceChunk {
        WorkspaceChunk(index: 0, kind: "paragraph", bounds: CGRect(x: 1, y: 2, width: 3, height: 4),
                       text: text, terms: ["search": 1, "vector": 1], vector: [0.6, 0.8], language: "en")
    }

    func testStreamedDigestIncludesEveryBlockAndTail() throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("large")
        let block = Data(repeating: 0x51, count: 1024 * 1024)
        try Data().write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        var expected = SHA256()
        for _ in 0..<100 {
            try handle.write(contentsOf: block)
            expected.update(data: block)
        }
        let tail = Data([9, 6, 3])
        try handle.write(contentsOf: tail)
        expected.update(data: tail)
        try handle.close()
        let start = ProcessInfo.processInfo.systemUptime
        let first = try DocumentFingerprint.file(url)
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        print(String(format: "NovaPDF SHA256 100 MiB + 3 bytes (warm disk): %.2f ms", elapsed * 1000))
        XCTAssertEqual(first.hash, expected.finalize().map { String(format: "%02x", $0) }.joined())
        let editor = try FileHandle(forWritingTo: url)
        try editor.seek(toOffset: 9 * 1024 * 1024 + 1)
        try editor.write(contentsOf: Data([0]))
        try editor.close()
        XCTAssertNotEqual(first, try DocumentFingerprint.file(url))
    }

    func testDiskStoreRoundTripsVectorAndEmptyPage() async throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = folder.appendingPathComponent("store.sqlite")
        let store = WorkspaceStore(url: db), fingerprint = DocumentFingerprint(hash: "roundtrip")
        let generation = await store.generation()
        let first = chunk()
        try await store.register(fingerprint, name: "fixture.pdf", pageCount: 2, generation: generation)
        try await store.storePage([first], document: fingerprint, page: 1, revision: 4, generation: generation)
        try await store.storePage([], document: fingerprint, page: 2, revision: 0, generation: generation)
        let reopened = WorkspaceStore(url: db)
        let stored = try await reopened.page(1, document: fingerprint, revision: 4)
        XCTAssertEqual(stored, [first])
        let vector = try XCTUnwrap(stored?.first?.vector)
        XCTAssertEqual(vector.reduce(Float.zero) { $0 + $1 * $1 }, 1, accuracy: 0.0001)
        let empty = try await reopened.page(2, document: fingerprint, revision: 0)
        XCTAssertEqual(empty, [])
    }

    func testBatchRoundTripsAndRollsBackFailedRewrite() async throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = folder.appendingPathComponent("batch.sqlite")
        let store = WorkspaceStore(url: db), fingerprint = DocumentFingerprint(hash: "batch")
        let generation = await store.generation()
        let first = chunk("First"), last = chunk("Last")
        try await store.register(fingerprint, name: "batch.pdf", pageCount: 4, generation: generation)
        try await store.storePages([(1, 4, [first]), (2, 1, []), (3, 5, [last])],
                                   document: fingerprint, generation: generation)
        try await store.storePages([], document: fingerprint, generation: generation)
        do {
            // Page 1 has already been replaced when the duplicate index in page 4 fails.
            try await store.storePages([(1, 8, [last]), (4, 8, [first, last])],
                                       document: fingerprint, generation: generation)
            XCTFail("Duplicate chunk index must abort the entire batch")
        } catch let error as WorkspaceStoreError {
            XCTAssertEqual(error.operation, "write")
        }
        let commits = await store.committedPageTransactions
        XCTAssertEqual(commits, 1)
        let reopened = WorkspaceStore(url: db)
        let old = try await reopened.page(1, document: fingerprint, revision: 4)
        let empty = try await reopened.page(2, document: fingerprint, revision: 1)
        let tail = try await reopened.page(3, document: fingerprint, revision: 5)
        let failedRewrite = try await reopened.page(1, document: fingerprint, revision: 8)
        let failedInsert = try await reopened.page(4, document: fingerprint, revision: 8)
        XCTAssertEqual(old, [first])
        XCTAssertEqual(empty, [])
        XCTAssertEqual(tail, [last])
        XCTAssertNil(failedRewrite)
        XCTAssertNil(failedInsert)
        try await store.storePages([(4, 8, [last])], document: fingerprint, generation: generation)
        let retry = try await reopened.page(4, document: fingerprint, revision: 8)
        XCTAssertEqual(retry, [last])
    }

    func testCancelledBatchDoesNotCommit() async throws {
        let store = WorkspaceStore(url: nil), fingerprint = DocumentFingerprint(hash: "cancelled")
        let generation = await store.generation()
        let first = chunk()
        try await store.register(fingerprint, name: "cancelled.pdf", pageCount: 2, generation: generation)
        let queued = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await store.storePages([(1, 0, [first]), (2, 0, [])], document: fingerprint, generation: generation)
        }
        do {
            try await queued.value
            XCTFail("A cancelled batch must not persist")
        } catch is CancellationError {}
        let firstPage = try await store.page(1, document: fingerprint, revision: 0)
        let emptyPage = try await store.page(2, document: fingerprint, revision: 0)
        let commits = await store.committedPageTransactions
        XCTAssertNil(firstPage)
        XCTAssertNil(emptyPage)
        XCTAssertEqual(commits, 0)
    }

    func testChangedPageDoesNotInvalidateOtherPages() async throws {
        let store = WorkspaceStore(url: nil), fingerprint = DocumentFingerprint(hash: "revision")
        let generation = await store.generation()
        try await store.register(fingerprint, name: "pages.pdf", pageCount: 2, generation: generation)
        try await store.storePage([chunk("Before")], document: fingerprint, page: 1, revision: 0, generation: generation)
        try await store.storePage([chunk("Unchanged")], document: fingerprint, page: 2, revision: 0, generation: generation)
        let miss = try await store.page(1, document: fingerprint, revision: 1)
        XCTAssertNil(miss)
        try await store.storePage([chunk("After")], document: fingerprint, page: 1, revision: 1, generation: generation)
        let stale = try await store.page(1, document: fingerprint, revision: 0)
        let updated = try await store.page(1, document: fingerprint, revision: 1)
        let unchanged = try await store.page(2, document: fingerprint, revision: 0)
        XCTAssertNil(stale)
        XCTAssertEqual(updated?.first?.text, "After")
        XCTAssertEqual(unchanged?.first?.text, "Unchanged")
    }

    @MainActor func testNewControllerRestoresWithoutReparsingPDF() async throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("fixture.pdf"), db = folder.appendingPathComponent("store.sqlite")
        try DocumentFixture.write(to: url, pages: 2)
        let (originalDocument, originalLease) = try DocumentFileStore.open(url)
        let original = PDFController(document: originalDocument, name: "fixture.pdf", undo: UndoManager(), lease: originalLease)
        original.session.workspaceStore = WorkspaceStore(url: db)
        let first = try await original.retrieve("Page 2", pages: [2], top: 4)
        let firstParse = await original.session.knowledge.parsedPageCount
        XCTAssertEqual(firstParse, 1)
        original.closeSession()
        let (document, lease) = try DocumentFileStore.open(url)
        let reopened = PDFController(document: document, name: "fixture.pdf", undo: UndoManager(), lease: lease)
        reopened.session.workspaceStore = WorkspaceStore(url: db)
        defer { reopened.closeSession() }
        let second = try await reopened.retrieve("Page 2", pages: [2], top: 4)
        XCTAssertEqual(first.map(\.chunk), second.map(\.chunk))
        XCTAssertFalse(second.isEmpty)
        let parsed = await reopened.session.knowledge.parsedPageCount
        let restored = await reopened.session.knowledge.restoredPageCount
        XCTAssertEqual(parsed, 0)
        XCTAssertEqual(restored, 1)
    }

    @MainActor func testSavedRedactionNeverReachesSQLiteInClearText() async throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("redacted.pdf")
        try DocumentFixture.write(to: url, pages: 2) { page in
            guard page == 0 else { return "" }
            return "/Annots [<< /Type /Annot /Subtype /Square /Rect [28 731 396 755] /NovaRole (redaction) >>]"
        }
        let (document, lease) = try DocumentFileStore.open(url)
        let pdf = PDFController(document: document, name: "redacted.pdf", undo: UndoManager(), lease: lease)
        let store = WorkspaceStore(url: folder.appendingPathComponent("store.sqlite"))
        pdf.session.workspaceStore = store
        defer { pdf.closeSession() }
        XCTAssertTrue(try pdf.page(1).annotations.contains(where: \.isRedaction))
        _ = try await pdf.retrieve("Column", pages: [1, 2], top: 12)
        let fingerprint = try DocumentFingerprint.file(url)
        let cached = try await store.page(1, document: fingerprint, revision: 0)
        let text = try XCTUnwrap(cached).map(\.text).joined(separator: "\n")
        XCTAssertFalse(text.contains("Page 1"))
        XCTAssertTrue(text.contains("[已脱敏]"))
        let chat = await pdf.session.chatDocument()
        XCTAssertNil(chat)
    }

    func testQuarantineDeletesSensitiveIndexAndChatAndBlocksQueuedWrites() async throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = folder.appendingPathComponent("store.sqlite")
        let store = WorkspaceStore(url: db), fingerprint = DocumentFingerprint(hash: "privacy")
        let generation = await store.generation()
        let secret = "PRIVATE_TEST_SECRET_654"
        let chat = WorkspaceChat(id: UUID(), title: secret, turns: [.init(user: true, text: secret)], updated: Date(timeIntervalSince1970: 1_800_000_000))
        try await store.register(fingerprint, name: "doc.pdf", pageCount: 1, generation: generation)
        try await store.storeChat(chat, document: fingerprint, generation: generation)
        try await store.storePage([chunk(secret)], document: fingerprint, page: 1, revision: 0, generation: generation)
        try await store.quarantine(fingerprint)
        try await store.register(fingerprint, name: "doc.pdf", pageCount: 1, generation: generation)
        try await store.storePage([chunk(secret)], document: fingerprint, page: 1, revision: 0, generation: generation)
        try await store.storeChat(chat, document: fingerprint, generation: generation)
        try await store.storePages([(1, 0, [chunk(secret)]), (2, 0, [])],
                                   document: fingerprint, generation: generation)
        let commits = await store.committedPageTransactions
        XCTAssertEqual(commits, 1)
        let messages = try await store.chats(document: fingerprint)
        let matches = try await store.page(1, document: fingerprint, revision: 0)
        XCTAssertTrue(messages.isEmpty)
        XCTAssertNil(matches)
        for suffix in ["", "-wal", "-shm"] {
            let url = URL(fileURLWithPath: db.path + suffix)
            if let bytes = try? Data(contentsOf: url) { XCTAssertNil(bytes.range(of: Data(secret.utf8))) }
        }
    }

    func testClearKeepsDatabaseWritableAndRejectsOldGeneration() async throws {
        let store = WorkspaceStore(url: nil), fingerprint = DocumentFingerprint(hash: "clear")
        let generation = await store.generation()
        let chat = WorkspaceChat(id: UUID(), title: "Title", turns: [.init(user: true, text: "Question")], updated: Date(timeIntervalSince1970: 1_800_000_000))
        try await store.register(fingerprint, name: "doc.pdf", pageCount: 1, generation: generation)
        try await store.storeChat(chat, document: fingerprint, generation: generation)
        try await store.storePage([chunk()], document: fingerprint, page: 1, revision: 0, generation: generation)
        let before = try await store.chats(document: fingerprint)
        XCTAssertEqual(before, [chat])
        try await store.clearAllCache()
        try await store.register(fingerprint, name: "doc.pdf", pageCount: 1, generation: generation)
        let messages = try await store.chats(document: fingerprint)
        let cached = try await store.page(1, document: fingerprint, revision: 0)
        XCTAssertTrue(messages.isEmpty)
        XCTAssertNil(cached)
        let next = await store.generation()
        XCTAssertNotEqual(next, generation)
        try await store.register(fingerprint, name: "doc.pdf", pageCount: 1, generation: next)
        try await store.storePages([(1, 0, [chunk()])], document: fingerprint, generation: generation)
        let staleBatch = try await store.page(1, document: fingerprint, revision: 0)
        XCTAssertNil(staleBatch)
        try await store.storeChat(chat, document: fingerprint, generation: next)
        let restored = try await store.chats(document: fingerprint)
        XCTAssertEqual(restored, [chat])
        try await store.removeChat(chat.id, document: fingerprint)
        let removed = try await store.chats(document: fingerprint)
        XCTAssertTrue(removed.isEmpty)
    }
}
