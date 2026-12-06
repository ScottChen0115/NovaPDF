import PDFKit

/// Visual coordinates use the top left of the rotated, visible crop box.
struct PageGeometryEngine: Sendable {
    let crop: CGRect
    let rotation: Int
    let pageToVisual: CGAffineTransform
    let visualToPage: CGAffineTransform

    init(crop: CGRect, media: CGRect, rotation: Int) throws {
        let box = crop.intersection(media)
        guard !box.isEmpty, [box.minX, box.minY, box.width, box.height].allSatisfy(\.isFinite),
              rotation.isMultiple(of: 90) else { throw WorkspaceError("页面裁剪框或旋转角度无效。") }
        self.crop = box
        self.rotation = (rotation % 360 + 360) % 360
        let orientation: CGAffineTransform
        switch self.rotation {
        case 0: orientation = .init(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: 1)
        case 90: orientation = .init(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
        case 180: orientation = .init(a: -1, b: 0, c: 0, d: 1, tx: 1, ty: 0)
        default: orientation = .init(a: 0, b: -1, c: -1, d: 0, tx: 1, ty: 1)
        }
        pageToVisual = CGAffineTransform(translationX: -box.minX, y: -box.minY)
            .concatenating(.init(scaleX: 1 / box.width, y: 1 / box.height))
            .concatenating(orientation)
        visualToPage = pageToVisual.inverted()
    }

    init(_ page: PDFPage) throws {
        try self.init(crop: page.bounds(for: .cropBox), media: page.bounds(for: .mediaBox), rotation: page.rotation)
    }

    var displayedSize: CGSize {
        rotation.isMultiple(of: 180) ? crop.size : CGSize(width: crop.height, height: crop.width)
    }

    func point(x: Double, y: Double) throws -> CGPoint {
        guard (0...1).contains(x), (0...1).contains(y) else { throw WorkspaceError("页面比例超出范围。") }
        return CGPoint(x: x, y: y).applying(visualToPage)
    }
}

extension PageGeometryEngine {
    /// Display points after page rotation, with an upward y axis for AppKit drawing.
    var toDisplay: CGAffineTransform {
        pageToVisual.concatenating(.init(a: displayedSize.width, b: 0, c: 0, d: -displayedSize.height,
                                         tx: 0, ty: displayedSize.height))
    }
    var displayBounds: CGRect { CGRect(origin: .zero, size: displayedSize) }
}
