import PDFKit
import SwiftUI

@MainActor final class ReadingView: PDFView {
    var citationTask: Task<Void, Never>?
    var citationPulse: (PDFPage, [CGRect], TimeInterval)?
    var routedModifiers: NSEvent.ModifierFlags?
    var handHeld = false
    var panStart: (CGPoint, CGRect)?
    func releaseHand() { if handHeld { NSCursor.arrow.set() }; handHeld = false; panStart = nil }
    let themeLayer = ViewportTheme()
    weak var owner: PDFController?
    var initialPage: PDFPage?
    private var needsInitialPosition = true
    private var positioning: Task<Void, Never>?
    private var hoverTracking: NSTrackingArea?
    private var lastHoverTime: TimeInterval = -.infinity
    private lazy var pointerClick: NSClickGestureRecognizer = {
        let click = NSClickGestureRecognizer(target: self, action: #selector(inspectClick(_:)))
        click.delaysPrimaryMouseButtonEvents = false
        click.delegate = self
        return click
    }()
    let themeSurface = ThemeSurface()
    let overlay = PageAdornments()
    var mini: NSHostingView<AnnotationBar>?
    private weak var barItem: PDFAnnotation?
    var field: NSTextField?
    var paragraphScroll: NSScrollView?
    var paragraphInput: NSTextView?
    var inlineFieldFrame: CGRect? { paragraphScroll?.frame ?? field?.frame }
    var hover: (PDFPage, CGRect)?
    var erasePrevious: CGPoint?
    var pendingErase = Set<PDFAnnotation>()
    var selectionAnchor: (page: PDFPage, point: CGPoint)?
    var draggingText = false
    var gesture: Gesture?
    var menuActions: [() -> Void] = []
    struct Gesture {
        var page: PDFPage
        var start: CGPoint
        var points: [CGPoint]
        var tool: CanvasTool
        var object: PDFAnnotation?
        var original = CGRect.zero
        var snapshot: ObjectGeometrySnapshot?
        var handle: Int?
        var optionDuplicate = false
        var previewRect: CGRect?
        var snapGuides: [SnapGuide] = []
    }
    override func copy(_ sender: Any?) {
        if let owner, owner.selected?.isTransformableObject == true, owner.copySelectedObject() { return }
        if let selection = currentSelection, let owner {
            guard owner.safeSelectionText(selection) != nil else { return }
        }
        super.copy(sender)
    }
    @objc func paste(_ sender: Any?) {
        guard let owner, owner.copiedObject != nil else { return }
        owner.attempt { _ = try owner.pasteCopiedObject() }
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        positioning?.cancel(); positioning = nil
        needsInitialPosition = true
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
        if themeSurface.superview == nil {
            themeSurface.wantsLayer = true
            addSubview(themeSurface, positioned: .below, relativeTo: overlay)
        }
        themeSurface.frame = bounds
        themeSurface.autoresizingMask = [.width, .height]
        overlay.frame = bounds
        overlay.autoresizingMask = [.width, .height]
        if let clip = documentView?.enclosingScrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(
                self, selector: #selector(refreshAdornments), name: NSView.boundsDidChangeNotification, object: clip)
        }
        NotificationCenter.default.removeObserver(self, name: .PDFViewVisiblePagesChanged, object: self)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshAdornments), name: .PDFViewVisiblePagesChanged, object: self)
        addGestureRecognizer(pointerClick)
        refreshAdornments()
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
        if event.timestamp - lastHoverTime >= 0.016 {
            lastHoverTime = event.timestamp
            if let owner, owner.tool == .pointer {
                owner.presentation.smartTable.track(convert(event.locationInWindow, from: nil), in: self, pdf: owner)
            } else if owner?.tool == .original {
                _ = handleCanvasEvent(event)
            }
        }
        super.mouseMoved(with: event)
    }
    override func mouseExited(with event: NSEvent) {
        setHover(nil)
        if let owner, self === owner.view { owner.presentation.smartTable.leave() }
        super.mouseExited(with: event)
    }

    func setHover(_ next: (PDFPage, CGRect)?) {
        if let old = hover, let next, old.0 === next.0, old.1 == next.1 { return }
        for (page, rect) in [hover, next].compactMap({ $0 }) {
            overlay.setNeedsDisplay(convert(rect, from: page).insetBy(dx: -3, dy: -3))
        }
        hover = next
    }

    // Route explicit editing gestures to this view. Let PDFKit receive the complete
    // native event sequence for text selection, widgets, links and scrolling.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let target = super.hitTest(point) else { return nil }
        guard let owner else { return target }
        let local = convert(point, from: superview)
        if let mini, !mini.isHidden, mini.frame.contains(local) { return target }
        if let inlineFieldFrame, inlineFieldFrame.contains(local) {
            if owner.tool == .original, owner.inline?.paragraph == nil, let event = NSApp.currentEvent,
               event.type == .leftMouseDown, event.clickCount > 1 { return self }
            return target
        }
        guard !(target is NSScroller), let page = page(for: local, nearest: false) else { return target }
        let p = convert(local, to: page)
        if let type = NSApp.currentEvent?.type, [.scrollWheel, .magnify, .rotate, .swipe].contains(type) { return target }
        if handHeld || owner.tool != .pointer { return self }
        if !((routedModifiers ?? NSApp.currentEvent?.modifierFlags ?? []).contains(.option)),
           nativeControl(on: page, at: p) != nil { return target }
        if hit(page, p) != nil { return self }
        if NSApp.currentEvent?.type == .rightMouseDown, currentSelection != nil { return self }
        if let selected = owner.selected, selected.isResizableObject, selected.page === page,
           handles(selected.bounds).contains(where: { hypot($0.x-p.x, $0.y-p.y) * scaleFactor < 7 }) { return self }
        return target
    }
    @objc private func inspectClick(_ gesture: NSClickGestureRecognizer) {
        guard owner?.tool == .pointer else { return }
        let point = gesture.location(in: self)
        guard let page = page(for: point, nearest: false) else { return }
        let p = convert(point, to: page)
        if page.annotation(at: p) == nil, hit(page, p) == nil { owner?.selected = nil; refreshAdornments() }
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
    override func go(to page: PDFPage) {
        if needsInitialPosition { initialPage = page }
        super.go(to: page)
    }
    override func layout() {
        super.layout()
        if needsInitialPosition, positioning == nil, window != nil, bounds.width > 16, bounds.height > 16 {
            positioning = Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled else { return }
                positioning = nil
                guard window != nil, let document, !document.isLocked else { return }
                needsInitialPosition = false
                // PDFKit can attach a zero-sized clip before SwiftUI negotiates the first frame.
                let target = initialPage ?? currentPage ?? document.page(at: 0)
                initialPage = nil
                if visiblePages.isEmpty || target.map({ !visiblePages.contains($0) }) == true {
                    layoutDocumentView()
                    if let target {
                        go(to: target)
                        layoutDocumentView()
                    }
                }
                owner?.syncView()
                refreshAdornments()
            }
        }
        refreshAdornments()
    }
    @objc func refreshAdornments() {
        if let owner { themeLayer.schedule(in: self, pdf: owner) }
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
    func nativeControl(on page: PDFPage, at point: CGPoint) -> PDFAnnotation? {
        page.annotations.reversed().first {
            $0.shouldDisplay && ["Link", "Widget"].contains($0.type ?? "") && $0.bounds.contains(point)
        }
    }

    func hit(_ page: PDFPage, _ point: CGPoint) -> PDFAnnotation? {
        if let item = page.annotation(at: point), item.isEditableObject, !item.isPageDecoration { return item }
        return page.annotations.reversed().first {
            $0.isEditableObject && !$0.isPageDecoration && $0.bounds.contains(point)
        }
    }
    func handles(_ rect: CGRect) -> [CGPoint] {
        [
            (rect.minX, rect.minY), (rect.midX, rect.minY), (rect.maxX, rect.minY), (rect.maxX, rect.midY),
            (rect.maxX, rect.maxY), (rect.midX, rect.maxY), (rect.minX, rect.maxY), (rect.minX, rect.midY),
        ].map { CGPoint(x: $0.0, y: $0.1) }
    }
}
extension ReadingView: NSGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer, shouldRecognizeSimultaneouslyWith other: NSGestureRecognizer) -> Bool { true }
    func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer, shouldAttemptToRecognizeWith event: NSEvent) -> Bool {
        let point = convert(event.locationInWindow, from: nil)
        guard owner?.tool == .pointer, owner?.selected != nil, field == nil,
              !(mini.map { !$0.isHidden && $0.frame.contains(point) } ?? false),
              let page = page(for: point, nearest: false) else { return false }
        // Editable objects route through mouseDown/Dragged/Up. This observer
        // only dismisses an existing inspector on a click in native content.
        return page.annotation(at: convert(point, to: page)) == nil
    }
}
