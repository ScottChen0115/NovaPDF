import PDFKit
import SwiftUI

@MainActor final class ReadingView: PDFView {
    weak var owner: PDFController?
    private var hoverTracking: NSTrackingArea?
    private var lastHoverTime: TimeInterval = -.infinity
    private lazy var pointerClick: NSClickGestureRecognizer = {
        let click = NSClickGestureRecognizer(target: self, action: #selector(inspectClick(_:)))
        click.delaysPrimaryMouseButtonEvents = false
        click.delegate = self
        return click
    }()
    private let overlay = PageAdornments()
    private var mini: NSHostingView<AnnotationBar>?
    private weak var barItem: PDFAnnotation?
    private var field: NSTextField?
    private var hover: (PDFPage, CGRect)?
    private var erasePrevious: CGPoint?
    private var pendingErase = Set<PDFAnnotation>()
    private var gesture: Gesture?
    private var menuActions: [() -> Void] = []
    private struct Gesture {
        var page: PDFPage
        var start: CGPoint
        var points: [CGPoint]
        var tool: CanvasTool
        var object: PDFAnnotation?
        var original = CGRect.zero
        var handle: Int?
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeGestureRecognizer(pointerClick)
        NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: nil)
        endErase()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
        guard let window else { return }
        NotificationCenter.default.addObserver(
            self, selector: #selector(endErase), name: NSWindow.didResignKeyNotification, object: window)
        NotificationCenter.default.addObserver(
            self, selector: #selector(endErase), name: NSWindow.willCloseNotification, object: window)
        window.acceptsMouseMovedEvents = true
        overlay.reader = self
        if overlay.superview == nil { addSubview(overlay, positioned: .above, relativeTo: nil) }
        overlay.frame = bounds
        overlay.autoresizingMask = [.width, .height]
        if let clip = documentView?.enclosingScrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(
                self, selector: #selector(refreshAdornments), name: NSView.boundsDidChangeNotification, object: clip)
        }
        addGestureRecognizer(pointerClick)
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverTracking = area
    }
    override func mouseMoved(with event: NSEvent) {
        if owner?.tool == .original, event.timestamp - lastHoverTime >= 0.016 {
            lastHoverTime = event.timestamp
            _ = handleCanvasEvent(event)
        }
        super.mouseMoved(with: event)
    }
    override func mouseExited(with event: NSEvent) { setHover(nil); super.mouseExited(with: event) }

    private func setHover(_ next: (PDFPage, CGRect)?) {
        if let old = hover, let next, old.0 === next.0, old.1 == next.1 { return }
        for (page, rect) in [hover, next].compactMap({ $0 }) {
            overlay.setNeedsDisplay(convert(rect, from: page).insetBy(dx: -3, dy: -3))
        }
        hover = next
    }

    // Route explicit editing gestures to this view. Let PDFKit receive the complete
    // native event sequence for text selection, widgets, links and scrolling.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let target = super.hitTest(point), let owner else { return super.hitTest(point) }
        let local = convert(point, from: superview)
        if let mini, !mini.isHidden, mini.frame.contains(local) { return target }
        if let field, field.frame.contains(local) { return target }
        guard !(target is NSScroller), let page = page(for: local, nearest: false) else { return target }
        let p = convert(local, to: page)
        if owner.tool != .pointer { return self }
        if ["Link", "Widget"].contains(page.annotation(at: p)?.type ?? "") { return target }
        if NSApp.currentEvent?.type == .rightMouseDown, hit(page,p) != nil || currentSelection != nil { return self }
        if hit(page,p)?.type == "Stamp" { return self }
        if let selected = owner.selected, selected.type == "Stamp", selected.page === page,
           handles(selected.bounds).contains(where: { hypot($0.x-p.x, $0.y-p.y) * scaleFactor < 7 }) { return self }
        if NSApp.currentEvent?.clickCount == 2, hit(page,p)?.type == "FreeText" { return self }
        return target
    }
    @objc private func inspectClick(_ gesture: NSClickGestureRecognizer) {
        guard owner?.tool == .pointer else { return }
        let point = gesture.location(in: self)
        guard let page = page(for: point, nearest: false) else { return }
        let p = convert(point, to: page)
        guard !(["Link", "Widget"].contains(page.annotation(at: p)?.type ?? "")) else { return }
        if let item = hit(page,p) { owner?.select(item) }
        else if owner?.selected != nil { owner?.selected = nil; refreshAdornments() }
    }
    override func mouseDown(with event: NSEvent) {
        if !handleCanvasEvent(event) { super.mouseDown(with: event) }
    }
    override func mouseDragged(with event: NSEvent) {
        if !handleCanvasEvent(event) { super.mouseDragged(with: event) }
    }
    override func mouseUp(with event: NSEvent) {
        if !handleCanvasEvent(event) { super.mouseUp(with: event) }
    }
    override func rightMouseDown(with event: NSEvent) {
        if !handleCanvasEvent(event) { super.rightMouseDown(with: event) }
    }
    override func keyDown(with event: NSEvent) {
        if !handleCanvasEvent(event) { super.keyDown(with: event) }
    }
    override func layout() {
        super.layout()
        refreshAdornments()
    }
    @objc func refreshAdornments() {
        overlay.needsDisplay = true
        guard let owner, let item = owner.selected, let page = item.page, page.annotations.contains(item),
            owner.inline == nil
        else {
            mini?.removeFromSuperview()
            mini = nil
            positionField()
            return
        }
        let rect = convert(item.bounds, from: page)
        guard rect.intersects(bounds) else {
            mini?.isHidden = true
            return
        }
        let bar = mini ?? NSHostingView(rootView: AnnotationBar(pdf: owner, item: item))
        if mini == nil {
            mini = bar
            addSubview(bar, positioned: .above, relativeTo: nil)
        }
        if barItem !== item {
            bar.rootView = AnnotationBar(pdf: owner, item: item)
            barItem = item
        }
        bar.isHidden = false
        let size = bar.fittingSize
        let y = isFlipped ? rect.minY - size.height - 7 : rect.maxY + 7
        bar.frame = CGRect(
            x: max(4, min(bounds.width - size.width - 4, rect.midX - size.width / 2)),
            y: max(4, min(bounds.height - size.height - 4, y)), width: size.width, height: size.height)
    }
    private func hit(_ page: PDFPage, _ point: CGPoint) -> PDFAnnotation? {
        if let item = page.annotation(at: point), item.isEditableObject, !item.isPageDecoration { return item }
        return page.annotations.reversed().first {
            $0.isEditableObject && !$0.isPageDecoration && $0.bounds.contains(point)
        }
    }
    private func handles(_ rect: CGRect) -> [CGPoint] {
        [
            (rect.minX, rect.minY), (rect.midX, rect.minY), (rect.maxX, rect.minY), (rect.maxX, rect.midY),
            (rect.maxX, rect.maxY), (rect.midX, rect.maxY), (rect.minX, rect.maxY), (rect.minX, rect.midY),
        ].map { CGPoint(x: $0.0, y: $0.1) }
    }
    @objc private func endErase() {
        erasePrevious = nil
        pendingErase.removeAll()
        overlay.needsDisplay = true
    }
    private func erase(to point: CGPoint, owner: PDFController) {
        let previous = erasePrevious ?? point
        let steps = max(1, Int(ceil(hypot(point.x - previous.x, point.y - previous.y) / 3)))
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let cursor = CGPoint(x: previous.x + (point.x - previous.x) * t, y: previous.y + (point.y - previous.y) * t)
            if let page = page(for: cursor, nearest: false), let item = hit(page, convert(cursor, to: page)),
                item.novaRole == nil
            {
                if pendingErase.insert(item).inserted {
                    for member in owner.group(item) {
                        pendingErase.insert(member)
                        if let page = member.page {
                            overlay.setNeedsDisplay(convert(member.bounds, from: page).insetBy(dx: -2, dy: -2))
                        }
                    }
                }
            }
        }
        erasePrevious = point
    }
    func handleCanvasEvent(_ event: NSEvent) -> Bool {
        guard let owner, let window, event.window === window else { return false }
        if event.type == .keyDown {
            if erasePrevious != nil { endErase() }
            guard window.firstResponder === self || (window.firstResponder as? NSView)?.isDescendant(of: self) == true,
                !(window.firstResponder is NSTextView), field == nil
            else { return false }
            if [51, 117].contains(event.keyCode), let item = owner.selected {
                owner.attempt { try owner.delete(item) }
                return true
            }
            if event.keyCode == 53 {
                owner.tool = .pointer
                owner.select(nil)
                hover = nil
                return true
            }
            return false
        }
        let point = convert(event.locationInWindow, from: nil)
        if erasePrevious != nil {
            if event.type == .leftMouseDragged || event.type == .leftMouseUp {
                erase(to: point, owner: owner)
                if event.type == .leftMouseUp {
                    let items = pendingErase.filter { $0.page != nil }
                    endErase()
                    if !items.isEmpty { owner.attempt { try owner.exchange(removing: Array(items), adding: [], title: "擦除批注") } }
                }
                return true
            }
            if event.type == .leftMouseDown { endErase() }
        }
        if let g = gesture, [.leftMouseDragged, .leftMouseUp].contains(event.type) {
            updateGesture(event, point: convert(point, to: g.page), owner: owner)
            return true
        }
        guard bounds.contains(point), !isHiddenOrHasHiddenAncestor else {
            if hover != nil {
                hover = nil
                overlay.needsDisplay = true
            }
            return false
        }
        if let mini, !mini.isHidden, mini.frame.contains(point) { return false }
        if let field, field.frame.contains(point) { return false }
        guard let page = page(for: point, nearest: false) else { return false }
        let p = convert(point, to: page)
        if event.type == .mouseMoved {
            if owner.tool == .original, let line = page.selectionForLine(at: p),
                line.bounds(for: page).insetBy(dx: -2, dy: -2).contains(p)
            {
                setHover((page, line.bounds(for: page)))
            } else {
                setHover(nil)
            }
            return false
        }
        let item = hit(page, p)
        if event.type == .rightMouseDown { return context(event, item: item, owner: owner) }
        guard event.type == .leftMouseDown else { return false }
        if field != nil { finishInline() }
        if owner.tool == .eraser {
            guard owner.document.allowsCommenting else { return true }
            window.makeFirstResponder(self)
            erase(to: point, owner: owner)
            return true
        }
        if owner.tool == .pointer, owner.document.allowsCommenting, let selected = owner.selected,
            selected.type == "Stamp", selected.page === page
        {
            let threshold = 7 / max(0.1, scaleFactor)
            if let i = handles(selected.bounds).firstIndex(where: { hypot($0.x - p.x, $0.y - p.y) < threshold }) {
                gesture = Gesture(
                    page: page, start: p, points: [p], tool: .pointer, object: selected, original: selected.bounds,
                    handle: i)
                return true
            }
        }
        if let item, owner.tool == .pointer || (owner.tool == .original && item.type == "FreeText") {
            owner.select(item)
            if item.type == "FreeText", event.clickCount == 2 || owner.tool == .original {
                startInline(
                    InlineDraft(
                        page: page, bounds: item.bounds, text: item.contents ?? "", paper: nil,
                        existing: item, initialFormat: owner.format),
                    format: owner.format)
            } else if item.type == "Stamp", owner.document.allowsCommenting {
                gesture = Gesture(
                    page: page, start: p, points: [p], tool: .pointer, object: item, original: item.bounds)
            }
            return true
        }
        owner.select(nil)
        switch owner.tool {
        case .pointer: return false
        case .note:
            owner.draft = NoteDraft(page: page, point: p, type: .text)
            owner.tool = .pointer
        case .original:
            if let line = page.selectionForLine(at: p), line.bounds(for: page).insetBy(dx: -2, dy: -2).contains(p) {
                let (draft, style) = owner.lineDraft(page: page, selection: line)
                startInline(draft, format: style)
            }
        case .text:
            startInline(
                .init(
                    page: page,
                    bounds: CGRect(
                        x: p.x, y: p.y - owner.format.size,
                        width: max(24, min(180, page.bounds(for: .cropBox).maxX - p.x)), height: owner.format.size * 1.5
                    ), text: "", paper: nil), format: owner.format)
        default:
            gesture = Gesture(page: page, start: p, points: [p], tool: owner.tool)
        }
        return true
    }
    private func updateGesture(_ event: NSEvent, point: CGPoint, owner: PDFController) {
        guard var g = gesture else { return }
        let box = g.page.bounds(for: .cropBox)
        let p = CGPoint(x: max(box.minX, min(point.x, box.maxX)), y: max(box.minY, min(point.y, box.maxY)))
        g.points.append(p)
        gesture = g
        if let object = g.object {
            var r = g.original
            if let i = g.handle {
                var x1 = r.minX
                var x2 = r.maxX
                var y1 = r.minY
                var y2 = r.maxY
                let isCorner = [0, 2, 4, 6].contains(i)
                let lockAspect = isCorner && !event.modifierFlags.contains(.shift) && g.original.height > 0
                if lockAspect {
                    let ratio = g.original.width / g.original.height
                    let anchorX = [0, 6].contains(i) ? r.maxX : r.minX
                    let anchorY = [0, 2].contains(i) ? r.maxY : r.minY
                    let dx = max(8, abs(p.x - anchorX))
                    let dy = max(8, abs(p.y - anchorY))
                    let width: CGFloat
                    let height: CGFloat
                    if dx / max(0.01, ratio) >= dy {
                        width = dx
                        height = max(8, dx / ratio)
                    } else {
                        height = dy
                        width = max(8, dy * ratio)
                    }
                    x1 = [0, 6].contains(i) ? anchorX - width : anchorX
                    x2 = [0, 6].contains(i) ? anchorX : anchorX + width
                    y1 = [0, 2].contains(i) ? anchorY - height : anchorY
                    y2 = [0, 2].contains(i) ? anchorY : anchorY + height
                } else {
                    if [0, 6, 7].contains(i) { x1 = min(p.x, x2 - 8) }
                    if [2, 3, 4].contains(i) { x2 = max(p.x, x1 + 8) }
                    if [0, 1, 2].contains(i) { y1 = min(p.y, y2 - 8) }
                    if [4, 5, 6].contains(i) { y2 = max(p.y, y1 + 8) }
                }
                r = CGRect(x: x1, y: y1, width: x2 - x1, height: y2 - y1)
            } else {
                r.origin.x = max(box.minX, min(box.maxX - r.width, r.minX + p.x - g.start.x))
                r.origin.y = max(box.minY, min(box.maxY - r.height, r.minY + p.y - g.start.y))
            }
            object.bounds = r
            refreshAdornments()
        } else if g.tool.markup != nil {
            setCurrentSelection(g.page.selection(from: g.start, to: p), animate: false)
        }
        overlay.needsDisplay = true
        guard event.type == .leftMouseUp else { return }
        gesture = nil
        owner.attempt {
            try owner.checkEditing()
            let r = span(g.start, p)
            if let object = g.object {
                let after = object.bounds
                let before = g.original
                if before != after {
                    owner.edit("调整图像", pages: [g.page]) {
                        object.bounds = after
                    } revert: {
                        object.bounds = before
                    }
                }
            } else if let type = g.tool.markup {
                if let selection = currentSelection { _ = try owner.mark(selection, type: type, color: owner.ink) }
                owner.tool = .pointer
            } else if [.mask, .rectangle].contains(g.tool), r.width >= 2, r.height >= 2 {
                let fill = g.tool == .mask ? PageRendering.paper(on: g.page, near: r) : nil
                let a = owner.rectangle(r, fill: fill, stroke: fill == nil ? owner.ink.color : .clear)
                if fill != nil { a.tag("mask") }
                owner.add([(g.page, a)], title: g.tool == .mask ? "局部擦除" : "矩形框")
                owner.tool = .pointer
                owner.select(a)
            } else if g.tool == .pen, g.points.count > 1 {
                let path = NSBezierPath()
                path.move(to: g.start)
                for pt in g.points.dropFirst() { path.line(to: pt) }
                let rect = path.bounds.insetBy(dx: -2, dy: -2)
                path.transform(using: AffineTransform(translationByX: -rect.minX, byY: -rect.minY))
                let a = PDFAnnotation(bounds: rect, forType: .ink, withProperties: nil)
                a.color = owner.ink.color.withAlphaComponent(1)
                let border = PDFBorder()
                border.lineWidth = 2
                a.border = border
                a.add(path)
                owner.add([(g.page, a)], title: "自由画笔")
            }
        }
    }
    private func span(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }
    fileprivate func paint() {
        guard let owner else { return }
        for page in visiblePages {
            NSColor.black.withAlphaComponent(0.22).setStroke()
            let edge = NSBezierPath(rect: convert(page.bounds(for: displayBox), from: page))
            edge.lineWidth = 0.5
            edge.stroke()
        }
        func outline(_ rect: CGRect, _ dashed: Bool = false) {
            NSColor.systemIndigo.withAlphaComponent(0.82).setStroke()
            let path = NSBezierPath(rect: rect)
            path.lineWidth = 1
            if dashed { path.setLineDash([4, 3], count: 2, phase: 0) }
            path.stroke()
        }
        NSColor.systemRed.withAlphaComponent(0.22).setFill()
        for item in pendingErase {
            if let page = item.page { convert(item.bounds, from: page).fill() }
        }
        if let (page, rect) = hover, owner.tool == .original, owner.inline == nil {
            outline(convert(rect, from: page), true)
        }
        if let selected = owner.selected, let page = selected.page, owner.inline == nil {
            if let group = selected.userName, group.hasPrefix("NovaPDF.group.") {
                for visible in visiblePages {
                    for segment in visible.annotations where segment.userName == group {
                        outline(convert(segment.bounds, from: visible))
                    }
                }
            } else {
                outline(convert(selected.bounds, from: page))
            }
            if selected.type == "Stamp" {
                for handle in handles(selected.bounds) {
                    let p = convert(handle, from: page)
                    let r = CGRect(x: p.x - 3, y: p.y - 3, width: 6, height: 6)
                    NSColor.white.setFill()
                    NSBezierPath(rect: r).fill()
                    outline(r)
                }
            }
        }
        if let g = gesture, let end = g.points.last {
            if g.tool == .rectangle || g.tool == .mask { outline(convert(span(g.start, end), from: g.page), true) }
            if g.tool == .pen {
                let path = NSBezierPath()
                path.move(to: convert(g.start, from: g.page))
                for p in g.points.dropFirst() { path.line(to: convert(p, from: g.page)) }
                owner.ink.color.setStroke()
                path.lineWidth = 2 * scaleFactor
                path.stroke()
            }
        }
    }
    func startInline(_ draft: InlineDraft, format: TextFormat) {
        guard let owner, owner.document.allowsCommenting else { return }
        owner.inline = draft
        owner.format = format
        let input = InlineField(string: draft.text)
        input.reader = self
        input.isBordered = false
        input.focusRingType = .none
        input.drawsBackground = true
        input.backgroundColor = draft.paper ?? .textBackgroundColor
        input.target = self
        input.action = #selector(finishInline)
        field = input
        addSubview(input, positioned: .above, relativeTo: nil)
        updateInlineFont()
        refreshAdornments()
        window?.makeFirstResponder(input)
        input.selectText(nil)
    }
    func updateInlineFont() {
        guard let style = owner?.format else { return }
        field?.font = NSFontManager.shared.convert(style.font, toSize: style.size * scaleFactor)
        field?.textColor = style.color
        if let editor = field?.currentEditor() as? NSTextView {
            editor.font = field?.font
            editor.textColor = style.color
        }
        positionField()
    }
    private func positionField() {
        guard let field, let draft = owner?.inline else { return }
        var rect = convert(draft.bounds, from: draft.page)
        rect.size.width = max(rect.width, min(200, bounds.maxX - rect.minX))
        rect.size.height = max(rect.height, field.fittingSize.height)
        field.frame = rect
    }
    @objc func finishInline() {
        guard let field, let owner else { return }
        let value = field.stringValue
        self.field = nil
        field.removeFromSuperview()
        owner.attempt { try owner.commitInline(value) }
        owner.inline = nil
        owner.tool = .pointer
        refreshAdornments()
    }
    func cancelInline() {
        field?.removeFromSuperview()
        field = nil
        owner?.inline = nil
        refreshAdornments()
    }
    private func context(_ event: NSEvent, item: PDFAnnotation?, owner: PDFController) -> Bool {
        let menu = NSMenu()
        menuActions = []
        func add(_ title: String, to parent: NSMenu, _ action: @escaping () -> Void) {
            let entry = NSMenuItem(title: title, action: #selector(invokeMenu(_:)), keyEquivalent: "")
            entry.tag = menuActions.count
            entry.target = self
            menuActions.append(action)
            parent.addItem(entry)
        }
        func colors(_ title: String, _ perform: @escaping (Ink) -> Void) {
            let root = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let sub = NSMenu()
            for ink in Ink.allCases { add(ink.title, to: sub) { perform(ink) } }
            root.submenu = sub
            menu.addItem(root)
        }
        if let item {
            owner.select(item)
            if item.isMarkup { colors("更改颜色") { ink in owner.attempt { try owner.recolor(item, ink: ink) } } }
            add("编辑批注", to: menu) { owner.openComment(item) }
            add("删除此批注", to: menu) { owner.attempt { try owner.delete(item) } }
        } else if let s = currentSelection, let text = s.string, !text.isEmpty {
            func mark(_ type: PDFAnnotationSubtype, _ ink: Ink) {
                owner.attempt { _ = try owner.mark(s, type: type, color: ink) }
            }
            colors("高亮选中文字") { mark(.highlight, $0) }
            add("下划线", to: menu) { mark(.underline, owner.ink) }
            add("删除线", to: menu) { mark(.strikeOut, owner.ink) }
            if owner.document.allowsCopying {
                add("复制", to: menu) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                for task in ["解释", "翻译", "润色"] {
                    add("让 DeepSeek \(task)此段", to: menu) { owner.askAgent?("请\(task)以下选段：\n" + text) }
                }
            }
        } else {
            return false
        }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
        menuActions = []
        return true
    }
    @objc private func invokeMenu(_ sender: NSMenuItem) {
        if menuActions.indices.contains(sender.tag) { menuActions[sender.tag]() }
    }
}
extension ReadingView: NSGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer, shouldRecognizeSimultaneouslyWith other: NSGestureRecognizer) -> Bool { true }
    func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer, shouldAttemptToRecognizeWith event: NSEvent) -> Bool {
        let point = convert(event.locationInWindow, from: nil)
        return owner?.tool == .pointer && field == nil && !(mini.map { !$0.isHidden && $0.frame.contains(point) } ?? false)
    }
}
private final class InlineField: NSTextField {
    weak var reader: ReadingView?
    override func cancelOperation(_ sender: Any?) { reader?.cancelInline() }
}
private final class PageAdornments: NSView {
    weak var reader: ReadingView?
    override var isFlipped: Bool { reader?.isFlipped ?? false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) { reader?.paint() }
}
extension PDFController {
    func openComment(_ item: PDFAnnotation) {
        guard let page = item.page else { return }
        draft = NoteDraft(page: page, point: item.bounds.origin, type: .text, existing: item)
    }
}
private struct AnnotationBar: View {
    let pdf: PDFController
    let item: PDFAnnotation
    var body: some View {
        HStack(spacing: 7) {
            if item.isMarkup {
                ForEach(Ink.allCases, id: \.self) { ink in
                    Button {
                        pdf.attempt { try pdf.recolor(item, ink: ink) }
                    } label: {
                        Circle().fill(Color(nsColor: ink.color)).frame(width: 14, height: 14)
                    }.buttonStyle(.plain).help(ink.title)
                }
                Divider().frame(height: 16)
            }
            IconButton("square.and.pencil", "编辑备注") { pdf.openComment(item) }
            IconButton("trash", "删除") { pdf.attempt { try pdf.delete(item) } }
        }.padding(6).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(.primary.opacity(0.12))).fixedSize()
    }
}
