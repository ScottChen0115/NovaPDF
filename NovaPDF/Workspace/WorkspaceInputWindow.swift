import PDFKit

@MainActor final class WorkspaceInputWindow: NSWindow {
    weak var pdf: PDFController?
    private weak var trackingReader: ReadingView?
    private weak var areaReader: ReadingView?
    private var areaStart: CGPoint?
    private var coveredLink: (page: PDFPage, annotation: PDFAnnotation, origin: CGPoint, dragged: Bool)?

    var isLinkedDocumentFocused: Bool {
        var candidate = firstResponder as? NSView
        while let view = candidate {
            if view is LinkedPDFView { return true }
            candidate = view.superview
        }
        return false
    }

    private func canvas(at point: CGPoint, pdf: PDFController) -> ReadingView? {
        guard let contentView, let target = contentView.hitTest(contentView.superview?.convert(point, from: nil) ?? point) else { return nil }
        return [pdf.primary, pdf.secondary].compactMap { $0 }.first { target === $0 || target.isDescendant(of: $0) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let pdf, let shortcut = resolveInlineShortcut(event),
           performInlineShortcut(shortcut, pdf: pdf) { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        guard let pdf else { super.sendEvent(event); return }
        if !pdf.canPerformPrimaryActions, event.type == .keyDown, !hasComposition,
           let key = event.charactersIgnoringModifiers?.lowercased(),
           event.modifierFlags.contains(.command),
           ["z", "s"].contains(key),
           !(key == "z" && (firstResponder as? NSTextView)?.undoManager != nil
             && (firstResponder as? NSTextView)?.undoManager !== pdf.undo) {
            if key != "z" {
                pdf.notify("关联 PDF 为只读；切回主文档可保存或编辑。", symbol: "lock", warning: true, action: .switchToPrimary)
            }
            return
        }
        let isPointerEvent = [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown].contains(event.type)
        if isPointerEvent { pdf.primary.routedModifiers = event.modifierFlags; pdf.secondary?.routedModifiers = event.modifierFlags }
        defer { if isPointerEvent { pdf.primary.routedModifiers = nil; pdf.secondary?.routedModifiers = nil } }
        if event.type == .leftMouseDown {
            coveredLink = nil
            areaStart = nil
            areaReader = nil
            trackingReader = canvas(at: event.locationInWindow, pdf: pdf)
            if let reader = trackingReader {
                pdf.activate(reader)
                pdf.closeInlineAI(focus: false)
                pdf.presentation.boxedRegion = nil
                pdf.dismissSelection()
                let local = reader.convert(event.locationInWindow, from: nil)
                let modifiers = event.modifierFlags.intersection([.shift, .option, .command, .control])
                if modifiers == [.shift, .option], pdf.tool == .pointer, !pdf.isLocked, !reader.handHeld,
                   reader.inlineFieldFrame == nil, let page = reader.page(for: local, nearest: false) {
                    let start = reader.convert(local, to: page)
                    areaStart = start
                    areaReader = reader
                    reader.setCurrentSelection(nil, animate: false)
                    pdf.select(nil)
                    pdf.presentation.boxedRegion = InlineArea(page: page, bounds: .init(origin: start, size: .zero))
                    makeFirstResponder(reader)
                    return
                }
                if pdf.tool == .pointer, !reader.handHeld, !event.modifierFlags.contains(.option),
                   reader.inlineFieldFrame == nil, !(reader.mini?.frame.contains(local) ?? false),
                   let page = reader.page(for: local, nearest: false) {
                    let point = reader.convert(local, to: page)
                    if let link = reader.nativeControl(on: page, at: point), link.type == "Link",
                       let top = page.annotation(at: point), top !== link, top.isEditableObject {
                        // PDFKit can return only the top annotation. Navigate through the
                        // native action API on click; preserve text selection on drag.
                        coveredLink = (page, link, point, false)
                        makeFirstResponder(reader)
                        return
                    }
                }
            }
        }
        if let start = areaStart, let reader = areaReader, let box = pdf.presentation.boxedRegion,
           [.leftMouseDragged, .leftMouseUp].contains(event.type) {
            let local = reader.convert(event.locationInWindow, from: nil)
            let end = reader.convert(local, to: box.page)
            let rect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                              width: abs(start.x - end.x), height: abs(start.y - end.y))
                .intersection(box.page.bounds(for: .cropBox))
            let finished = event.type == .leftMouseUp
            let valid = !rect.isNull && rect.width > 2 && rect.height > 2
            pdf.presentation.boxedRegion = (valid || !finished)
                ? InlineArea(page: box.page, bounds: rect.isNull ? .zero : rect, finished: finished) : nil
            if finished {
                areaStart = nil
                areaReader = nil
                trackingReader = nil
            }
            return
        }
        if var link = coveredLink, let reader = trackingReader, [.leftMouseDragged, .leftMouseUp].contains(event.type) {
            let local = reader.convert(event.locationInWindow, from: nil)
            let start = reader.convert(link.origin, from: link.page)
            link.dragged = link.dragged || hypot(local.x-start.x, local.y-start.y) > 3
            if link.dragged, let end = reader.page(for: local, nearest: true) {
                let selection = pdf.document.selection(from: link.page, at: link.origin, to: end, at: reader.convert(local, to: end))
                reader.setCurrentSelection(selection, animate: false)
            }
            coveredLink = link
            if event.type == .leftMouseUp {
                coveredLink = nil
                trackingReader = nil
                if link.dragged { pdf.didFinishSelection(in: reader) }
                else if let action = link.annotation.action { reader.perform(action) }
                else if let destination = link.annotation.destination { reader.go(to: destination) }
            }
            return
        }
        if event.type == .keyDown, event.keyCode == 53, !hasComposition, (firstResponder as? ComposerTextView)?.mentionOpen != true {
            if pdf.presentation.inlineEdit != nil { pdf.closeInlineAI(); return }
            if pdf.presentation.boxedRegion != nil {
                areaStart = nil; areaReader = nil; pdf.presentation.boxedRegion = nil; return
            }
            if pdf.presentation.palette { pdf.presentation.palette = false; pdf.focusCanvas(); return }
            if pdf.presentation.preview != nil { pdf.closeLiveInspector(); return }
            if pdf.presentation.selectedRegion != nil || pdf.presentation.answer != nil { pdf.dismissSelection(); return }
            if pdf.showSearch { pdf.closeFind(); return }
            if pdf.canvasCopilotSuggestion != nil || pdf.copilot.scanning, !(firstResponder is NSText) {
                pdf.copilot.muteSession(); return
            }
        }
        if event.type == .keyDown, event.keyCode == 48, !hasComposition, !event.isARepeat,
           event.modifierFlags.intersection([.command, .control, .option, .shift]) == .option,
           pdf.canvasCopilotSuggestion != nil,
           let focused = firstResponder as? NSView, !(focused is NSText),
           focused === pdf.view || focused.isDescendant(of: pdf.view) {
            pdf.activateCopilotSuggestion()
            return
        }
        if event.type == .keyUp, event.keyCode == 49 { pdf.view.releaseHand() }
        if let shortcut = resolveInlineShortcut(event),
           performInlineShortcut(shortcut, pdf: pdf) { return }
        if event.type == .keyDown, routeCanvasKey(event, pdf: pdf) { return }
        if [.scrollWheel, .magnify].contains(event.type), canvas(at: event.locationInWindow, pdf: pdf) != nil { pdf.dismissSelectionIfIdle() }
        super.sendEvent(event)
        // Some PDFKit views run a tracking loop inside mouseDown and consume mouseUp.
        if event.type == .leftMouseUp || (event.type == .leftMouseDown && NSEvent.pressedMouseButtons & 1 == 0),
           let reader = trackingReader, pdf.presentation.answer == nil {
            pdf.didFinishSelection(in: reader)
            if event.type == .leftMouseUp { trackingReader = nil }
        }
    }
    private func resolveInlineShortcut(_ event: NSEvent) -> InlineEditShortcut? {
        guard event.type == .keyDown else { return nil }
        return InlineEditShortcut.resolve(key: event.charactersIgnoringModifiers,
                                          modifiers: event.modifierFlags, keyCode: event.keyCode)
    }

    private var hasComposition: Bool { (firstResponder as? NSTextInputClient)?.hasMarkedText() == true }
    @discardableResult
    func performInlineShortcut(_ shortcut: InlineEditShortcut, pdf: PDFController) -> Bool {
        guard !hasComposition else { return false }
        if !pdf.canPerformPrimaryActions {
            switch shortcut {
            case .palette, .smart: pdf.showGlobalPalette(); return true
            case .inline, .accept, .reject, .acceptAll, .previous, .next: return false
            }
        }
        let typing = firstResponder is NSText || firstResponder is NSTextInputClient
            || pdf.inline != nil || pdf.presentation.inlineEdit != nil
        let hasTarget: Bool
        if shortcut == .smart, !typing { hasTarget = pdf.inlineEditTarget != nil }
        else { hasTarget = false }
        let route = shortcut.destination(hasTarget: hasTarget, typing: typing,
                                         composing: false, hasStaged: !pdf.stagedDiff.hunks.isEmpty)
        switch route {
        case .passthrough:
            return false
        case .palette:
            pdf.showGlobalPalette()
        case .editor:
            pdf.openInlineAI(fallbackToPage: shortcut == .inline)
        case .stagedReview:
            switch shortcut {
            case .accept: pdf.attempt { try pdf.stagedDiff.acceptCurrent(in: pdf) }
            case .reject: pdf.stagedDiff.rejectCurrent()
            case .acceptAll: pdf.attempt { try pdf.stagedDiff.acceptAll(in: pdf) }
            case .previous: pdf.stagedDiff.step(-1)
            case .next: pdf.stagedDiff.step(1)
            default: return false
            }
        }
        return true
    }
    func routeCanvasKey(_ event: NSEvent, pdf: PDFController) -> Bool {
        guard pdf.canPerformPrimaryActions, !hasComposition, !(firstResponder is NSText), !pdf.presentation.palette, !pdf.isLocked,
              let focused = firstResponder as? NSView, focused === pdf.view || focused.isDescendant(of: pdf.view),
              event.modifierFlags.intersection([.command,.control,.option,.shift]).isEmpty else { return false }
        if event.keyCode == 49 { pdf.view.handHeld = true; NSCursor.openHand.set(); return true }
        guard let key = event.charactersIgnoringModifiers, let tool = CommandCatalog.keys[key.lowercased()] else { return false }
        CommandCatalog.choose(tool, in: pdf); return true
    }
    override func resignKey() { pdf?.view.releaseHand(); super.resignKey() }
}
