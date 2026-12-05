import SwiftUI

struct WorkspaceDivider: NSViewRepresentable {
    static let thickness: CGFloat = 12
    let width: CGFloat
    let direction: CGFloat
    let resize: (CGFloat) -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    func makeNSView(context: Context) -> DividerHandle { DividerHandle() }

    func updateNSView(_ handle: DividerHandle, context: Context) {
        handle.paneWidth = width
        handle.direction = direction
        handle.resize = resize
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
    private var drag: (x: CGFloat, width: CGFloat)?
    private var hovered = false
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

    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }

    override func mouseDown(with event: NSEvent) {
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
        NSColor(srgbRed: dark ? 0.14 : 0.93, green: dark ? 0.15 : 0.94, blue: dark ? 0.17 : 0.95, alpha: 1).setFill()
        bounds.fill()
        let active = hovered || drag != nil
        let shade: CGFloat = dark ? (highContrast ? 0.92 : 0.65) : (highContrast ? 0.19 : 0.43)
        let ink = active ? (dark ? NSColor(srgbRed: 0.72, green: 0.72, blue: 1, alpha: 1)
                                  : NSColor(srgbRed: 0.25, green: 0.25, blue: 0.64, alpha: 1))
                         : NSColor(srgbRed: shade, green: shade, blue: shade, alpha: 1)
        ink.setFill()
        let line: CGFloat = active || highContrast ? 2 : 1
        NSRect(x: floor(bounds.midX - line / 2), y: bounds.minY, width: line, height: bounds.height).fill()
        let grip = NSRect(x: bounds.midX - 2, y: bounds.midY - 15, width: 4, height: 30)
        NSBezierPath(roundedRect: grip, xRadius: 2, yRadius: 2).fill()
    }
}
