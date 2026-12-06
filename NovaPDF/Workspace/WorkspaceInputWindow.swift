import PDFKit

@MainActor final class WorkspaceInputWindow: NSWindow {
    weak var pdf: PDFController?
    private weak var trackingReader: ReadingView?
    private var coveredLink: (page: PDFPage, annotation: PDFAnnotation, origin: CGPoint, dragged: Bool)?

    private func canvas(at point: CGPoint, pdf: PDFController) -> ReadingView? {
        guard let contentView, let target = contentView.hitTest(contentView.superview?.convert(point, from: nil) ?? point) else { return nil }
        return [pdf.primary, pdf.secondary].compactMap { $0 }.first { target === $0 || target.isDescendant(of: $0) }
    }

    override func sendEvent(_ event: NSEvent) {
        guard let pdf else { super.sendEvent(event); return }
        let isPointerEvent = [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown].contains(event.type)
        if isPointerEvent { pdf.primary.routedModifiers = event.modifierFlags; pdf.secondary?.routedModifiers = event.modifierFlags }
        defer { if isPointerEvent { pdf.primary.routedModifiers = nil; pdf.secondary?.routedModifiers = nil } }
        if event.type == .leftMouseDown {
            coveredLink = nil
            trackingReader = canvas(at: event.locationInWindow, pdf: pdf)
            if let reader = trackingReader {
                pdf.activate(reader)
                pdf.dismissSelection()
                let local = reader.convert(event.locationInWindow, from: nil)
                if pdf.tool == .pointer, !reader.handHeld, !event.modifierFlags.contains(.option),
                   reader.field == nil, !(reader.mini?.frame.contains(local) ?? false),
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
        if event.type == .keyDown, event.keyCode == 53, !hasComposition {
            if pdf.presentation.palette { pdf.presentation.palette = false; pdf.focusCanvas(); return }
            if pdf.presentation.preview != nil { pdf.closeLiveInspector(); return }
            if pdf.presentation.selectedRegion != nil || pdf.presentation.answer != nil { pdf.dismissSelection(); return }
            if pdf.showSearch { pdf.closeFind(); return }
        }
        if event.type == .keyUp, event.keyCode == 49 { pdf.view.releaseHand() }
        if event.type == .keyDown, routeCanvasKey(event, pdf: pdf) { return }
        if [.scrollWheel, .magnify].contains(event.type), canvas(at: event.locationInWindow, pdf: pdf) != nil { pdf.dismissSelection() }
        super.sendEvent(event)
        // Some PDFKit views run a tracking loop inside mouseDown and consume mouseUp.
        if event.type == .leftMouseUp || (event.type == .leftMouseDown && NSEvent.pressedMouseButtons & 1 == 0),
           let reader = trackingReader, pdf.presentation.answer == nil {
            pdf.didFinishSelection(in: reader)
            if event.type == .leftMouseUp { trackingReader = nil }
        }
    }
    private var hasComposition: Bool { (firstResponder as? NSTextInputClient)?.hasMarkedText() == true }
    func routeCanvasKey(_ event: NSEvent, pdf: PDFController) -> Bool {
        guard !hasComposition, !(firstResponder is NSText), !pdf.presentation.palette, !pdf.isLocked,
              let focused = firstResponder as? NSView, focused === pdf.view || focused.isDescendant(of: pdf.view),
              event.modifierFlags.intersection([.command,.control,.option,.shift]).isEmpty else { return false }
        if event.keyCode == 49 { pdf.view.handHeld = true; NSCursor.openHand.set(); return true }
        guard let key = event.charactersIgnoringModifiers, let tool = CommandCatalog.keys[key.lowercased()] else { return false }
        CommandCatalog.choose(tool, in: pdf); return true
    }
    override func resignKey() { pdf?.view.releaseHand(); super.resignKey() }
}
