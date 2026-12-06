import AppKit
import PDFKit

struct SnapGuide: Sendable, Equatable {
    enum Axis: Sendable { case vertical, horizontal }
    let axis: Axis
    let position: CGFloat
    let start: CGFloat
    let end: CGFloat
}

@MainActor struct ObjectGeometrySnapshot {
    let bounds: CGRect
    let startPoint: CGPoint
    let endPoint: CGPoint
    let inkPaths: [NSBezierPath]

    init(annotation: PDFAnnotation) {
        bounds = annotation.bounds
        startPoint = annotation.startPoint
        endPoint = annotation.endPoint
        inkPaths = (annotation.paths ?? []).compactMap { $0.copy() as? NSBezierPath }
    }

    func restore(to annotation: PDFAnnotation) {
        annotation.bounds = bounds
        if annotation.type == "Line" {
            annotation.startPoint = startPoint
            annotation.endPoint = endPoint
        } else if annotation.type == "Ink" {
            for existing in annotation.paths ?? [] { annotation.remove(existing) }
            for path in inkPaths {
                if let copy = path.copy() as? NSBezierPath { annotation.add(copy) }
            }
        }
    }
}

@MainActor enum ObjectGeometry {
    static let snapThreshold: CGFloat = 5

    static func apply(bounds newBounds: CGRect, to annotation: PDFAnnotation, from original: ObjectGeometrySnapshot) {
        let old = original.bounds
        annotation.bounds = newBounds
        guard old.width > 0.01, old.height > 0.01 else { return }
        let sx = newBounds.width / old.width
        let sy = newBounds.height / old.height
        if annotation.type == "Line" {
            annotation.startPoint = CGPoint(x: original.startPoint.x * sx, y: original.startPoint.y * sy)
            annotation.endPoint = CGPoint(x: original.endPoint.x * sx, y: original.endPoint.y * sy)
        } else if annotation.type == "Ink" {
            for existing in annotation.paths ?? [] { annotation.remove(existing) }
            var scale = AffineTransform.identity
            scale.scale(xBy: sx, yBy: sy)
            for path in original.inkPaths {
                guard let copy = path.copy() as? NSBezierPath else { continue }
                copy.transform(using: scale)
                annotation.add(copy)
            }
        }
    }

    static func snap(rect: CGRect, in box: CGRect, siblings: [CGRect],
                     threshold: CGFloat = snapThreshold) -> (CGRect, [SnapGuide]) {
        var result = rect
        var guides = [SnapGuide]()

        let xTargets = [box.minX, box.midX, box.maxX] + siblings.flatMap { [$0.minX, $0.midX, $0.maxX] }
        let xEdges: [(CGFloat, (CGFloat) -> CGFloat)] = [
            (rect.minX, { $0 }),
            (rect.midX, { $0 - rect.width / 2 }),
            (rect.maxX, { $0 - rect.width }),
        ]
        var bestDX: (delta: CGFloat, target: CGFloat, newMinX: CGFloat)?
        for (edge, originFor) in xEdges {
            for target in xTargets {
                let d = abs(target - edge)
                if d <= threshold, bestDX == nil || d < bestDX!.delta {
                    bestDX = (d, target, originFor(target))
                }
            }
        }
        if let best = bestDX {
            result.origin.x = best.newMinX
            guides.append(SnapGuide(axis: .vertical, position: best.target, start: box.minY, end: box.maxY))
        }

        let yTargets = [box.minY, box.midY, box.maxY] + siblings.flatMap { [$0.minY, $0.midY, $0.maxY] }
        let yEdges: [(CGFloat, (CGFloat) -> CGFloat)] = [
            (rect.minY, { $0 }),
            (rect.midY, { $0 - rect.height / 2 }),
            (rect.maxY, { $0 - rect.height }),
        ]
        var bestDY: (delta: CGFloat, target: CGFloat, newMinY: CGFloat)?
        for (edge, originFor) in yEdges {
            for target in yTargets {
                let d = abs(target - edge)
                if d <= threshold, bestDY == nil || d < bestDY!.delta {
                    bestDY = (d, target, originFor(target))
                }
            }
        }
        if let best = bestDY {
            result.origin.y = best.newMinY
            guides.append(SnapGuide(axis: .horizontal, position: best.target, start: box.minX, end: box.maxX))
        }
        return (result, guides)
    }

    static func clone(_ source: PDFAnnotation, offset: CGPoint = .zero, in box: CGRect? = nil) -> PDFAnnotation? {
        guard let copy = source.copy() as? PDFAnnotation else { return nil }
        var rect = source.bounds.offsetBy(dx: offset.x, dy: offset.y)
        if let box {
            rect.origin.x = max(box.minX, min(box.maxX - rect.width, rect.minX))
            rect.origin.y = max(box.minY, min(box.maxY - rect.height, rect.minY))
        }
        copy.bounds = rect
        copy.userName = nil
        copy.popup = nil
        return copy
    }
}
