import SwiftUI

struct WorkspaceDivider: NSViewRepresentable {
    static let thickness: CGFloat = 1
    static let hitWidth: CGFloat = 8
    let width: CGFloat
    let direction: CGFloat
    let resize: (CGFloat) -> Void
    var reset: () -> Void = {}
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    func makeNSView(context: Context) -> DividerHandle { DividerHandle() }

    func updateNSView(_ handle: DividerHandle, context: Context) {
        handle.paneWidth = width
        handle.direction = direction
        handle.resize = resize
        handle.reset = reset
        handle.dark = scheme == .dark
        handle.highContrast = contrast == .increased
        handle.toolTip = direction > 0 ? "左右拖动以调整导航栏宽度" : "左右拖动以调整助手宽度"
        handle.needsDisplay = true
    }
}

final class DividerHandle: NSView {
    var paneWidth: CGFloat = 0
    var direction: CGFloat = 1
    var resize: ((CGFloat) -> Void)?
    var dark = false
    var highContrast = false
    var reset: (() -> Void)?
    private var dwell: Task<Void, Never>?
    private var drag: (x: CGFloat, width: CGFloat)?
    private let glow = CALayer()
    private var tracking: NSTrackingArea?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        dwell?.cancel()
        guard window != nil else { glow.removeFromSuperlayer(); return }
        wantsLayer = true
        glow.opacity = 0
        layer?.addSublayer(glow)
        needsLayout = true
    }

    var renderedLineRect: CGRect {
        let width = WorkspaceDivider.thickness
        let centered = CGRect(x: bounds.midX - width / 2, y: bounds.minY, width: width, height: bounds.height)
        // Keep the 1 pt ink on full backing pixels in standard and Retina windows.
        var pixels = convertToBacking(centered)
        pixels.origin.x.round()
        return convertFromBacking(pixels)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glow.frame = renderedLineRect
        CATransaction.commit()
    }

    private func emphasize(_ active: Bool) {
        let from = glow.presentation()?.opacity ?? glow.opacity
        glow.backgroundColor = (dark ? DesignTokens.rgb(0x6E97FF) : DesignTokens.rgb(0x2854D6)).cgColor
        let target: Float = active ? 1 : 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glow.opacity = target
        CATransaction.commit()
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = from; fade.toValue = target; fade.duration = 0.10
        glow.add(fade, forKey: "hover")
    }

    override func mouseEntered(with event: NSEvent) {
        dwell?.cancel()
        dwell = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            if !Task.isCancelled { self?.emphasize(true) }
        }
    }
    override func mouseExited(with event: NSEvent) { dwell?.cancel(); emphasize(false) }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { drag = nil; reset?(); return }
        drag = (event.locationInWindow.x, paneWidth)
        needsDisplay = true
    }
    override func mouseDragged(with event: NSEvent) {
        guard let drag else { return }
        resize?(drag.width + direction * (event.locationInWindow.x - drag.x))
    }
    override func mouseUp(with event: NSEvent) {
        mouseDragged(with: event)
        drag = nil
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let active = drag != nil
        let shade: CGFloat = dark ? (highContrast ? 0.92 : 0.65) : (highContrast ? 0.19 : 0.43)
        let ink = active ? (dark ? DesignTokens.rgb(0x6E97FF) : DesignTokens.rgb(0x2854D6))
                         : NSColor(srgbRed: shade, green: shade, blue: shade, alpha: 1)
        ink.setFill()
        renderedLineRect.fill()
    }
}
