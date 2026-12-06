import PDFKit
import XCTest
@testable import NovaPDF

final class CanvasPointerTests: XCTestCase {
    @MainActor func testClickInspectsMarkupAndDragSelectsUnderlyingText() throws {
        let url = DocumentFixture.url()
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentFixture.write(to: url, pages: 2)
        let doc = try XCTUnwrap(PDFDocument(url: url))
        let pdf = PDFController(document: doc, name: "指针", undo: UndoManager())
        let page = try pdf.page(1)
        let text = try pdf.exactSelection("Column text, line 1.", on: page)
        let markup = try XCTUnwrap(pdf.mark(text, type: .highlight, color: .mint).first)
        pdf.select(nil)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 700, height: 640), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.contentView = pdf.view
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        pdf.view.scaleFactor = 1
        pdf.view.go(to: page)
        window.display()
        RunLoop.current.run(until: Date().addingTimeInterval(0.04))
        window.makeKey()
        let rect = markup.bounds
        func point(_ x: CGFloat) -> CGPoint {
            pdf.view.convert(pdf.view.convert(CGPoint(x: x, y: rect.midY), from: page), to: nil)
        }
        func dispatch(_ sequence: [(NSEvent.EventType, CGPoint)]) throws {
            for (i, element) in sequence.enumerated() {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: element.0, location: element.1, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 100 + i, clickCount: 1, pressure: element.0 == .leftMouseUp ? 0 : 1))
                window.sendEvent(event)
            }
        }
        let middle = point(rect.midX)
        try dispatch([(.leftMouseDown, middle), (.leftMouseUp, middle)])
        XCTAssertTrue(pdf.selected === markup)
        let start = point(rect.minX + 1), end = point(rect.maxX - 1)
        try dispatch([(.leftMouseDown, start), (.leftMouseDragged, middle), (.leftMouseDragged, end), (.leftMouseUp, end)])
        let selection = try XCTUnwrap(pdf.view.currentSelection?.string)
        XCTAssertTrue(selection.contains("text, line"), selection)
    }
}
