import AppKit
import SwiftUI
import XCTest
@testable import NovaPDF

@MainActor private final class InspectorBoundsRecorder {
    var bounds: CGRect?
}

final class DividerTests: XCTestCase {
    @MainActor func testWorkspaceDragsBothDividersAndRestoresHiddenWidths() throws {
        let pdf = PDFController(document: FieldGuide.make(), name: "示例", undo: UndoManager())
        pdf.inspectorVisible = true
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1240, height: 600),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        let inspector = InspectorBoundsRecorder()
        let workspace = WorkspaceView(pdf: pdf, agent: AgentSession(pdf: pdf))
            .overlayPreferenceValue(WorkspaceInspectorBounds.self) { anchor in
                GeometryReader { geometry in
                    let bounds = anchor.map { geometry[$0] }
                    Color.clear.onChange(of: bounds, initial: true) { _, current in
                        inspector.bounds = current
                    }
                }.allowsHitTesting(false).accessibilityHidden(true)
            }
        let root = NSHostingView(rootView: workspace)
        window.contentView = root
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        window.display()
        func settle() {
            RunLoop.current.run(until: Date().addingTimeInterval(0.26))
            root.layoutSubtreeIfNeeded()
        }
        func handles(in view: NSView) -> [DividerHandle] {
            if let handle = view as? DividerHandle { return [handle] }
            return view.subviews.flatMap { handles(in: $0) }
        }
        func handle(_ direction: CGFloat) throws -> DividerHandle {
            try XCTUnwrap(handles(in: root).first { $0.direction == direction })
        }
        func assertRightSeam(file: StaticString = #filePath, line: UInt = #line) throws {
            let h = try handle(-1)
            let lineBounds = h.convert(h.renderedLineRect, to: root)
            let viewportBounds = pdf.view.convert(pdf.view.bounds, to: root)
            let panel = try XCTUnwrap(inspector.bounds, "Expected the mounted inspector's reported bounds", file: file, line: line)
            XCTAssertEqual(panel.minX - viewportBounds.maxX, 1, accuracy: 0.5, file: file, line: line)
            XCTAssertEqual(lineBounds.midX, panel.minX, accuracy: 1, file: file, line: line)
            XCTAssertEqual(panel.maxX, root.bounds.maxX, accuracy: 0.5, file: file, line: line)
            XCTAssertEqual(panel.width, h.paneWidth, accuracy: 0.5, file: file, line: line)
            let y = lineBounds.midY
            // At both sides of the 8 pt handle, hit testing returns to the owning pane.
            let canvasHit = root.hitTest(NSPoint(x: lineBounds.midX - 6, y: y))
            XCTAssertTrue(canvasHit === pdf.view || canvasHit?.isDescendant(of: pdf.view) == true, file: file, line: line)
            XCTAssertFalse(root.hitTest(NSPoint(x: lineBounds.midX + 6, y: y)) === h, file: file, line: line)
        }
        func drag(_ handle: DividerHandle, by dx: CGFloat) throws {
            let start = handle.convert(NSPoint(x: 1, y: handle.bounds.midY), to: nil)
            let rootPoint = root.convert(start, from: nil)
            XCTAssertTrue(root.hitTest(rootPoint) === handle)
            for (type, offset): (NSEvent.EventType, CGFloat) in [(.leftMouseDown, 0), (.leftMouseDragged, dx), (.leftMouseUp, dx)] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: start.x + offset, y: start.y),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                window.sendEvent(event)
                if type == .leftMouseDragged {
                    // Check the first layout following the event, without waiting for a spring transition.
                    RunLoop.current.run(until: Date().addingTimeInterval(0.025))
                    root.layoutSubtreeIfNeeded()
                    if handle.direction < 0 { try assertRightSeam() }
                } else {
                    settle()
                }
            }
        }
        settle()
        let initial = pdf.view.bounds.width
        try drag(handle(1), by: 65)
        XCTAssertEqual(try handle(1).paneWidth, 275, accuracy: 1)
        try drag(handle(-1), by: -85)
        XCTAssertEqual(try handle(-1).paneWidth, 415, accuracy: 1)
        XCTAssertEqual(pdf.view.bounds.width, initial - 150, accuracy: 1)
        try drag(handle(-1), by: -700)
        XCTAssertEqual(pdf.view.bounds.width, 320, accuracy: 1)
        try assertRightSeam()
        try drag(handle(-1), by: 900)
        XCTAssertEqual(try handle(-1).paneWidth, 280, accuracy: 1)
        try assertRightSeam()
        try drag(handle(-1), by: -900)
        pdf.inspectorVisible = false
        settle()
        XCTAssertEqual(handles(in: root).count, 1)
        pdf.inspectorVisible = true
        settle()
        XCTAssertEqual(pdf.view.bounds.width, 320, accuracy: 1)
        let preferredRight = try handle(-1).paneWidth
        window.setContentSize(NSSize(width: 960, height: 600))
        settle()
        XCTAssertGreaterThanOrEqual(pdf.view.bounds.width, 319)
        XCTAssertGreaterThanOrEqual(try handle(-1).paneWidth, 280)
        window.setContentSize(NSSize(width: 1240, height: 600))
        settle()
        XCTAssertEqual(try handle(-1).paneWidth, preferredRight, accuracy: 1)
        for direction: CGFloat in [1, -1] {
            let h = try handle(direction)
            XCTAssertEqual(h.bounds.width, 8, accuracy: 0.1)
            let start = h.convert(CGPoint(x: 4, y: 100), to: nil)
            XCTAssertTrue(root.hitTest(root.convert(start, from: nil)) === h)
            for count in 1...2 {
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: start, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 20 + count, clickCount: count, pressure: type == .leftMouseUp ? 0 : 1))
                    window.sendEvent(event)
                }
            }
            settle()
            XCTAssertEqual(try handle(direction).paneWidth, direction > 0 ? 210 : 330, accuracy: 1)
        }
    }

    @MainActor func testCompactParagraphNoticeKeepsTheSameHeightForLongMessages() {
        func height(_ message: String, compact: Bool) -> CGFloat {
            NSHostingView(rootView: CanvasParagraphNotice(notice: message, compact: compact, dismiss: {})
                .frame(width: 212)).fittingSize.height
        }

        let short = "段落已重新排版"
        let long = String(repeating: "段落中有无法在原稿中完整显示的文字。", count: 8)
        XCTAssertEqual(height(short, compact: true), height(long, compact: true), accuracy: 1)
        XCTAssertGreaterThan(height(long, compact: false), height(long, compact: true) + 12)
    }

    @MainActor func testRenderedDividerContrastInBothAppearances() throws {
        let handle = DividerHandle(frame: NSRect(x: 0, y: 0, width: 8, height: 80))
        func luminance(_ color: NSColor) throws -> CGFloat {
            let c = try XCTUnwrap(color.usingColorSpace(.sRGB))
            func linear(_ v: CGFloat) -> CGFloat { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear(c.redComponent) + 0.7152 * linear(c.greenComponent) + 0.0722 * linear(c.blueComponent)
        }
        for dark in [false, true] {
            handle.dark = dark
            for increased in [false, true] {
                handle.highContrast = increased
                let surface = NSView(frame: handle.bounds)
                surface.wantsLayer = true
                surface.layer?.backgroundColor = DesignTokens.canvasDesk(dark ? .dusk : .crisp).cgColor
                surface.addSubview(handle)
                let image = try XCTUnwrap(surface.bitmapImageRepForCachingDisplay(in: surface.bounds))
                surface.cacheDisplay(in: surface.bounds, to: image)
                let scale = CGFloat(image.pixelsWide) / handle.bounds.width
                let line = try luminance(XCTUnwrap(image.colorAt(x: Int(handle.renderedLineRect.midX * scale), y: image.pixelsHigh / 8)))
                let background = try luminance(XCTUnwrap(image.colorAt(x: 0, y: image.pixelsHigh / 8)))
                let ratio = (max(line, background) + 0.05) / (min(line, background) + 0.05)
                XCTAssertGreaterThan(ratio, increased ? 7 : 3)
            }
        }
    }
}
