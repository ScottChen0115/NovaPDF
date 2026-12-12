import AppKit
import PDFKit
import XCTest
@testable import NovaPDF

final class InlineEditRoutingTests: XCTestCase {
    func testSmartShortcutOpensEditorWithCanvasTarget() {
        let shortcut = InlineEditShortcut.resolve(key: "k", modifiers: .command)
        XCTAssertEqual(shortcut, .smart)
        XCTAssertEqual(shortcut?.destination(hasTarget: true, typing: false, composing: false, hasStaged: false), .editor)
    }

    func testSmartShortcutWithoutSelectionOpensPalette() {
        XCTAssertEqual(InlineEditShortcut.smart.destination(hasTarget: false, typing: false, composing: false,
                                                            hasStaged: false), .palette)
    }

    func testSmartShortcutDoesNotTakeNativeEditingSelection() {
        XCTAssertEqual(InlineEditShortcut.smart.destination(hasTarget: true, typing: true, composing: false,
                                                            hasStaged: false), .palette)
    }

    func testShiftCommandPAlwaysOpensPaletteOutsideComposition() {
        let shortcut = InlineEditShortcut.resolve(key: "P", modifiers: [.command, .shift, .capsLock])
        XCTAssertEqual(shortcut, .palette)
        XCTAssertEqual(shortcut?.destination(hasTarget: true, typing: true, composing: false, hasStaged: true), .palette)
    }

    func testCommandIUsesExplicitEditorEvenWithoutSelection() {
        let shortcut = InlineEditShortcut.resolve(key: "i", modifiers: .command)
        XCTAssertEqual(shortcut, .inline)
        XCTAssertEqual(shortcut?.destination(hasTarget: false, typing: false, composing: false, hasStaged: false), .editor)
    }

    func testMarkedTextIsNeverIntercepted() {
        for shortcut in [InlineEditShortcut.smart, .inline, .palette, .accept, .reject, .acceptAll, .previous, .next] {
            XCTAssertEqual(shortcut.destination(hasTarget: true, typing: true, composing: true, hasStaged: true), .passthrough)
        }
    }

    func testCommandBackspaceUsesPhysicalKeyWithoutCharactersAndHonorsModifiers() {
        XCTAssertEqual(InlineEditShortcut.resolve(key: nil, modifiers: .command, keyCode: 51), .reject)
        XCTAssertNil(InlineEditShortcut.resolve(key: nil, modifiers: .command, keyCode: 117))
        XCTAssertNil(InlineEditShortcut.resolve(key: "\u{7f}", modifiers: [], keyCode: 51))
        XCTAssertNil(InlineEditShortcut.resolve(key: "\u{7f}", modifiers: [.command, .option], keyCode: 51))
    }

    func testReviewShortcutsOnlyInterceptWithPendingEditsOutsideTextInput() {
        let inputs: [(String, NSEvent.ModifierFlags, InlineEditShortcut)] = [
            ("y", .command, .accept), ("n", .command, .reject), ("Y", [.command, .shift], .acceptAll),
            ("\u{7f}", .command, .reject), ("[", .command, .previous), ("]", .command, .next), ("\u{f700}", .option, .previous),
        ]
        for (key, modifiers, shortcut) in inputs {
            XCTAssertEqual(InlineEditShortcut.resolve(key: key, modifiers: modifiers), shortcut)
            XCTAssertEqual(shortcut.destination(hasTarget: false, typing: false, composing: false,
                                                hasStaged: false), .passthrough)
            XCTAssertEqual(shortcut.destination(hasTarget: false, typing: true, composing: false,
                                                hasStaged: true), .passthrough)
            XCTAssertEqual(shortcut.destination(hasTarget: false, typing: false, composing: false,
                                                hasStaged: true), .stagedReview)
        }
    }

    @MainActor func testMockRewriteStagesExactSelectionUntilExplicitApproval() async throws {
        let pdf = controller()
        let page = try pdf.page(1)
        let selection = try pdf.exactSelection("纸上阅读", on: page)
        let target = try XCTUnwrap(InlineEditTarget.fromSelection(selection))
        let session = InlineEditSession(target: target, revision: pdf.revision)
        session.choose(.rewrite)
        let agent = AgentSession(pdf: pdf) { _, messages, _, tools, update in
            XCTAssertNil(tools)
            XCTAssertTrue(messages.last?.content.contains("纸上阅读") == true)
            await update("重写", "")
            await update("正文", "")
            return .assistant("重写正文", thinking: "", calls: [])
        }
        await session.generate(agent: agent, config: try config())
        XCTAssertNil(session.error)
        XCTAssertEqual(session.preview, "重写正文")
        let hunk = try XCTUnwrap(pdf.stagedDiff.activeHunk)
        XCTAssertEqual(hunk.pageNumber, 1)
        XCTAssertEqual(hunk.anchorRect, target.bounds)
        guard case let .replaceText(rects, old, replacement, _) = hunk.kind else {
            return XCTFail("Expected a text replacement")
        }
        XCTAssertEqual(rects, target.lineRects)
        XCTAssertEqual(old, "纸上阅读")
        XCTAssertEqual(replacement, "重写正文")
        XCTAssertTrue(page.annotations.isEmpty)
        try pdf.stagedDiff.acceptCurrent(in: pdf)
        XCTAssertTrue(pdf.stagedDiff.hunks.isEmpty)
        XCTAssertTrue((try pdf.page(1).string ?? "").contains("重写正文"))
        XCTAssertFalse((try pdf.page(1).string ?? "").contains("纸上阅读"))
        XCTAssertTrue(try pdf.page(1).annotations.filter { $0.novaRole == "mask" }.isEmpty)
        pdf.undo.undo()
        XCTAssertTrue((try pdf.page(1).string ?? "").contains("纸上阅读"))
        XCTAssertFalse((try pdf.page(1).string ?? "").contains("重写正文"))
        XCTAssertTrue(try pdf.page(1).annotations.isEmpty)
    }

    @MainActor func testInlineNoteCanBeAcceptedAtItsPreviewedLocation() async throws {
        let pdf = controller()
        let page = try pdf.page(1)
        let target = try XCTUnwrap(InlineEditTarget.fromSelection(try pdf.exactSelection("纸上阅读", on: page)))
        let editing = InlineEditSession(target: target, revision: pdf.revision)
        editing.choose(.note)
        let agent = AgentSession(pdf: pdf) { _, _, _, _, _ in .assistant("Review note", thinking: "", calls: []) }
        await editing.generate(agent: agent, config: try config())
        let anchor = try XCTUnwrap(pdf.stagedDiff.activeHunk).anchorRect
        XCTAssertEqual(anchor.size, CGSize(width: 22, height: 22))
        XCTAssertTrue(page.annotations.isEmpty)
        try pdf.stagedDiff.acceptCurrent(in: pdf)
        let added = try XCTUnwrap(page.annotations.first { $0.type == "Text" && $0.contents == "Review note" })
        XCTAssertEqual(added.bounds, anchor)
    }

    @MainActor func testMockRewriteForSelectedFreeTextCanBeRejectedWithoutMutation() async throws {
        let pdf = controller()
        let item = pdf.textObject("Original", bounds: CGRect(x: 50, y: 50, width: 150, height: 30), format: .init())
        try pdf.page(1).addAnnotation(item)
        let target = try XCTUnwrap(InlineEditTarget.fromAnnotation(item))
        let session = InlineEditSession(target: target, revision: pdf.revision)
        session.choose(.english)
        let agent = AgentSession(pdf: pdf) { _, _, _, _, _ in .assistant("Rewritten", thinking: "", calls: []) }
        await session.generate(agent: agent, config: try config())
        XCTAssertEqual(pdf.stagedDiff.activeHunk?.kind, .replaceAnnotation(oldText: "Original", newText: "Rewritten"))
        XCTAssertEqual(item.contents, "Original")
        pdf.stagedDiff.rejectCurrent()
        XCTAssertNil(pdf.stagedDiff.activeHunk)
        XCTAssertEqual(item.contents, "Original")
    }

    @MainActor func testProtectedSelectionIsNotSentOrStaged() async throws {
        let pdf = controller()
        let page = try pdf.page(1)
        let selection = try pdf.exactSelection("纸上阅读", on: page)
        let target = try XCTUnwrap(InlineEditTarget.fromSelection(selection))
        let mark = pdf.rectangle(target.bounds, fill: .black, stroke: .clear)
        mark.tag("redaction")
        page.addAnnotation(mark)
        let session = InlineEditSession(target: target, revision: pdf.revision)
        session.choose(.rewrite)
        let agent = AgentSession(pdf: pdf) { _, _, _, _, _ in
            XCTFail("Protected text was sent")
            return .assistant("Unexpected", thinking: "", calls: [])
        }
        await session.generate(agent: agent, config: try config())
        XCTAssertNotNil(session.error)
        XCTAssertTrue(pdf.stagedDiff.hunks.isEmpty)
    }

    @MainActor func testChangedDocumentInvalidatesOutstandingEditTarget() async throws {
        let pdf = controller()
        let page = try pdf.page(1)
        let selection = try pdf.exactSelection("纸上阅读", on: page)
        let target = try XCTUnwrap(InlineEditTarget.fromSelection(selection))
        let session = InlineEditSession(target: target, revision: pdf.revision)
        session.choose(.rewrite)
        pdf.revision += 1
        let agent = AgentSession(pdf: pdf) { _, _, _, _, _ in
            XCTFail("Stale text was sent")
            return .assistant("Unexpected", thinking: "", calls: [])
        }
        await session.generate(agent: agent, config: try config())
        XCTAssertNotNil(session.error)
        XCTAssertTrue(pdf.stagedDiff.hunks.isEmpty)
    }

    @MainActor private func controller() -> PDFController {
        .init(document: FieldGuide.make(), name: "Guide.pdf", undo: .init())
    }

    private func config() throws -> APIConfiguration {
        try .init(base: "https://example.invalid/", model: "mock", key: "test-only")
    }
}
