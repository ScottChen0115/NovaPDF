import AppKit
import SwiftUI
import XCTest
@testable import NovaPDF

final class DividerTests: XCTestCase {
    @MainActor func testWorkspaceDragsBothDividersAndRestoresHiddenWidths() throws {
        let pdf = PDFController(document: FieldGuide.make(), name: "示例", undo: UndoManager())
        pdf.inspectorVisible = true
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1240, height: 600),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        let root = NSHostingView(rootView: WorkspaceView(pdf: pdf, agent: AgentSession(pdf: pdf)))
        window.contentView = root
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        window.display()
        func settle() {
            RunLoop.current.run(until: Date().addingTimeInterval(0.03))
            root.layoutSubtreeIfNeeded()
        }
        func handles(in view: NSView) -> [DividerHandle] {
            if let handle = view as? DividerHandle { return [handle] }
            return view.subviews.flatMap { handles(in: $0) }
        }
        func handle(_ direction: CGFloat) throws -> DividerHandle {
            try XCTUnwrap(handles(in: root).first { $0.direction == direction })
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
                settle()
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
        pdf.inspectorVisible = false
        settle()
        XCTAssertEqual(handles(in: root).count, 1)
        pdf.inspectorVisible = true
        settle()
        XCTAssertEqual(pdf.view.bounds.width, 320, accuracy: 1)
        window.setContentSize(NSSize(width: 960, height: 600))
        settle()
        XCTAssertGreaterThanOrEqual(pdf.view.bounds.width, 319)
        XCTAssertGreaterThanOrEqual(try handle(-1).paneWidth, 280)
    }

    @MainActor func testRenderedDividerContrastInBothAppearances() throws {
        let handle = DividerHandle(frame: NSRect(x: 0, y: 0, width: WorkspaceDivider.thickness, height: 80))
        func luminance(_ color: NSColor) throws -> CGFloat {
            let c = try XCTUnwrap(color.usingColorSpace(.sRGB))
            func linear(_ v: CGFloat) -> CGFloat { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear(c.redComponent) + 0.7152 * linear(c.greenComponent) + 0.0722 * linear(c.blueComponent)
        }
        for dark in [false, true] {
            handle.dark = dark
            for increased in [false, true] {
                handle.highContrast = increased
                let image = try XCTUnwrap(handle.bitmapImageRepForCachingDisplay(in: handle.bounds))
                handle.cacheDisplay(in: handle.bounds, to: image)
                let scale = CGFloat(image.pixelsWide) / handle.bounds.width
                let line = try luminance(XCTUnwrap(image.colorAt(x: Int(5.5 * scale), y: image.pixelsHigh / 8)))
                let background = try luminance(XCTUnwrap(image.colorAt(x: 0, y: image.pixelsHigh / 8)))
                let ratio = (max(line, background) + 0.05) / (min(line, background) + 0.05)
                XCTAssertGreaterThan(ratio, increased ? 7 : 3)
            }
        }
    }
}
