import PDFKit
import XCTest
@testable import NovaPDF

final class InteractionTests: XCTestCase {
    @MainActor private func workspace() throws -> (WorkspaceWindow, WorkspaceInputWindow) {
        let url = DocumentFixture.url()
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentFixture.write(to: url, pages: 5)
        let (document, lease) = try DocumentFileStore.open(url)
        let owner = WorkspaceWindow(pdf: PDFController(document: document, name: "窗口验证", undo: UndoManager(), lease: lease))
        let window = try XCTUnwrap(owner.window as? WorkspaceInputWindow)
        window.setFrameAutosaveName(""); window.title = "NovaPDF · 窗口验证"
        window.makeKeyAndOrderFront(nil)
        window.contentView?.layoutSubtreeIfNeeded(); window.display()
        return (owner, window)
    }
    @MainActor private func settle() async throws { try await Task.sleep(for: .milliseconds(120)) }

    @MainActor private func composer(in view: NSView) -> ComposerTextView? {
        if let editor = view as? ComposerTextView { return editor }
        return view.subviews.lazy.compactMap { self.composer(in: $0) }.first
    }

    @MainActor private func key(_ code: UInt16, _ value: String, in win: NSWindow,
                                flags: NSEvent.ModifierFlags = [], type: NSEvent.EventType = .keyDown) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: win.windowNumber, context: nil,
            characters: value, charactersIgnoringModifiers: value, isARepeat: false, keyCode: code))
    }
    @MainActor private func mouse(_ type: NSEvent.EventType, _ at: CGPoint, in win: NSWindow) throws {
        win.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: at, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: win.windowNumber,
            context: nil, eventNumber: 8, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)))
    }
    @MainActor func testWindowKeyboardRouteFromSelectedPDFThroughStagedDecision() async throws {
        let (owner, win) = try workspace()
        defer { owner.pdf.closeSession(); owner.close() }
        let pdf = owner.pdf
        let selection = try pdf.exactSelection("Page 1", on: pdf.page(1))
        pdf.view.setCurrentSelection(selection, animate: false)
        win.makeFirstResponder(pdf.view)
        win.sendEvent(try key(40, "k", in: win, flags: .command))
        let editor = try XCTUnwrap(pdf.presentation.inlineEdit)
        XCTAssertFalse(pdf.presentation.palette)
        editor.choose(.rewrite)
        let config = try APIConfiguration(base: "https://example.invalid/", model: "offline", key: "fixture")
        let mock = AgentSession(pdf: pdf) { _, _, _, _, _ in
            .assistant("Reviewed clause", thinking: "", calls: [])
        }
        await editor.generate(agent: mock, config: config)
        XCTAssertEqual(pdf.stagedDiff.hunks.count, 1)
        // Save only this generated fixture's window, never the display or a real user file.
        let surface = try XCTUnwrap(win.contentView)
        surface.layoutSubtreeIfNeeded()
        win.display()
        let bitmap = try XCTUnwrap(surface.bitmapImageRepForCachingDisplay(in: surface.bounds))
        surface.cacheDisplay(in: surface.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let evidence = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        evidence.name = "Synthetic window – staged rewrite before approval"
        evidence.lifetime = .keepAlways
        add(evidence)
        XCTAssertFalse((try pdf.page(1).string ?? "").contains("Reviewed clause"))
        win.makeFirstResponder(pdf.view)
        XCTAssertTrue(win.performKeyEquivalent(with: try key(16, "y", in: win, flags: .command)))
        XCTAssertTrue(pdf.stagedDiff.hunks.isEmpty)
        XCTAssertTrue((try pdf.page(1).string ?? "").contains("Reviewed clause"))
        XCTAssertTrue(try pdf.page(1).annotations.filter { $0.novaRole == "mask" }.isEmpty)
        pdf.undo.undo()
        XCTAssertFalse((try pdf.page(1).string ?? "").contains("Reviewed clause"))
    }

    @MainActor func testCommandBackspaceRejectsOnCanvasButNotWhileEditingOrComposing() async throws {
        let (owner, win) = try workspace()
        defer { owner.pdf.closeSession(); owner.close() }
        let pdf = owner.pdf
        let anchor = CGRect(x: 100, y: 100, width: 22, height: 22)
        let hunk = ProposedHunk(pageNumber: 1, anchorRect: anchor, kind: .note(point: anchor.origin, text: "Draft"))
        pdf.stagedDiff.stage([hunk])

        // Use the mounted editor a user types into, rather than adding views
        // to SwiftUI's privately owned NSHostingController hierarchy.
        pdf.inspectorVisible = true
        try await settle()
        let editor = try XCTUnwrap(win.contentView.flatMap { composer(in: $0) })
        XCTAssertTrue(editor.window === win)
        XCTAssertTrue(win.makeFirstResponder(editor))
        XCTAssertTrue(win.firstResponder === editor)
        let reject = try key(51, "\u{7f}", in: win, flags: .command)
        win.sendEvent(reject)
        XCTAssertEqual(pdf.stagedDiff.activeHunk, hunk)

        editor.setMarkedText("拼", selectedRange: NSRange(location: 1, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        _ = win.performKeyEquivalent(with: reject)
        XCTAssertEqual(pdf.stagedDiff.activeHunk, hunk)
        editor.unmarkText()

        XCTAssertTrue(win.makeFirstResponder(pdf.view))
        XCTAssertTrue(win.performKeyEquivalent(with: reject))
        XCTAssertTrue(pdf.stagedDiff.hunks.isEmpty)
        XCTAssertTrue(try pdf.page(1).annotations.isEmpty)
        XCTAssertFalse(pdf.undo.canUndo)
    }

    @MainActor func testNativeToolbarAtMinimumWidthAndFullScreen() async throws {
        let (owner, win) = try workspace()
        defer { owner.close() }
        win.setContentSize(CGSize(width: 960, height: 620))
        win.collectionBehavior.insert(.fullScreenPrimary)
        NSApp.activate()
        try await settle()
        let toolbar = try XCTUnwrap(win.toolbar)
        XCTAssertEqual(win.toolbarStyle, .unifiedCompact)
        XCTAssertEqual(win.titleVisibility, .visible)
        XCTAssertEqual(toolbar.centeredItemIdentifier?.rawValue, "mode")
        func check() throws {
            let commands = toolbar.items.filter { $0.itemIdentifier != .flexibleSpace }
            XCTAssertEqual(commands.map { $0.itemIdentifier.rawValue }, ["side","page","mode","split","appearance","find","palette","agent"])
            let pageCmd = try XCTUnwrap(commands.first { $0.itemIdentifier.rawValue == "page" })
            XCTAssertTrue(pageCmd.title.contains("/ 5"))
            let segment = try XCTUnwrap(commands.first { $0.itemIdentifier.rawValue == "mode" }?.view as? NSSegmentedControl)
            XCTAssertNotNil(segment.window)
            let rect = segment.convert(segment.bounds, to: nil)
            XCTAssertGreaterThan(rect.minX, 0); XCTAssertLessThan(rect.maxX, win.frame.width)
            XCTAssertEqual(segment.segmentCount, 4)
            for cmd in commands where cmd.view == nil && !(cmd is NSMenuToolbarItem) {
                XCTAssertNotNil(cmd.target); XCTAssertNotNil(cmd.action)
            }
        }
        try check()
        owner.pdf.mode = .annotate
        try await settle()
        if let titleFrame = win.contentView?.superview,
           let bitmap = titleFrame.bitmapImageRepForCachingDisplay(in: titleFrame.bounds) {
            titleFrame.cacheDisplay(in: titleFrame.bounds, to: bitmap)
            let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                           uniformTypeIdentifier: "public.png")
            attachment.name = "NovaPDF 窄窗批注"; attachment.lifetime = .keepAlways; add(attachment)
        }
        let didEnter = XCTNSNotificationExpectation(name: NSWindow.didEnterFullScreenNotification, object: win)
        win.toggleFullScreen(nil)
        await fulfillment(of: [didEnter], timeout: 8)
        try check()
        XCTAssertTrue(win.styleMask.contains(.fullScreen))
        let didExit = XCTNSNotificationExpectation(name: NSWindow.didExitFullScreenNotification, object: win)
        win.toggleFullScreen(nil)
        await fulfillment(of: [didExit], timeout: 8)
    }

    @MainActor func testPaletteAliasesFuzzyMatchesPageJumpAndDisabledReason() async throws {
        let (owner, _) = try workspace()
        defer { owner.close() }
        let pdf = owner.pdf
        XCTAssertLessThanOrEqual(CommandCatalog.matches("", pdf: pdf).count, 8)
        for (query,title) in [("sy","水印"),("ah","暗夜静谧"),("wtrmk","水印"),("高亮","高亮")] {
            XCTAssertEqual(CommandCatalog.matches(query, pdf: pdf).first?.title, title)
        }
        XCTAssertNotNil(CommandCatalog.matches("42", pdf: pdf).first?.reason)
        CommandCatalog.matches("4", pdf: pdf).first?.action()
        for _ in 0..<20 where pdf.view.currentPage !== (try pdf.page(4)) { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertTrue(pdf.view.currentPage === (try pdf.page(4)))
        CommandCatalog.matches("highlight", pdf: pdf).first?.action()
        XCTAssertEqual(pdf.mode, .annotate); XCTAssertEqual(pdf.tool, .highlight)
        XCTAssertNotNil(CommandCatalog.matches("undo", pdf: pdf).first?.reason)
    }

    @MainActor func testCanvasKeysSpacePanAndMarkedTextIsolation() async throws {
        let (owner, win) = try workspace()
        defer { owner.close() }
        let pdf = owner.pdf, reader = pdf.view
        pdf.focusCanvas()
        win.sendEvent(try key(4, "h", in: win))
        XCTAssertEqual(pdf.tool, .highlight)
        pdf.view.scaleFactor = 1.5
        pdf.jump(try pdf.page(3))
        try await settle()
        pdf.focusCanvas()
        win.sendEvent(try key(49, " ", in: win))
        XCTAssertTrue(reader.handHeld)
        let clip = try XCTUnwrap(reader.documentView?.enclosingScrollView?.contentView)
        let before = clip.bounds.origin
        let start = reader.convert(CGPoint(x: reader.bounds.midX, y: reader.bounds.midY), to: nil)
        let end = CGPoint(x: start.x, y: start.y + 70)
        try mouse(.leftMouseDown,start,in:win); try mouse(.leftMouseDragged,end,in:win); try mouse(.leftMouseUp,end,in:win)
        XCTAssertGreaterThan(abs(clip.bounds.minY - before.y), 40)
        win.sendEvent(try key(49, " ", in: win, type: .keyUp))
        XCTAssertFalse(reader.handHeld); XCTAssertEqual(pdf.tool, .highlight)

        pdf.inspectorVisible = true
        try await settle()
        let input = try XCTUnwrap(win.contentView.flatMap { composer(in: $0) })
        win.makeFirstResponder(input)
        var sends = 0
        input.submit = { sends += 1 }
        win.sendEvent(try key(17, "t", in: win))
        XCTAssertEqual(pdf.tool,.highlight); XCTAssertEqual(input.string,"t")
        input.setMarkedText("拼", selectedRange: NSRange(location: 1,length: 0), replacementRange: NSRange(location: NSNotFound,length: 0))
        XCTAssertTrue(input.hasMarkedText())
        win.sendEvent(try key(36, "\r", in: win)); XCTAssertEqual(sends,0)
        input.unmarkText()
        win.sendEvent(try key(36, "\r", in: win, flags: .shift)); XCTAssertTrue(input.string.contains("\n"))
        win.sendEvent(try key(36, "\r", in: win)); XCTAssertEqual(sends,1)
    }

    @MainActor func testSplitFocusNavigationScaleAndSharedUndo() async throws {
        let (owner, win) = try workspace()
        defer { owner.close() }
        let pdf = owner.pdf, primary = pdf.primary
        primary.displayMode = .singlePage
        pdf.toggleSplit(.horizontal)
        try await settle()
        let secondary = try XCTUnwrap(pdf.secondary)
        XCTAssertTrue(primary.document === secondary.document)
        let page = try pdf.page(1)
        let firstScale = primary.scaleFactor
        secondary.scaleFactor = firstScale * 0.7
        let area = CGRect(x: 80,y: 400,width: 100,height: 30)
        let box = PDFAnnotation(bounds: area, forType: .square, withProperties: nil)
        page.addAnnotation(box)
        let at = secondary.convert(secondary.convert(CGPoint(x: area.midX,y: area.midY),from:page),to:nil)
        try mouse(.leftMouseDown,at,in:win); try mouse(.leftMouseUp,at,in:win)
        XCTAssertTrue(pdf.view === secondary)
        pdf.jump(try pdf.page(4))
        XCTAssertTrue(secondary.currentPage === (try pdf.page(4)))
        XCTAssertTrue(primary.currentPage === page)
        XCTAssertEqual(primary.scaleFactor,firstScale)
        XCTAssertNotEqual(secondary.scaleFactor,primary.scaleFactor)
        let note = try pdf.note(on: page, at: CGPoint(x: 160,y: 400), text: "共享便签", type: .text)
        XCTAssertTrue(secondary.document?.page(at: 0)?.annotations.contains(note) == true)
        pdf.undo.undo(); XCTAssertFalse(primary.document?.page(at: 0)?.annotations.contains(note) == true)
        pdf.toggleSplit(.vertical); XCTAssertTrue(pdf.secondary === secondary)
        pdf.toggleSplit(); XCTAssertNil(pdf.secondary); XCTAssertTrue(pdf.view === primary)
    }

    @MainActor func testLiveInspectorEscapeAndAtomicApply() throws {
        let (owner, win) = try workspace()
        defer { owner.close() }
        let pdf = owner.pdf, page = try pdf.page(1)
        pdf.inspectDecoration("watermark")
        let d = try XCTUnwrap(pdf.presentation.preview)
        d.style.text = "仅预览"
        XCTAssertTrue(page.annotations.isEmpty)
        XCTAssertFalse(d.sample.annotations.isEmpty); XCTAssertFalse(pdf.undo.canUndo)
        win.sendEvent(try key(53,"\u{1b}",in:win))
        XCTAssertNil(pdf.presentation.preview); XCTAssertTrue(page.annotations.isEmpty)
        pdf.inspectDecoration("folio"); let folio = try XCTUnwrap(pdf.presentation.preview)
        folio.style.header = "章节 {page}"; folio.last = 2; folio.apply()
        XCTAssertNil(pdf.presentation.preview)
        XCTAssertFalse((try pdf.page(2)).annotations.isEmpty)
        XCTAssertTrue((try pdf.page(3)).annotations.isEmpty)
        pdf.undo.undo(); XCTAssertTrue(page.annotations.isEmpty); XCTAssertTrue((try pdf.page(2)).annotations.isEmpty)
        XCTAssertFalse(pdf.undo.canUndo); pdf.undo.redo(); XCTAssertFalse(page.annotations.isEmpty)
    }

    @MainActor func testSelectedTextCardStreamPinUndoAndTransfer() async throws {
        let (owner, win) = try workspace()
        defer { owner.close() }
        let pdf = owner.pdf, page = try pdf.page(1)
        pdf.view.displayMode = .singlePage; pdf.view.autoScales = true
        try await settle()
        let sel = try pdf.exactSelection("Column text, line 20.", on: page)
        let item = try XCTUnwrap(pdf.mark(sel, type: .highlight, color: .mint).first)
        pdf.select(nil)
        let r = item.bounds
        func at(_ x: CGFloat) -> CGPoint { pdf.view.convert(pdf.view.convert(CGPoint(x:x,y:r.midY),from:page),to:nil) }
        let start = at(r.minX+1), end = at(r.maxX-1)
        try mouse(.leftMouseDown,start,in:win); try mouse(.leftMouseDragged,end,in:win); try mouse(.leftMouseUp,end,in:win)
        XCTAssertNil(pdf.selected); XCTAssertTrue(pdf.view.currentSelection?.string?.contains("line") == true, "selection / endpoints: \(String(describing:pdf.view.currentSelection?.string)) \(start) \(end)")
        let region = try XCTUnwrap(pdf.presentation.selectedRegion)
        XCTAssertTrue(region.text.contains("line"))
        func notes() -> [PDFAnnotation] { page.annotations.filter { $0.type == "Text" } }
        let count = notes().count, answer = SelectionAnswer(region)
        let agent = AgentSession(pdf: pdf) { _, history, _, tools, update in
            XCTAssertNil(tools); XCTAssertTrue(history.last?.content.contains("line") == true)
            await update("回答","")
            return .assistant("回答",thinking:"  逐行核对\n",calls:[])
        }
        pdf.presentation.answer = answer
        answer.start("解释", agent: agent, configuration: try APIConfiguration(base:"http://localhost",model:"fixture",key:"fixture"))
        for _ in 0..<100 where answer.busy { try await Task.sleep(for:.milliseconds(5)) }
        XCTAssertEqual(answer.text,"回答")
        XCTAssertEqual(notes().count,count); XCTAssertFalse(pdf.inspectorVisible)
        try answer.pin(in: pdf); XCTAssertEqual(notes().count,count+1)
        pdf.undo.undo(); XCTAssertEqual(notes().count,count)
        agent.adopt(answer); XCTAssertTrue(pdf.inspectorVisible); XCTAssertEqual(agent.rows.last?.text,"回答")
        XCTAssertNil(pdf.presentation.answer)
        XCTAssertEqual(agent.history.last?.reasoning_content, "  逐行核对\n")
    }
    @MainActor func testFindOptionsContextsAndEscapeReturnFocus() async throws {
        let (owner, win) = try workspace()
        defer { owner.close() }
        let pdf = owner.pdf
        pdf.openFind()
        try await settle()
        pdf.searchOptions = .init(caseSensitive: true, wholeWord: true, regex: true)
        pdf.query = "Page [2-4]"
        await pdf.searchTask?.value
        XCTAssertEqual(pdf.matches.count, 6)
        pdf.revealMatch(2)
        XCTAssertEqual(pdf.matchIndex, 2)
        let selection = try XCTUnwrap(pdf.matches.first)
        XCTAssertTrue(pdf.context(of: selection, on: try pdf.page(2)).contains("Column"))
        pdf.query = "page [2-4]"; await pdf.searchTask?.value
        XCTAssertTrue(pdf.matches.isEmpty)
        pdf.query = "["; XCTAssertNotNil(pdf.searchMessage)
        win.sendEvent(try key(53, "\u{1b}", in: win))
        try await settle()
        XCTAssertFalse(pdf.showSearch); XCTAssertTrue(win.firstResponder === pdf.view)
    }

}
