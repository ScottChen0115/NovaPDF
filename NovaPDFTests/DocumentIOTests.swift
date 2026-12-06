import PDFKit
import XCTest
@testable import NovaPDF

final class DocumentIOTests: XCTestCase {
    @MainActor func testExternalReplacementAndFailedReadPreserveOpenGeneration() async throws {
        let file = DocumentFixture.url(), output = DocumentFixture.url(), replacement = DocumentFixture.url()
        defer { for url in [file, output, replacement] { try? FileManager.default.removeItem(at: url) } }
        try DocumentFixture.write(to: file, pages: 3)
        let document = WorkspaceDocument()
        defer { document.close() }
        try document.read(from: file, ofType: "PDF 文档")
        document.makeWindowControllers()
        let pdf = try XCTUnwrap((document.windowControllers.first as? WorkspaceWindow)?.pdf)
        let source = try XCTUnwrap(pdf.session.source(for: pdf.page(3)))
        try DocumentFixture.write(to: replacement, pages: 1)
        _ = try FileManager.default.replaceItemAt(file, withItemAt: replacement)
        XCTAssertEqual(PDFDocument(url: file)?.pageCount, 1)
        XCTAssertTrue(try XCTUnwrap(pdf.page(3).string).contains("Page 3"))
        let matches = await pdf.session.searchWorker.search("Page 3", in: source)
        XCTAssertEqual(matches.count, 2)
        try Data("not a PDF".utf8).write(to: file, options: .atomic)
        XCTAssertThrowsError(try document.read(from: file, ofType: "PDF 文档"))
        XCTAssertThrowsError(try document.write(to: file.appendingPathComponent("invalid.pdf"), ofType: "PDF 文档"))
        XCTAssertEqual(try Data(contentsOf: file), Data("not a PDF".utf8))
        try document.write(to: output, ofType: "PDF 文档")
        XCTAssertEqual(PDFDocument(url: output)?.pageCount, 3)
    }

    @MainActor func testEncryptedLeaseRemainsLockedAndUnlockAllowsInMemoryPreview() async throws {
        let file = DocumentFixture.url(), output = DocumentFixture.url()
        defer { for url in [file, output] { try? FileManager.default.removeItem(at: url) } }
        let original = FieldGuide.make()
        XCTAssertTrue(original.write(to: file, withOptions: [.ownerPasswordOption: "fixture-owner", .userPasswordOption: "fixture-reader"]))
        let document = WorkspaceDocument()
        defer { document.close() }
        try document.read(from: file, ofType: "PDF 文档")
        document.makeWindowControllers()
        let pdf = try XCTUnwrap((document.windowControllers.first as? WorkspaceWindow)?.pdf)
        XCTAssertTrue(pdf.isLocked)
        XCTAssertThrowsError(try document.write(to: output, ofType: "PDF 文档"))
        XCTAssertFalse(pdf.unlock(password: "wrong"))
        XCTAssertTrue(pdf.unlock(password: "fixture-owner"))
        let lease = try XCTUnwrap(pdf.session.lease)
        XCTAssertEqual(PDFDocument(url: lease.url)?.isLocked, true)
        let first = try pdf.page(1)
        guard case .memory = pdf.session.source(for: first) else { return XCTFail("Unlocked previews must stay in memory") }
        let thumbnail = await pdf.session.previews.image(for: first, session: pdf.session)
        XCTAssertNotNil(thumbnail)
        try document.write(to: output, ofType: "PDF 文档")
        let copy = try XCTUnwrap(PDFDocument(url: output))
        XCTAssertTrue(copy.isLocked)
        XCTAssertTrue(copy.unlock(withPassword: "fixture-reader"))
        XCTAssertEqual(copy.pageCount, original.pageCount)
    }

    @MainActor func testUntitledDocumentAndDataReadSaveAsEditablePDF() throws {
        let doc = WorkspaceDocument(), reread = WorkspaceDocument()
        defer { doc.close(); reread.close() }
        doc.makeWindowControllers()
        let pdf = try XCTUnwrap((doc.windowControllers.first as? WorkspaceWindow)?.pdf)
        let p = try pdf.page(1)
        _ = try pdf.note(on: p, at: CGPoint(x: 30, y: 40), text: "保留备注", type: .text)
        let data = try doc.data(ofType: "PDF 文档")
        try reread.read(from: data, ofType: "PDF 文档")
        let output = DocumentFixture.url()
        defer { try? FileManager.default.removeItem(at: output) }
        try reread.write(to: output, ofType: "PDF 文档")
        XCTAssertTrue(PDFDocument(url: output)?.page(at: 0)?.annotations.contains { $0.contents == "保留备注" } == true)
    }
}

extension DocumentIOTests {
    @MainActor func testSaveAsAndRevertThroughDocumentWindow() async throws {
        let file = DocumentFixture.url(), saved = DocumentFixture.url()
        defer { for url in [file, saved] { try? FileManager.default.removeItem(at: url) } }
        try DocumentFixture.write(to: file, pages: 2)
        let doc = try WorkspaceDocument(contentsOf: file, ofType: "PDF 文档")
        defer { doc.close() }
        doc.makeWindowControllers()
        let original = try XCTUnwrap((doc.windowControllers.first as? WorkspaceWindow)?.pdf)
        _ = try original.note(on: original.page(2), at: CGPoint(x: 25, y: 80), text: "保留", type: .text)
        try await doc.save(to: saved, ofType: "PDF 文档", for: .saveAsOperation)
        XCTAssertEqual(doc.fileURL?.standardizedFileURL, saved.standardizedFileURL)
        let copy = try XCTUnwrap(PDFDocument(url: saved))
        XCTAssertTrue(copy.page(at: 1)?.annotations.contains { $0.contents == "保留" } == true)
        XCTAssertTrue(PDFDocument(url: file)?.page(at: 1)?.annotations.isEmpty == true)
        _ = try original.note(on: original.page(1), at: CGPoint(x: 30, y: 80), text: "撤回", type: .text)
        try doc.revert(toContentsOf: saved, ofType: "PDF 文档")
        XCTAssertEqual(doc.windowControllers.count, 1)
        let restored = try XCTUnwrap((doc.windowControllers.first as? WorkspaceWindow)?.pdf)
        XCTAssertFalse(original === restored)
        XCTAssertFalse(restored.undo.canUndo)
        XCTAssertTrue(try restored.page(1).annotations.isEmpty)
        XCTAssertTrue(try restored.page(2).annotations.contains { $0.contents == "保留" })
    }
}

extension DocumentIOTests {
    @MainActor func testSaveRebasesEditedAndUntitledPagesWithoutChangingIdentity() async throws {
        let doc = WorkspaceDocument()
        let output = DocumentFixture.url()
        defer { doc.close(); try? FileManager.default.removeItem(at: output) }
        doc.makeWindowControllers()
        let pdf = try XCTUnwrap((doc.windowControllers.first as? WorkspaceWindow)?.pdf)
        let page = try pdf.page(2)
        _ = try pdf.note(on: page, at: .zero, text: "备注", type: .text)
        let record = pdf.session.record(for: page)
        let revision = record.revision
        try await doc.save(to: output, ofType: "PDF 文档", for: .saveAsOperation)
        guard case let .file(lease, index) = pdf.session.source(for: page) else { return XCTFail("尚未切换至磁盘") }
        XCTAssertEqual(index, 1)
        XCTAssertEqual(pdf.session.record(for: page).id, record.id)
        XCTAssertEqual(record.revision, revision)
        try pdf.organize("move", numbers: [2], destination: 1)
        try await doc.save(to: output, ofType: "PDF 文档", for: .saveOperation)
        guard case let .file(next, 0) = pdf.session.searchSource(at: 0) else { return XCTFail("页序错误") }
        XCTAssertFalse(next === lease)
        XCTAssertEqual(PDFDocument(url: next.url)?.page(at: 0)?.annotations.first?.contents, "备注")
    }
}
