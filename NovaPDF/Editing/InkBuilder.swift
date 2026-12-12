import AppKit
import PDFKit

struct InkSample: Sendable {
    let point: CGPoint
    let timestamp: TimeInterval
    let pressure: CGFloat
}

enum RecognizedShape: Equatable {
    case line(start: CGPoint, end: CGPoint)
    case rectangle(CGRect)
    case ellipse(CGRect)
}

enum InkBuilder {
    /// Converts raw stroke points into a smooth centripetal Catmull-Rom cubic Bezier path.
    static func smoothPath(from rawPoints: [CGPoint], minimumDistance: CGFloat = 1.2) -> NSBezierPath {
        var pts = [CGPoint]()
        for p in rawPoints {
            if let last = pts.last, hypot(p.x - last.x, p.y - last.y) < minimumDistance { continue }
            pts.append(p)
        }
        if let last = rawPoints.last, let prev = pts.last, last != prev { pts.append(last) }
        let path = NSBezierPath()
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        guard let first = pts.first else { return path }
        path.move(to: first)
        if pts.count == 2 {
            path.line(to: pts[1])
            return path
        }
        guard pts.count >= 3 else { return path }

        let alpha: CGFloat = 0.5
        func knot(_ t: CGFloat, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
            t + pow(max(0.0001, hypot(b.x - a.x, b.y - a.y)), alpha)
        }

        for i in 0..<(pts.count - 1) {
            let p0 = pts[max(0, i - 1)]
            let p1 = pts[i]
            let p2 = pts[i + 1]
            let p3 = pts[min(pts.count - 1, i + 2)]

            let t0: CGFloat = 0
            let t1 = knot(t0, p0, p1)
            let t2 = knot(t1, p1, p2)
            let t3 = knot(t2, p2, p3)

            let dt1 = max(0.0001, t1 - t0)
            let dt2 = max(0.0001, t2 - t1)
            let dt3 = max(0.0001, t3 - t2)

            let m1x = (p2.x - p1.x) / dt2 - (p2.x - p0.x) / (dt1 + dt2) + (p1.x - p0.x) / dt1
            let m1y = (p2.y - p1.y) / dt2 - (p2.y - p0.y) / (dt1 + dt2) + (p1.y - p0.y) / dt1
            let m2x = (p3.x - p2.x) / dt3 - (p3.x - p1.x) / (dt2 + dt3) + (p2.x - p1.x) / dt2
            let m2y = (p3.y - p2.y) / dt3 - (p3.y - p1.y) / (dt2 + dt3) + (p2.y - p1.y) / dt2

            let c1 = CGPoint(x: p1.x + m1x * dt2 / 3, y: p1.y + m1y * dt2 / 3)
            let c2 = CGPoint(x: p2.x - m2x * dt2 / 3, y: p2.y - m2y * dt2 / 3)
            path.curve(to: p2, controlPoint1: c1, controlPoint2: c2)
        }
        return path
    }

    static func inkAnnotation(points: [CGPoint], color: NSColor, lineWidth: CGFloat,
                              highlighter: Bool = false) -> PDFAnnotation? {
        guard points.count > 1 else { return nil }
        let path = smoothPath(from: points)
        let pad = max(2, lineWidth * 0.75)
        let rect = path.bounds.insetBy(dx: -pad, dy: -pad)
        guard !rect.isEmpty else { return nil }
        path.transform(using: AffineTransform(translationByX: -rect.minX, byY: -rect.minY))
        var normalizedPolygons = [[CGPoint]]()
        if !highlighter, rect.width > 0.01, rect.height > 0.01,
           let polygon = VectorInkGeometry.taperedOutlinePolygon(from: points, baseWidth: lineWidth) {
            normalizedPolygons.append(polygon.map {
                CGPoint(x: ($0.x - rect.minX) / rect.width, y: ($0.y - rect.minY) / rect.height)
            })
        }
        return VectorInkAnnotation(
            bounds: rect,
            color: color,
            lineWidth: lineWidth,
            path: path,
            highlighter: highlighter,
            normalizedTaperedPolygons: normalizedPolygons
        )
    }

    static func lineAnnotation(from start: CGPoint, to end: CGPoint, color: NSColor,
                               lineWidth: CGFloat = 2, arrow: Bool) -> PDFAnnotation? {
        guard hypot(end.x - start.x, end.y - start.y) >= 4 else { return nil }
        let pad: CGFloat = arrow ? 12 : 6
        let rect = CGRect(x: min(start.x, end.x) - pad, y: min(start.y, end.y) - pad,
                          width: abs(end.x - start.x) + pad * 2, height: abs(end.y - start.y) + pad * 2)
        let annotation = PDFAnnotation(bounds: rect, forType: .line, withProperties: nil)
        annotation.startPoint = CGPoint(x: start.x - rect.minX, y: start.y - rect.minY)
        annotation.endPoint = CGPoint(x: end.x - rect.minX, y: end.y - rect.minY)
        annotation.startLineStyle = .none
        annotation.endLineStyle = arrow ? .openArrow : .none
        annotation.color = color.withAlphaComponent(1)
        let border = PDFBorder()
        border.lineWidth = lineWidth
        annotation.border = border
        return annotation
    }

    static func circleAnnotation(rect: CGRect, stroke: NSColor, lineWidth: CGFloat = 1.5) -> PDFAnnotation {
        let annotation = PDFAnnotation(bounds: rect, forType: .circle, withProperties: nil)
        annotation.color = stroke.withAlphaComponent(1)
        let border = PDFBorder()
        border.lineWidth = lineWidth
        annotation.border = border
        return annotation
    }

    static func redactionAnnotation(rect: CGRect) -> PDFAnnotation {
        let annotation = PDFAnnotation(bounds: rect, forType: .square, withProperties: nil)
        annotation.color = NSColor.systemRed
        annotation.interiorColor = NSColor.systemRed.withAlphaComponent(0.18)
        let border = PDFBorder()
        border.lineWidth = 1.5
        border.style = .dashed
        annotation.border = border
        annotation.tag("redaction")
        return annotation
    }

    /// Detects if a freehand stroke closely approximates a straight line, rectangle, or ellipse.
    static func recognizeShape(from points: [CGPoint]) -> RecognizedShape? {
        guard points.count >= 4, let first = points.first, let last = points.last else { return nil }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        var length: CGFloat = 0
        for i in 1..<points.count {
            let p = points[i]
            minX = min(minX, p.x); maxX = max(maxX, p.x)
            minY = min(minY, p.y); maxY = max(maxY, p.y)
            length += hypot(p.x - points[i - 1].x, p.y - points[i - 1].y)
        }
        let bounds = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        let chord = hypot(last.x - first.x, last.y - first.y)
        guard length >= 20 else { return nil }

        // 1. Straight line check
        if chord >= 20, chord / length > 0.94 {
            let maxDeviation = points.map { pointToSegmentDistance($0, first, last) }.max() ?? 0
            if maxDeviation <= max(5, chord * 0.06) {
                return .line(start: first, end: last)
            }
        }

        // 2. Closed shape check (rectangle vs ellipse)
        let diag = hypot(bounds.width, bounds.height)
        guard bounds.width >= 16, bounds.height >= 16, chord <= max(18, diag * 0.25) else { return nil }
        let cx = bounds.midX, cy = bounds.midY
        let rx = bounds.width / 2, ry = bounds.height / 2
        let ellipseError = points.reduce(CGFloat(0)) { acc, p in
            let nx = (p.x - cx) / rx, ny = (p.y - cy) / ry
            return acc + abs(hypot(nx, ny) - 1)
        } / CGFloat(points.count)
        let rectError = points.reduce(CGFloat(0)) { acc, p in
            let d = min(min(abs(p.x - bounds.minX), abs(p.x - bounds.maxX)),
                        min(abs(p.y - bounds.minY), abs(p.y - bounds.maxY)))
            return acc + d / max(1, min(rx, ry))
        } / CGFloat(points.count)
        if rectError < 0.22 && rectError <= ellipseError { return .rectangle(bounds) }
        if ellipseError < 0.22 { return .ellipse(bounds) }
        return nil
    }

    private static func pointToSegmentDistance(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let len2 = dx * dx + dy * dy
        guard len2 > 0.0001 else { return hypot(p.x - a.x, p.y - a.y) }
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2))
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }
}
