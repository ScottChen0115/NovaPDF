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

    @MainActor func testPreviouslyCapturedSelectionIsRefusedAfterMasking() throws {
        let pdf = PDFController(document: try makeSensitiveFixture(), name: "test.pdf", undo: UndoManager())
        defer { pdf.closeSession() }
        let page = try pdf.page(1)
        let selection = try pdf.exactSelection("CONFIDENTIAL_SECRET_9981", on: page)
        XCTAssertEqual(pdf.safeSelectionText(selection), "CONFIDENTIAL_SECRET_9981")
        XCTAssertEqual(try pdf.markRedactions(matching: "CONFIDENTIAL_SECRET_9981"), 1)
        XCTAssertNil(pdf.safeSelectionText(selection))
        let publicText = try pdf.exactSelection("Public header", on: page)
        XCTAssertEqual(pdf.safeSelectionText(publicText), "Public header")
    }

    @MainActor func testNewlyProtectedGeometryDropsPreviouslyCapturedChatAndToolPayloads() throws {
        let pdf = PDFController(document: try makeSensitiveFixture(), name: "test.pdf", undo: UndoManager())
        defer { pdf.closeSession() }
        let agent = AgentSession(pdf: pdf)
        let secret = "CONFIDENTIAL_SECRET_9981"
        agent.history.append(.init(role: "tool", content: secret))
        agent.rows.append(.init(isUser: false, text: secret))
        _ = try pdf.markRedactions(matching: secret)
        XCTAssertTrue(agent.rows.isEmpty)
        XCTAssertEqual(agent.history.map(\.role), ["system"])
        agent.history.append(.init(role: "assistant", content: "Public header"))
        _ = try pdf.markRedactions(matching: "Public header")
        XCTAssertEqual(agent.history.map(\.role), ["system"])
    }

    @MainActor func testRedactionQuarantinesStoredHistoryAndLinkedTabContext() async throws {
        let source = DocumentFixture.url(), linkedURL = DocumentFixture.url()
        let database = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer {
            for url in [source, linkedURL, database] { try? FileManager.default.removeItem(at: url) }
        }
        try FileManager.default.createDirectory(at: database, withIntermediateDirectories: true)
        try XCTUnwrap(try makeSensitiveFixture().dataRepresentation()).write(to: source)
        try DocumentFixture.write(to: linkedURL, pages: 1)
        let (document, lease) = try DocumentFileStore.open(source)
        let pdf = PDFController(document: document, name: "Private.pdf", undo: UndoManager(), lease: lease)
        let store = WorkspaceStore(url: database.appendingPathComponent("chat.sqlite"))
        pdf.session.workspaceStore = store
        defer { pdf.closeSession() }

        let linked = try await pdf.project.attach(linkedURL)
        let secret = "CONFIDENTIAL_SECRET_9981"
        let config = try APIConfiguration(base: "https://example.invalid", model: "fixture", key: "key")
        let agent = AgentSession(pdf: pdf) { _, history, _, _, update in
            let prompt = try XCTUnwrap(history.last?.content)
            if prompt.hasPrefix("After protection") {
                XCTAssertEqual(history.map(\.role), ["system", "user"])
                XCTAssertFalse(history.contains { $0.content.contains(secret) || $0.jpeg != nil })
                XCTAssertTrue(prompt.contains("Private.pdf")) // Explicit reference still authorized.
                await update("Sanitized joint result", "")
                return .assistant("Sanitized joint result", thinking: "", calls: [])
            }
            if prompt.hasPrefix("Before protection") { XCTAssertTrue(prompt.contains(secret)) }
            await update(secret, "Before: " + secret)
            return .assistant(secret, thinking: secret, calls: [])
        }
        let root = WorkspaceMention(documentID: nil, scope: .pages(1...1), title: "Private.pdf · p.1")
        agent.start("Primary conversation", config: config)
        try await waitForRedactionTest { agent.storedChats.count == 1 }
        let old = try XCTUnwrap(agent.storedChats.first)
        XCTAssertTrue(old.turns.contains { $0.text.contains(secret) })

        pdf.switchProjectTab(linked.id)
        agent.start("Before protection", config: config, mentions: [root])
        try await waitForRedactionTest { !agent.busy }
        let linkedThread = agent.threadID
        XCTAssertTrue(agent.rows.contains { $0.text.contains(secret) })
        agent.input = secret

        pdf.switchProjectTab(nil)
        XCTAssertEqual(try pdf.markRedactions(matching: secret), 1)
        XCTAssertTrue(agent.storedChats.isEmpty)
        XCTAssertTrue(agent.rows.isEmpty)
        let fingerprint = try DocumentFingerprint.file(lease.url)
        var remaining = try await store.chats(document: fingerprint)
        for _ in 0..<300 where !remaining.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
            remaining = try await store.chats(document: fingerprint)
        }
        XCTAssertTrue(remaining.isEmpty)
        await agent.refreshHistory()
        agent.openHistory(old)
        XCTAssertTrue(agent.rows.isEmpty)

        pdf.switchProjectTab(linked.id)
        XCTAssertEqual(agent.threadID, linkedThread)
        XCTAssertTrue(agent.input.isEmpty)
        XCTAssertTrue(agent.rows.isEmpty)
        XCTAssertEqual(agent.history.map(\.role), ["system"])
        XCTAssertTrue(agent.notice?.contains("已自动隔离清空") == true)
        agent.start("After protection", config: config, mentions: [root])
        try await waitForRedactionTest { !agent.busy }
        XCTAssertEqual(agent.rows.last?.text, "Sanitized joint result")
    }

    @MainActor func testLaterProtectionQuarantinesCurrentAndEarlierSavedGenerations() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = directory.appendingPathComponent("private.pdf"), database = directory.appendingPathComponent("cache.sqlite")
        let first = "first-sensitive@example.invalid", second = "second-sensitive@example.invalid"
        let pages = [first, second].map { RawLayoutFixture.textPage([(48, 610, 13, "Email: \($0)")]) }
        try RawLayoutFixture.data(streams: pages).write(to: source)
        let (document, lease) = try DocumentFileStore.open(source)
        let pdf = PDFController(document: document, name: "private.pdf", undo: UndoManager(), lease: lease)
        defer { pdf.closeSession() }
        let store = WorkspaceStore(url: database)
        pdf.session.workspaceStore = store

        @MainActor func saveGeneration(named name: String) throws -> DocumentFingerprint {
            let url = directory.appendingPathComponent(name)
            try XCTUnwrap(pdf.document.dataRepresentation()).write(to: url)
            let snapshot = try SnapshotLease(copying: url)
            pdf.session.rotateSnapshot(snapshot)
            return try DocumentFingerprint.file(snapshot.url)
        }

        let firstReport = try await PrivacyPlaybook.scanAndStage(in: pdf, pages: 1...1)
        XCTAssertEqual(firstReport.proposedCount, 1)
        try pdf.stagedDiff.acceptCurrent(in: pdf)
        XCTAssertTrue(pdf.session.sensitiveEdits)

        let older = try saveGeneration(named: "older.pdf")
        _ = try await pdf.retrieve("Email", pages: [2], top: 2)
        let cachedOlder = try await store.page(2, document: older, revision: 0)
        XCTAssertTrue(cachedOlder?.contains { $0.text.contains(second) } == true)

        try pdf.organize("rotate_cw", numbers: [1])
        let latest = try saveGeneration(named: "latest.pdf")
        XCTAssertNotEqual(older, latest)
        _ = try await pdf.retrieve("Email", pages: [2], top: 2)
        let cachedLatest = try await store.page(2, document: latest, revision: 0)
        XCTAssertTrue(cachedLatest?.contains { $0.text.contains(second) } == true)

        let secondReport = try await PrivacyPlaybook.scanAndStage(in: pdf, pages: 2...2)
        XCTAssertEqual(secondReport.proposedCount, 1)
        try pdf.stagedDiff.acceptCurrent(in: pdf)

        // A separate reader doesn't share the writer's in-memory denylist.
        let reopened = WorkspaceStore(url: database)
        var oldPage = try await reopened.page(2, document: older, revision: 0)
        var newPage = try await reopened.page(2, document: latest, revision: 0)
        for _ in 0..<300 where oldPage != nil || newPage != nil {
            try await Task.sleep(for: .milliseconds(10))
            oldPage = try await reopened.page(2, document: older, revision: 0)
            newPage = try await reopened.page(2, document: latest, revision: 0)
        }
        XCTAssertNil(oldPage)
        XCTAssertNil(newPage)

        // A queued writer holding the old SQLite epoch cannot resurrect either copy.
        let generation = await store.generation()
        for fingerprint in [older, latest] {
            try await store.register(fingerprint, name: "stale", pageCount: 2, generation: generation)
            try await store.storePage(try XCTUnwrap(cachedLatest), document: fingerprint, page: 2,
                                      revision: 0, generation: generation)
            let reinserted = try await reopened.page(2, document: fingerprint, revision: 0)
            XCTAssertNil(reinserted)
        }
        let sensitiveBytes = Data(second.utf8)
        let wal = URL(fileURLWithPath: database.path + "-wal")
        XCTAssertNil(try Data(contentsOf: database).range(of: sensitiveBytes))
        if FileManager.default.fileExists(atPath: wal.path) {
            XCTAssertNil(try Data(contentsOf: wal).range(of: sensitiveBytes))
        }
    }

    @MainActor private func waitForRedactionTest(_ predicate: () -> Bool) async throws {
        for _ in 0..<300 where !predicate() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(predicate(), "Timed out waiting for chat state.")
    }

    @MainActor func testCoveredFreeTextCannotReappearInKnowledge() throws {
        let pdf = PDFController(document: try makeSensitiveFixture(), name: "test.pdf", undo: UndoManager())
        defer { pdf.closeSession() }
        let page = try pdf.page(1)
        let selection = try pdf.exactSelection("CONFIDENTIAL_SECRET_9981", on: page)
        let note = PDFAnnotation(bounds: selection.bounds(for: page), forType: .freeText, withProperties: nil)
        note.contents = "PRIVATE_OVERLAID_VALUE"
        page.addAnnotation(note)
        XCTAssertTrue(PageWorker.extractSanitizedText(from: page).contains("PRIVATE_OVERLAID_VALUE"))
        _ = try pdf.markRedactions(matching: "CONFIDENTIAL_SECRET_9981")
        let text = PageWorker.extractSanitizedText(from: page)
        XCTAssertFalse(text.contains("PRIVATE_OVERLAID_VALUE"))
        XCTAssertFalse(text.contains("CONFIDENTIAL_SECRET_9981"))
        XCTAssertTrue(text.contains("Public header"))
    }

    @MainActor func testSanitizedPreviewPreservesHiddenAnnotationFlag() throws {
        let pdf = PDFController(document: try makeSensitiveFixture(), name: "test.pdf", undo: UndoManager())
        defer { pdf.closeSession() }
        _ = try pdf.markRedactions(matching: "CONFIDENTIAL_SECRET_9981")
        let page = try pdf.page(1)
        let redaction = try XCTUnwrap(page.annotations.first(where: \.isRedaction))
        redaction.shouldDisplay = false
        _ = try PageRendering.sanitizedImage(page, scale: 1)
        XCTAssertFalse(redaction.shouldDisplay)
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
        // Page 1 must have zero extractable secret text and zero leftover annotations,
        // while preserving untouched non-secret vector text on the same page!
        let p1 = try XCTUnwrap(reopened.page(at: 0))
        XCTAssertFalse((p1.string ?? "").contains("CONFIDENTIAL_SECRET_9981"))
        XCTAssertTrue((p1.string ?? "").contains("Public header on page 1"))
        XCTAssertEqual(report.selectiveVectorRedactedPageCount, 1)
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

    @MainActor func testPendingRedactionsAreSanitizedInKnowledgeTextOCRAndPageVision() throws {
        let doc = try makeSensitiveFixture()
        let pdf = PDFController(document: doc, name: "机密合同.pdf", undo: UndoManager())
        _ = try pdf.markRedactions(matching: "CONFIDENTIAL_SECRET_9981")

        let page1 = try pdf.page(1)
        let sanitizedText = PageWorker.extractSanitizedText(from: page1)
        XCTAssertFalse(sanitizedText.contains("CONFIDENTIAL_SECRET_9981"))
        XCTAssertTrue(sanitizedText.contains("[已脱敏]"))
        XCTAssertTrue(sanitizedText.contains("Public header on page 1"))

        let bitmap = try PageRendering.sanitizedImage(page1, scale: 2)
        let (box, transform) = try PageRendering.geometry(page1)
        let ocrText = try PageRendering.recognizeBitmap(bitmap, box: box, transform: transform).map(\.text).joined(separator: "\n")
        XCTAssertFalse(ocrText.contains("CONFIDENTIAL_SECRET_9981"))
        XCTAssertFalse(try PageVision.jpeg(page1, crop: nil).isEmpty)

        // Mask + FreeText inline replacement keeps the page searchable with the replacement text.
        _ = try pdf.replacePDFText(pageNumber: 2, target: "Public vector text", replacement: "Updated clause", all: false)
        let page2Text = PageWorker.extractSanitizedText(from: try pdf.page(2))
        XCTAssertFalse(page2Text.contains("Public vector text"))
        XCTAssertTrue(page2Text.contains("Updated clause"))
    }
}
