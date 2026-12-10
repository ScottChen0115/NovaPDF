import PDFKit
import XCTest
@testable import NovaPDF

final class GeometryTests: XCTestCase {
    private let crop = CGRect(x: -30, y: 40, width: 700, height: 520)
    private let marker = CGRect(x: 80, y: 170, width: 16, height: 16)

    @MainActor private func fixture() throws -> PDFDocument {
        func stream(_ body: String) -> String {
            "<< /Length \(body.utf8.count) >>\nstream\n\(body)\nendstream"
        }
        let content = "1 0 0 rg 80 170 16 16 re f"
        var objects = [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Kids [4 0 R 5 0 R 6 0 R 7 0 R] /Count 4 >>",
            stream(content)
        ]
        for i in 0..<4 {
            objects.append("<< /Type /Page /Parent 2 0 R /MediaBox [-80 -40 770 680] /CropBox [-30 40 670 560] /Rotate \(i * 90) /Contents 3 0 R >>")
        }
        var bytes = Data("%PDF-1.4\n".utf8), offsets = [Int]()
        for (i, obj) in objects.enumerated() {
            offsets.append(bytes.count)
            bytes.append(Data("\(i + 1) 0 obj\n\(obj)\nendobj\n".utf8))
        }
        let start = bytes.count
        let xref = offsets.map { String(format: "%010d 00000 n \n", $0) }.joined()
        let size = objects.count + 1
        bytes.append(Data("xref\n0 \(size)\n0000000000 65535 f \n\(xref)trailer\n<< /Size \(size) /Root 1 0 R >>\nstartxref\n\(start)\n%%EOF\n".utf8))
        return try XCTUnwrap(PDFDocument(data: bytes))
    }

    @MainActor func testFourRotationsAgainstQuartzAndRenderedLandmark() throws {
        let document = try fixture()
        for index in 0..<4 {
            let page = try XCTUnwrap(document.page(at: index))
            let source = try XCTUnwrap(page.pageRef)
            XCTAssertEqual(source.rotationAngle, Int32(index * 90))
            let engine = try PageGeometryEngine(page)
            XCTAssertEqual(engine.crop, crop)
            let size = engine.displayedSize
            let reference = source.getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: size),
                                                       rotate: 0, preserveAspectRatio: true)
            for i in 0...10 {
                for j in 0...10 {
                    let x = Double(i) / 10, y = Double(j) / 10
                    let pagePoint = try engine.point(x: x, y: y)
                    let pixel = pagePoint.applying(reference)
                    XCTAssertEqual(pixel.x, x * size.width, accuracy: 1e-6)
                    XCTAssertEqual(pixel.y, (1 - y) * size.height, accuracy: 1e-6)
                }
            }
            let point = CGPoint(x: marker.midX, y: marker.midY).applying(engine.pageToVisual)
            let image = try PageRendering.image(page, scale: 1)
            let sample = CGRect(x: floor(point.x * size.width), y: floor(point.y * size.height), width: 1, height: 1)
            let slice = try XCTUnwrap(image.cropping(to: sample))
            let ctx = try PageRendering.context(width: 1, height: 1)
            ctx.draw(slice, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            let rgb = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
            XCTAssertGreaterThan(rgb[0], 220)
            XCTAssertGreaterThan(Int(rgb[0]) - Int(rgb[1]), 150, "Marker missing at rotation \(page.rotation)")
        }
    }

    @MainActor func testPDFViewHitAndRoundTripInContinuousAndTwoUp() throws {
        let document = try fixture()
        let view = PDFView()
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 650),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        view.document = document
        view.displayBox = .cropBox
        view.autoScales = false
        for mode in [PDFDisplayMode.singlePageContinuous, .twoUpContinuous] {
            view.displayMode = mode
            for scale in [0.45, 0.7] {
                view.scaleFactor = scale
                for index in 0..<4 {
                    let page = try XCTUnwrap(document.page(at: index))
                    view.go(to: page)
                    view.layoutDocumentView()
                    let engine = try PageGeometryEngine(page)
                    let p = try engine.point(x: 0.43, y: 0.52)
                    let position = view.convert(p, from: page)
                    XCTAssertTrue(view.page(for: position, nearest: false) === page)
                    let result = view.convert(position, to: page).applying(engine.pageToVisual)
                    XCTAssertEqual(result.x, 0.43, accuracy: 1e-6)
                    XCTAssertEqual(result.y, 0.52, accuracy: 1e-6)
                }
            }
        }
    }
}

extension GeometryTests {
    @MainActor func testAgentCoordinatesPreserveLegacyNotesAndSupportRotatedCrop() async throws {
        let pdf = PDFController(document: try fixture(), name: "坐标", undo: UndoManager())
        let executor = PDFToolExecutor(pdf: pdf, confirm: { _ in false })
        for (space, expected) in [("", CGPoint(x: 90, y: 176)),
                                  (",\"coordinate_space\":\"visual_crop\"", CGPoint(x: 180, y: 144))] {
            let json = "{\"page_number\":2,\"x_ratio\":0.2,\"y_ratio\":0.3,\"note_text\":\"锚点\"\(space)}"
            let call = ToolCall(id: UUID().uuidString, function: FunctionCall(name: "add_page_note", arguments: json))
            let page = try pdf.page(2)
            let count = page.annotations.count
            _ = try await executor.execute(call)
            XCTAssertEqual(page.annotations.count, count)
            try pdf.stagedDiff.acceptCurrent(in: pdf)
            let note = try XCTUnwrap(page.annotations.last(where: { $0.type == "Text" }))
            XCTAssertEqual(note.bounds.minX, expected.x, accuracy: 1e-6)
            XCTAssertEqual(note.bounds.minY, expected.y, accuracy: 1e-6)
        }
    }
}

extension GeometryTests {
    @MainActor func testRotatedDecorationsUseDisplayedTopAndBottom() throws {
        let pdf = PDFController(document: FieldGuide.make(), name: "旋转", undo: UndoManager())
        let page = try pdf.page(1)
        page.setBounds(CGRect(x: -20, y: -30, width: 500, height: 460), for: .mediaBox)
        page.setBounds(CGRect(x: -10, y: -15, width: 400, height: 320), for: .cropBox)
        for angle in [90, 180, 270] {
            page.rotation = angle
            let g = try PageGeometryEngine(page)
            var style = Decoration()
            style.header = "页眉"
            let items = try pdf.decorations(style, role: "folio", page: page, number: 1)
            XCTAssertEqual(items[0].bounds.applying(g.toDisplay).midX, g.displayedSize.width / 2, accuracy: 0.01)
            XCTAssertEqual(items[0].bounds.applying(g.toDisplay).maxY, g.displayedSize.height - 10, accuracy: 0.01)
            XCTAssertEqual(items[1].bounds.applying(g.toDisplay).minY, 10, accuracy: 0.01)
            XCTAssertEqual(try pdf.decorations(style, role: "watermark", page: page, number: 1).first?.bounds, g.crop)
        }
    }
}
