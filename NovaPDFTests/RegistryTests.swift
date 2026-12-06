import PDFKit
import XCTest
@testable import NovaPDF

final class RegistryTests: XCTestCase {
    @MainActor func testReopenedCrossPageGroupThroughWindowEraserCancelUndoRedo() throws {
        let url = DocumentFixture.url()
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentFixture.write(to: url, pages: 3)
        let source = try XCTUnwrap(PDFDocument(url: url))
        let group = "NovaPDF.group." + UUID().uuidString
        for index in [0, 2] {
            let page = try XCTUnwrap(source.page(at: index))
            let item = PDFAnnotation(bounds: CGRect(x: 80, y: 650, width: 110, height: 18), forType: .highlight, withProperties: nil)
            item.userName = group
            item.contents = "原有备注"
            page.addAnnotation(item)
        }
        let reopened = try XCTUnwrap(PDFDocument(data: XCTUnwrap(source.dataRepresentation())))
        let pdf = PDFController(document: reopened, name: "分组", undo: UndoManager())
        let first = try pdf.page(1), last = try pdf.page(3)
        let hit = try XCTUnwrap(first.annotations.first)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 760, height: 650), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = pdf.view
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        pdf.view.autoScales = false
        pdf.view.scaleFactor = 0.65
        pdf.view.go(to: first)
        window.display()
        pdf.tool = .eraser
        let rect = pdf.view.convert(hit.bounds, from: first)
        let point = pdf.view.convert(CGPoint(x: rect.midX, y: rect.midY), to: nil)
        func send(_ type: NSEvent.EventType, dx: Double = 0) throws {
            let p = CGPoint(x: point.x + dx, y: point.y)
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: p, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1))
            window.sendEvent(event)
        }
        try send(.leftMouseDown, dx: -60)
        try send(.leftMouseDragged)
        XCTAssertFalse(pdf.undo.canUndo)
        XCTAssertEqual(first.annotations.count, 1)
        let esc = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: point, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false, keyCode: 53))
        window.sendEvent(esc)
        try send(.leftMouseUp)
        XCTAssertEqual(pdf.tool, .pointer)
        XCTAssertEqual(pdf.revision, 0)
        XCTAssertEqual(last.annotations.count, 1)
        pdf.tool = .eraser
        try send(.leftMouseDown, dx: -60)
        try send(.leftMouseDragged)
        XCTAssertEqual(first.annotations.count, 1)
        try send(.leftMouseUp)
        XCTAssertEqual(pdf.revision, 1)
        XCTAssertTrue(first.annotations.isEmpty)
        XCTAssertTrue(last.annotations.isEmpty)
        XCTAssertTrue(pdf.session.annotations.sections.isEmpty)
        pdf.undo.undo()
        XCTAssertFalse(pdf.undo.canUndo)
        XCTAssertEqual(pdf.group(hit).count, 2)
        XCTAssertEqual(last.annotations.first?.contents, "原有备注")
        XCTAssertEqual(pdf.session.annotations.sections.map(\.page), [first, last])
        pdf.undo.redo()
        XCTAssertTrue(last.annotations.isEmpty)
    }

    @MainActor func testPointerPassesLinkWidgetAndTextToNativeContent() throws {
        let pdf = PDFController(document: FieldGuide.make(), name: "路由", undo: UndoManager())
        let view = pdf.view
        let page = try pdf.page(1)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 820, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        view.autoScales = true
        view.go(to: page)
        window.display()
        let b = page.bounds(for: .cropBox)
        for (i, kind) in [PDFAnnotationSubtype.link, .widget, .highlight].enumerated() {
            let a = PDFAnnotation(bounds: CGRect(x: b.midX, y: b.midY + CGFloat(i * 40), width: 80, height: 22),
                                  forType: kind, withProperties: nil)
            if kind == .widget { a.widgetFieldType = .text; a.fieldName = "示例" }
            if kind == .link { a.action = PDFActionGoTo(destination: PDFDestination(page: try pdf.page(2), at: .zero)) }
            page.addAnnotation(a)
            let p = view.convert(CGPoint(x: a.bounds.midX, y: a.bounds.midY), from: page)
            let target = try XCTUnwrap(view.hitTest(view.convert(p, to: view.superview)))
            if kind != .highlight {
                XCTAssertFalse(target === view)
                XCTAssertTrue(target.isDescendant(of: view))
            }
            if kind == .highlight {
                pdf.tool = .eraser
                XCTAssertTrue(view.hitTest(view.convert(p, to: view.superview)) === view)
            }
        }
    }
}

extension RegistryTests {
    @MainActor func testURLIndexFindsPersistedGroupAndIncludesNewMembersAfterAnEdit() async throws {
        let input = DocumentFixture.url(), marked = DocumentFixture.url()
        defer { for url in [input, marked] { try? FileManager.default.removeItem(at: url) } }
        try DocumentFixture.write(to: input, pages: 25)
        let doc = try XCTUnwrap(PDFDocument(url: input))
        let name = "NovaPDF.group." + UUID().uuidString
        func segment() -> PDFAnnotation {
            let item = PDFAnnotation(bounds: CGRect(x: 30, y: 320, width: 60, height: 12), forType: .highlight, withProperties: nil)
            item.userName = name
            return item
        }
        for index in [0, 24] { doc.page(at: index)?.addAnnotation(segment()) }
        XCTAssertTrue(doc.write(to: marked))
        let (reopened, lease) = try DocumentFileStore.open(marked)
        let pdf = PDFController(document: reopened, name: "分组", undo: UndoManager(), lease: lease)
        let registry = pdf.session.annotations
        await registry.prepare(lease)
        let saved = try XCTUnwrap(try pdf.page(1).annotations.first)
        XCTAssertEqual(pdf.group(saved).count, 2)
        pdf.add([(try pdf.page(10), segment())], title: "跨页标记")
        XCTAssertEqual(pdf.group(saved).count, 3)
        var scanned = 0
        while registry.scanNext(in: reopened) { scanned += 1 }
        XCTAssertEqual(scanned, 2)
        XCTAssertEqual(registry.sections.compactMap { pdf.number(of: $0.page) }, [1, 10, 25])
        try pdf.delete(saved)
        XCTAssertTrue(registry.sections.isEmpty)
        pdf.undo.undo()
        XCTAssertEqual(pdf.group(saved).count, 3)
    }
}

extension RegistryTests {
    @MainActor func testColdReorderOf1500LinkedPagesReadsOnlyEditablePage() throws {
        let url = DocumentFixture.url()
        defer { try? FileManager.default.removeItem(at: url) }
        try DocumentFixture.write(to: url, pages: 1500) { i in
            let highlight = i == 1 ? "<< /Subtype /Highlight /Rect [30 30 60 60] >>" : ""
            return "/Annots [<< /Subtype /Link /Rect [10 10 20 20] >> \(highlight)]"
        }
        let (doc, lease) = try DocumentFileStore.open(url)
        let pdf = PDFController(document: doc, name: "链接", undo: UndoManager(), lease: lease)
        let index = try XCTUnwrap(SourceAnnotationIndex.read(lease))
        XCTAssertEqual(index.editablePages, IndexSet(integer: 1))
        XCTAssertTrue(index.folioPages.isEmpty)
        try pdf.organize("move", numbers: [2], destination: 1)
        let registry = pdf.session.annotations
        XCTAssertEqual(registry.pageReads, 0)
        while registry.scanNext(in: doc) {}
        XCTAssertEqual(registry.pageReads, 1)
        XCTAssertEqual(registry.sections.first?.page, doc.page(at: 0))
    }
}
