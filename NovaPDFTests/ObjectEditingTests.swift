import CryptoKit
import PDFKit
import XCTest
@testable import NovaPDF

final class ObjectEditingTests: XCTestCase {
    @MainActor private func makeController() -> PDFController {
        PDFController(document: FieldGuide.make(), name: "编辑对象.pdf", undo: UndoManager())
    }

    @MainActor func testUniversalTransformInkAndLineRescalingAndUndo() throws {
        let pdf = makeController()
        let page = try pdf.page(1)

        // 1. Smooth Catmull-Rom Ink annotation + rescaling
        let rawPoints = [CGPoint(x: 40, y: 100), CGPoint(x: 60, y: 115), CGPoint(x: 85, y: 108), CGPoint(x: 110, y: 125)]
        let ink = try XCTUnwrap(InkBuilder.inkAnnotation(points: rawPoints, color: Ink.sky.color, lineWidth: 2.2))
        pdf.add([(page, ink)], title: "自由画笔")
        XCTAssertTrue(ink.isTransformableObject)
        XCTAssertTrue(ink.isResizableObject)

        let beforeInk = ObjectGeometrySnapshot(annotation: ink)
        let doubled = CGRect(x: beforeInk.bounds.minX + 20, y: beforeInk.bounds.minY + 10,
                             width: beforeInk.bounds.width * 2, height: beforeInk.bounds.height * 2)
        ObjectGeometry.apply(bounds: doubled, to: ink, from: beforeInk)
        let afterInk = ObjectGeometrySnapshot(annotation: ink)
        XCTAssertEqual(ink.bounds.width, doubled.width, accuracy: 0.5)
        XCTAssertGreaterThan(ink.paths?.first?.bounds.width ?? 0, (beforeInk.inkPaths.first?.bounds.width ?? 0) * 1.5)
        beforeInk.restore(to: ink)
        XCTAssertEqual(ink.bounds, beforeInk.bounds)
        afterInk.restore(to: ink)
        XCTAssertEqual(ink.bounds, doubled)

        // 2. Arrow line annotation + endpoint rescaling
        let arrow = try XCTUnwrap(InkBuilder.lineAnnotation(from: CGPoint(x: 50, y: 200),
                                                            to: CGPoint(x: 150, y: 240),
                                                            color: Ink.rose.color, arrow: true))
        pdf.add([(page, arrow)], title: "箭头")
        XCTAssertEqual(arrow.endLineStyle, .openArrow)
        let beforeArrow = ObjectGeometrySnapshot(annotation: arrow)
        let wider = CGRect(x: beforeArrow.bounds.minX, y: beforeArrow.bounds.minY,
                           width: beforeArrow.bounds.width * 2, height: beforeArrow.bounds.height)
        ObjectGeometry.apply(bounds: wider, to: arrow, from: beforeArrow)
        XCTAssertEqual(arrow.endPoint.x, beforeArrow.endPoint.x * 2, accuracy: 0.5)

        // 3. Copy / Paste & Z-order
        pdf.select(arrow)
        XCTAssertTrue(pdf.copySelectedObject())
        let pasted = try XCTUnwrap(try pdf.pasteCopiedObject())
        XCTAssertFalse(pasted === arrow)
        XCTAssertEqual(pasted.type, "Line")
        try pdf.reorderObject(pasted, action: .sendToBack)
        XCTAssertTrue(page.annotations.first === pasted)
        pdf.undo.undo()
        XCTAssertTrue(page.annotations.last === pasted)
    }

    @MainActor func testSmartGuidesSnapToPageCenterAndSiblingEdge() {
        let box = CGRect(x: 0, y: 0, width: 400, height: 600)
        let sibling = CGRect(x: 120, y: 300, width: 80, height: 40)
        let candidate = CGRect(x: 123, y: 282, width: 60, height: 36) // minX within 3pt of sibling.minX; midY = 300 (page center)
        let (snapped, guides) = ObjectGeometry.snap(rect: candidate, in: box, siblings: [sibling])
        XCTAssertEqual(snapped.minX, 120, accuracy: 0.01)
        XCTAssertEqual(snapped.midY, 300, accuracy: 0.01)
        XCTAssertEqual(guides.count, 2)
    }

    func testInkBuilderRecognizesLineAndRectangle() {
        let linePoints = (0...10).map { i in CGPoint(x: CGFloat(i) * 10, y: CGFloat(i) * 5 + (i % 2 == 0 ? 0.5 : -0.5)) }
        if case .line = InkBuilder.recognizeShape(from: linePoints) {
            // expected
        } else {
            XCTFail("Expected straight line recognition")
        }

        let rectPoints: [CGPoint] = [
            CGPoint(x: 10, y: 10), CGPoint(x: 60, y: 10), CGPoint(x: 110, y: 10),
            CGPoint(x: 110, y: 40), CGPoint(x: 110, y: 70),
            CGPoint(x: 60, y: 70), CGPoint(x: 10, y: 70),
            CGPoint(x: 10, y: 40), CGPoint(x: 12, y: 12)
        ]
        if case .rectangle(let r) = InkBuilder.recognizeShape(from: rectPoints) {
            XCTAssertEqual(r.width, 100, accuracy: 2)
            XCTAssertEqual(r.height, 60, accuracy: 2)
        } else {
            XCTFail("Expected rectangle recognition")
        }
    }

    @MainActor func testSignatureVaultEncryptionAndVectorSeals() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("NovaSigTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = SymmetricKey(size: .bits256)
        let vault = SignatureVault(directory: dir, keyProvider: { key })

        let stroke = [CGPoint(x: 10, y: 20), CGPoint(x: 40, y: 60), CGPoint(x: 90, y: 30)]
        let sig = SavedSignature(label: "测试签名", canvasSize: CGSize(width: 200, height: 100), strokes: [stroke])
        try vault.save(sig)

        let loaded = try vault.list()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded.first?.label, "测试签名")
        XCTAssertEqual(loaded.first?.cgStrokes.first?.count, 3)

        // Verify stored file on disk is encrypted (does not contain plaintext label)
        let fileURL = dir.appendingPathComponent("\(sig.id.uuidString).novasig")
        let raw = try Data(contentsOf: fileURL)
        XCTAssertNil(String(data: raw, encoding: .utf8)?.range(of: "测试签名"))

        try vault.delete(id: sig.id)
        XCTAssertTrue(try vault.list().isEmpty)

        // Verify both rectangular & circular vector seals render valid CGImages
        let (rectSeal, rectSize) = try SignatureVault.renderSeal(title: "已审阅", subtitle: "2026-12-06", color: StampPreset.reviewed.color, circular: false)
        XCTAssertGreaterThan(rectSeal.width, 0)
        XCTAssertGreaterThan(rectSize.width, 40)

        let (circSeal, circSize) = try SignatureVault.renderSeal(title: "机密", subtitle: "法务部", color: StampPreset.confidential.color, circular: true)
        XCTAssertGreaterThan(circSeal.width, 0)
        XCTAssertEqual(circSize.width, circSize.height)
    }

    @MainActor func testOutlineEditorAddRenameDeleteAndUndo() throws {
        let pdf = makeController()
        let initialCount = pdf.outline.count
        try pdf.addBookmark(title: "附录 A", page: try pdf.page(3))
        XCTAssertEqual(pdf.outline.count, initialCount + 1)
        XCTAssertEqual(pdf.outline.last?.title, "附录 A")

        try pdf.renameBookmark(path: [initialCount], to: "附录 A（修订）")
        XCTAssertEqual(pdf.outline.last?.title, "附录 A（修订）")

        try pdf.removeBookmark(path: [initialCount])
        XCTAssertEqual(pdf.outline.count, initialCount)

        pdf.undo.undo()
        XCTAssertEqual(pdf.outline.count, initialCount + 1)
        XCTAssertEqual(pdf.outline.last?.title, "附录 A（修订）")
    }
}
