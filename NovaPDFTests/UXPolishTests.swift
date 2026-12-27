import AppKit
import PDFKit
import XCTest
@testable import NovaPDF

final class UXPolishTests: XCTestCase {
    @MainActor private func makeWorkspace(pages: Int = 4) throws -> (WorkspaceWindow, WorkspaceInputWindow, URL) {
        let url = DocumentFixture.url()
        try DocumentFixture.write(to: url, pages: pages)
        let (document, lease) = try DocumentFileStore.open(url)
        let owner = WorkspaceWindow(pdf: PDFController(document: document, name: "主文档.pdf", undo: UndoManager(), lease: lease))
        let window = try XCTUnwrap(owner.window as? WorkspaceInputWindow)
        window.setFrameAutosaveName("")
        window.makeKeyAndOrderFront(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        window.display()
        return (owner, window, url)
    }

    @MainActor func testSelectionAnswerSurvivesScrollWhileIdleSelectionDismisses() throws {
        let (owner, _, url) = try makeWorkspace()
        defer { owner.pdf.closeSession(); owner.close(); try? FileManager.default.removeItem(at: url) }
        let pdf = owner.pdf
        let page = try pdf.page(1)
        let selection = try pdf.exactSelection("Page 1", on: page)
        let region = SelectionRegion(page: page, bounds: selection.bounds(for: page),
                                     selection: selection, text: "Page 1", anchor: CGRect(x: 40, y: 40, width: 80, height: 18))
        pdf.presentation.selectedRegion = region
        pdf.dismissSelectionIfIdle()
        XCTAssertNil(pdf.presentation.selectedRegion, "Idle selection toolbar should dismiss on scroll.")

        pdf.presentation.selectedRegion = region
        let answer = SelectionAnswer(region)
        answer.prompt = "解释"
        answer.text = "保留中的回答内容"
        pdf.presentation.answer = answer
        pdf.dismissSelectionIfIdle()
        XCTAssertNotNil(pdf.presentation.selectedRegion)
        XCTAssertTrue(pdf.presentation.answer === answer, "Active/finished selection answer must survive scroll.")
        pdf.dismissSelection()
        XCTAssertNil(pdf.presentation.answer)
    }

    @MainActor func testContinuousMarkupToolStaysActiveUntilExplicitExit() throws {
        let (owner, win, url) = try makeWorkspace()
        defer { owner.pdf.closeSession(); owner.close(); try? FileManager.default.removeItem(at: url) }
        let pdf = owner.pdf
        let page = try pdf.page(1)
        pdf.mode = .annotate
        pdf.tool = .rectangle
        let start = pdf.view.convert(pdf.view.convert(CGPoint(x: 40, y: 120), from: page), to: nil)
        let end = pdf.view.convert(pdf.view.convert(CGPoint(x: 120, y: 170), from: page), to: nil)
        for (type, point) in [(NSEvent.EventType.leftMouseDown, start), (.leftMouseDragged, end), (.leftMouseUp, end)] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: win.windowNumber,
                context: nil, eventNumber: 42, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
            XCTAssertTrue(pdf.view.handleCanvasEvent(event))
        }
        XCTAssertEqual(page.annotations.filter { $0.type == "Square" }.count, 1)
        XCTAssertEqual(pdf.tool, .rectangle, "Continuous annotation tool should remain active for next shape.")
        win.makeFirstResponder(pdf.view)
        let esc = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: win.windowNumber,
            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        XCTAssertTrue(pdf.view.handleCanvasEvent(esc))
        XCTAssertEqual(pdf.tool, .pointer)
    }

    @MainActor func testLinkedPDFSupportsSearchOutlineThemeAndReadOnlyToast() async throws {
        let (owner, win, primaryURL) = try makeWorkspace(pages: 2)
        let linkedURL = DocumentFixture.url()
        defer {
            owner.pdf.closeSession()
            owner.close()
            try? FileManager.default.removeItem(at: primaryURL)
            try? FileManager.default.removeItem(at: linkedURL)
        }
        try DocumentFixture.write(to: linkedURL, pages: 3)
        let pdf = owner.pdf
        let linked = try await pdf.project.attach(linkedURL)
        pdf.switchProjectTab(linked.id)
        try await Task.sleep(for: .milliseconds(160))

        XCTAssertEqual(pdf.activeDisplayPageCount, 3)
        pdf.openFind()
        pdf.query = "Page 3"
        await pdf.searchTask?.value
        XCTAssertFalse(pdf.matches.isEmpty, "Search must work on read-only linked PDFs.")
        let matchPage = try XCTUnwrap(pdf.matches.first?.pages.first)
        XCTAssertEqual(pdf.displayPageNumber(of: matchPage), 3)

        pdf.presentation.theme = .smart
        XCTAssertEqual(pdf.project.activeLinkedView?.backgroundColor, DesignTokens.canvasDesk(.smart))

        // Attempt save on read-only linked tab -> non-blocking toast instead of modal alert.
        let saveKey = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: win.windowNumber,
            context: nil, characters: "s", charactersIgnoringModifiers: "s", isARepeat: false, keyCode: 1))
        win.sendEvent(saveKey)
        XCTAssertNil(pdf.error, "Read-only save reminder should use non-blocking toast instead of modal alert.")
        XCTAssertEqual(pdf.toast?.action, .switchToPrimary)

        pdf.closeFind()
        XCTAssertTrue(pdf.project.activeLinkedView?.highlightedSelections?.isEmpty ?? true)
    }

    @MainActor func testOutlinePathBookmarkEditingAndAnnotationMarkdownExport() throws {
        let pdf = PDFController(document: FieldGuide.make(), name: "指南.pdf", undo: UndoManager())
        XCTAssertEqual(pdf.outline.map(\.path), [[0], [1], [2]])
        let suggested = pdf.suggestedBookmarkTitle(for: 1)
        XCTAssertFalse(suggested.isEmpty)

        try pdf.addBookmark(title: "自定义子节", page: try pdf.page(2), parentPath: [0])
        XCTAssertEqual(pdf.outline[0].children?.first?.path, [0, 0])
        XCTAssertEqual(pdf.outline[0].children?.first?.title, "自定义子节")

        try pdf.renameBookmark(path: [0, 0], to: "重命名子节")
        XCTAssertEqual(pdf.outline[0].children?.first?.title, "重命名子节")

        try pdf.removeBookmark(path: [0, 0])
        XCTAssertNil(pdf.outline[0].children)
        pdf.undo.undo()
        XCTAssertEqual(pdf.outline[0].children?.first?.title, "重命名子节")

        let page = try pdf.page(1)
        _ = try pdf.mark(try pdf.exactSelection("纸上阅读", on: page), type: .highlight, color: .yellow, comment: "重点复习")
        let markdown = pdf.exportAnnotationsMarkdown()
        XCTAssertTrue(markdown.contains("# 指南.pdf · 批注笔记"))
        XCTAssertTrue(markdown.contains("[p.1]"))
        XCTAssertTrue(markdown.contains("重点复习"))
    }

    @MainActor func testCopilotRequiresOptionTabAndLeavesBareTabForFocus() throws {
        let (owner, win, url) = try makeWorkspace(pages: 1)
        defer { owner.pdf.closeSession(); owner.close(); try? FileManager.default.removeItem(at: url) }
        let pdf = owner.pdf
        pdf.copilot.didMarkSensitiveRegion(.email)
        XCTAssertEqual(pdf.canvasCopilotSuggestion, .redact(.email))
        win.makeFirstResponder(pdf.view)

        let bareTab = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: win.windowNumber,
            context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48))
        win.sendEvent(bareTab)
        XCTAssertEqual(pdf.canvasCopilotSuggestion, .redact(.email), "Bare Tab must not trigger copilot.")

        let optionTab = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .option,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: win.windowNumber,
            context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48))
        win.sendEvent(optionTab)
        XCTAssertNil(pdf.copilot.visible, "Option-Tab should activate visible copilot suggestion.")
    }

    func testMissingCredentialDetectionHelper() {
        XCTAssertTrue(APISettings.isMissingCredentialError("请在设置（⌘,）中添加 API 密钥。"))
        XCTAssertFalse(APISettings.isMissingCredentialError("HTTP 500 · 服务器繁忙"))
        XCTAssertFalse(APISettings.isMissingCredentialError(nil))
    }
}
