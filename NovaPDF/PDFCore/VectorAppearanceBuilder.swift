import AppKit
import CoreGraphics
import CoreText
import Foundation
import PDFKit

/// Helpers for constructing clean PDF annotations that never serialize `.clear` as black `/C [0 0 0]`
/// and always emit crisp vector CoreGraphics/CoreText appearances (`/AP`) on render and save.
enum VectorShapeHelper {
    /// Removes stroke color key cleanly when transparent so PDFKit never writes `/C [0 0 0]`.
    static func applyStroke(_ stroke: NSColor?, lineWidth: CGFloat, to annotation: PDFAnnotation) {
        let visible = stroke.map { ($0.usingColorSpace(.sRGB)?.alphaComponent ?? $0.alphaComponent) > 0.01 } ?? false
        let border = PDFBorder()
        if visible, let stroke {
            annotation.color = stroke
            border.lineWidth = max(0.5, lineWidth)
        } else {
            annotation.removeValue(forAnnotationKey: .color)
            border.lineWidth = 0
        }
        annotation.border = border
    }

    static func applyFill(_ fill: NSColor?, to annotation: PDFAnnotation) {
        let visible = fill.map { ($0.usingColorSpace(.sRGB)?.alphaComponent ?? $0.alphaComponent) > 0.01 } ?? false
        if visible, let fill {
            annotation.interiorColor = fill
        } else {
            annotation.removeValue(forAnnotationKey: .interiorColor)
        }
    }

    /// Creates a crisp vector rectangle annotation (opaque fill or stroked frame) without black-border artifacts.
    static func makeRectangle(bounds: CGRect, fill: NSColor?, stroke: NSColor?, lineWidth: CGFloat = 1.5) -> PDFAnnotation {
        let annotation = VectorRectAnnotation(bounds: bounds, fill: fill, stroke: stroke, lineWidth: lineWidth)
        return annotation
    }
}

/// Custom vector rectangle annotation whose `draw(with:in:)` renders pure CoreGraphics paths
/// and causes PDFKit to serialize a clean vector `/AP` stream with zero unintended black borders.
final class VectorRectAnnotation: PDFAnnotation {
    private var hasFill: Bool
    private var hasStroke: Bool

    init(bounds: CGRect, fill: NSColor?, stroke: NSColor?, lineWidth: CGFloat = 1.5) {
        self.hasFill = fill.map { ($0.usingColorSpace(.sRGB)?.alphaComponent ?? $0.alphaComponent) > 0.01 } ?? false
        self.hasStroke = stroke.map { ($0.usingColorSpace(.sRGB)?.alphaComponent ?? $0.alphaComponent) > 0.01 } ?? false
        super.init(bounds: bounds, forType: .square, withProperties: nil)
        shouldDisplay = true
        shouldPrint = true
        VectorShapeHelper.applyFill(hasFill ? fill : nil, to: self)
        VectorShapeHelper.applyStroke(hasStroke ? stroke : nil, lineWidth: lineWidth, to: self)
    }

    required init?(coder: NSCoder) {
        self.hasFill = coder.decodeBool(forKey: "NovaRectHasFill")
        self.hasStroke = coder.decodeBool(forKey: "NovaRectHasStroke")
        super.init(coder: coder)
    }

    override func encode(with coder: NSCoder) {
        super.encode(with: coder)
        coder.encode(hasFill, forKey: "NovaRectHasFill")
        coder.encode(hasStroke, forKey: "NovaRectHasStroke")
    }

    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        context.saveGState()
        if let fill = interiorColor, (fill.usingColorSpace(.sRGB)?.alphaComponent ?? fill.alphaComponent) > 0.01 {
            context.setFillColor(fill.cgColor)
            context.fill(bounds)
        }
        let width = border?.lineWidth ?? 0
        if width > 0.01, hasStroke,
           let stroke = value(forAnnotationKey: .color) as? NSColor ?? (hasStroke ? color : nil),
           (stroke.usingColorSpace(.sRGB)?.alphaComponent ?? stroke.alphaComponent) > 0.01 {
            context.setStrokeColor(stroke.cgColor)
            context.setLineWidth(width)
            context.stroke(bounds.insetBy(dx: width / 2, dy: width / 2))
        }
        context.restoreGState()
    }
}

/// Crisp CoreText-backed FreeText annotation.
/// Avoids PDFKit's blurry CJK fallback and black `/C [0 0 0]` border bug by removing `/C`,
/// setting zero border width, and drawing pure vector CoreText glyphs into the context
/// (which PDFKit embeds as a standard vector Form XObject `/AP` on save).
final class VectorFreeTextAnnotation: PDFAnnotation {
    private var preferredLineSpacing: CGFloat

    init(bounds: CGRect, text: String, font: NSFont, fontColor: NSColor,
         alignment: NSTextAlignment = .left, lineSpacing: CGFloat = 0, rotation: Int = 0) {
        self.preferredLineSpacing = lineSpacing
        super.init(bounds: bounds, forType: .freeText, withProperties: nil)
        shouldDisplay = true
        shouldPrint = true
        contents = text
        self.font = font
        self.fontColor = fontColor
        self.alignment = alignment
        // Never set `color = .clear` (PDFKit serializes that as black `/C [0 0 0]`).
        removeValue(forAnnotationKey: .color)
        let border = PDFBorder()
        border.lineWidth = 0
        self.border = border
        if rotation != 0 {
            setValue(rotation, forAnnotationKey: .init(rawValue: "/Rotate"))
        }
    }

    required init?(coder: NSCoder) {
        self.preferredLineSpacing = CGFloat(coder.decodeDouble(forKey: "NovaLineSpacing"))
        super.init(coder: coder)
    }

    override func encode(with coder: NSCoder) {
        super.encode(with: coder)
        coder.encode(Double(preferredLineSpacing), forKey: "NovaLineSpacing")
    }

    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        let text = contents ?? ""
        guard !text.isEmpty, bounds.width > 1, bounds.height > 1 else { return }

        let activeFont = font ?? NSFont.systemFont(ofSize: 12)
        let activeColor = fontColor ?? .black
        let rotateVal = (value(forAnnotationKey: .init(rawValue: "/Rotate")) as? Int ?? 0) % 360
        let normalizedRotation = (rotateVal + 360) % 360

        context.saveGState()
        context.translateBy(x: bounds.minX, y: bounds.minY)
        let drawSize: CGSize
        switch normalizedRotation {
        case 90:
            context.translateBy(x: bounds.width, y: 0)
            context.rotate(by: .pi / 2)
            drawSize = CGSize(width: bounds.height, height: bounds.width)
        case 180:
            context.translateBy(x: bounds.width, y: bounds.height)
            context.rotate(by: .pi)
            drawSize = bounds.size
        case 270:
            context.translateBy(x: 0, y: bounds.height)
            context.rotate(by: -.pi / 2)
            drawSize = CGSize(width: bounds.height, height: bounds.width)
        default:
            drawSize = bounds.size
        }

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineBreakMode = .byWordWrapping
        if preferredLineSpacing > 0 {
            paragraph.lineSpacing = preferredLineSpacing
        }

        let attributed = NSAttributedString(string: text, attributes: [
            .font: activeFont,
            .foregroundColor: activeColor,
            .paragraphStyle: paragraph,
        ])
        let setter = CTFramesetterCreateWithAttributedString(attributed as CFAttributedString)
        let insetRect = CGRect(x: 1, y: 0, width: max(1, drawSize.width - 2), height: max(1, drawSize.height))
        let path = CGPath(rect: insetRect, transform: nil)
        let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), path, nil)
        context.textMatrix = .identity
        CTFrameDraw(frame, context)
        context.restoreGState()
    }
}

/// Serializable vector payload for stamps (watermarks, seals, vector signatures).
/// Drawn purely with CoreGraphics/CoreText in `draw(with:in:)` so zoom stays infinitely sharp
/// and PDFKit writes a standard vector `/AP` Form XObject on save.
enum VectorStampPayload: Codable, Sendable {
    struct Point: Codable, Sendable {
        let x: CGFloat
        let y: CGFloat
    }
    case watermark(
        text: String,
        red: CGFloat, green: CGFloat, blue: CGFloat,
        opacity: CGFloat,
        rotation: Double,
        tiled: Bool,
        pageRotation: Int,
        designWidth: CGFloat,
        designHeight: CGFloat
    )
    case seal(
        title: String,
        subtitle: String,
        red: CGFloat, green: CGFloat, blue: CGFloat,
        circular: Bool,
        designWidth: CGFloat,
        designHeight: CGFloat
    )
    case signature(
        strokes: [[Point]],
        red: CGFloat, green: CGFloat, blue: CGFloat,
        designWidth: CGFloat,
        designHeight: CGFloat
    )
}

final class VectorStampAnnotation: PDFAnnotation {
    let payload: VectorStampPayload

    init(bounds: CGRect, role: String, payload: VectorStampPayload) {
        self.payload = payload
        super.init(bounds: bounds, forType: .stamp, withProperties: nil)
        shouldDisplay = true
        shouldPrint = true
        tag(role)
    }

    required init?(coder: NSCoder) {
        guard let data = coder.decodeObject(of: NSData.self, forKey: "NovaVectorStampPayload") as Data?,
              let decoded = try? JSONDecoder().decode(VectorStampPayload.self, from: data)
        else { return nil }
        self.payload = decoded
        super.init(coder: coder)
    }

    override func encode(with coder: NSCoder) {
        super.encode(with: coder)
        if let data = try? JSONEncoder().encode(payload) {
            coder.encode(data as NSData, forKey: "NovaVectorStampPayload")
        }
    }

    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        guard bounds.width > 0.5, bounds.height > 0.5 else { return }
        context.saveGState()
        context.translateBy(x: bounds.minX, y: bounds.minY)

        switch payload {
        case let .watermark(text, red, green, blue, opacity, rotation, tiled, pageRotation, designWidth, designHeight):
            let sx = bounds.width / max(1, designWidth)
            let sy = bounds.height / max(1, designHeight)
            context.scaleBy(x: sx, y: sy)

            let displayW: CGFloat
            let displayH: CGFloat
            switch (pageRotation % 360 + 360) % 360 {
            case 90:
                context.translateBy(x: designWidth, y: 0)
                context.rotate(by: .pi / 2)
                displayW = designHeight
                displayH = designWidth
            case 180:
                context.translateBy(x: designWidth, y: designHeight)
                context.rotate(by: .pi)
                displayW = designWidth
                displayH = designHeight
            case 270:
                context.translateBy(x: 0, y: designHeight)
                context.rotate(by: -.pi / 2)
                displayW = designHeight
                displayH = designWidth
            default:
                displayW = designWidth
                displayH = designHeight
            }

            let fontSize = min(48, displayW / 8)
            let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
            let color = NSColor(srgbRed: red, green: green, blue: blue, alpha: opacity)
            let attr = NSAttributedString(string: text, attributes: [
                .font: font,
                .foregroundColor: color,
            ])
            let line = CTLineCreateWithAttributedString(attr)
            var ascent: CGFloat = 0, descent: CGFloat = 0
            let lineWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
            let columns = tiled ? 3 : 1
            let rows = tiled ? 4 : 1
            let radians = CGFloat(rotation) * .pi / 180.0

            for row in 0..<rows {
                for col in 0..<columns {
                    context.saveGState()
                    let cx = (CGFloat(col) + 0.5) * displayW / CGFloat(columns)
                    let cy = (CGFloat(row) + 0.5) * displayH / CGFloat(rows)
                    context.translateBy(x: cx, y: cy)
                    context.rotate(by: radians)
                    let factor = min(1, displayW / (CGFloat(columns) * max(1, lineWidth) * 1.12))
                    context.scaleBy(x: factor, y: factor)
                    context.textMatrix = .identity
                    context.textPosition = CGPoint(x: -lineWidth / 2, y: -(ascent - descent) / 2)
                    CTLineDraw(line, context)
                    context.restoreGState()
                }
            }

        case let .seal(title, subtitle, red, green, blue, circular, designWidth, designHeight):
            let sx = bounds.width / max(1, designWidth)
            let sy = bounds.height / max(1, designHeight)
            context.scaleBy(x: sx, y: sy)
            let color = NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
            let size = CGSize(width: designWidth, height: designHeight)
            drawVectorSeal(in: context, title: title, subtitle: subtitle, color: color, circular: circular, size: size)

        case let .signature(strokes, red, green, blue, designWidth, designHeight):
            let sx = bounds.width / max(1, designWidth)
            let sy = bounds.height / max(1, designHeight)
            context.scaleBy(x: sx, y: sy)
            let color = NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
            context.setFillColor(color.cgColor)
            context.setStrokeColor(color.cgColor)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            for stroke in strokes where stroke.count > 1 {
                let flipped = stroke.map { CGPoint(x: $0.x, y: designHeight - $0.y) }
                if let tapered = VectorInkGeometry.taperedOutlinePath(from: flipped, baseWidth: 2.6) {
                    context.addPath(tapered)
                    context.fillPath()
                } else {
                    let path = VectorInkGeometry.smoothCGPath(from: flipped, minimumDistance: 0.8)
                    context.addPath(path)
                    context.setLineWidth(2.6)
                    context.strokePath()
                }
            }
        }

        context.restoreGState()
    }

    private func drawVectorSeal(in ctx: CGContext, title: String, subtitle: String,
                                color: NSColor, circular: Bool, size: CGSize) {
        ctx.setStrokeColor(color.cgColor)
        if circular {
            let outerRect = CGRect(origin: .zero, size: size).insetBy(dx: 5, dy: 5)
            ctx.setLineWidth(3.2)
            ctx.strokeEllipse(in: outerRect)
            ctx.setLineWidth(1.0)
            ctx.strokeEllipse(in: outerRect.insetBy(dx: 5, dy: 5))

            drawCenteredLine("★", font: NSFont.systemFont(ofSize: 28, weight: .bold),
                             color: color, centerX: size.width / 2, centerY: size.height / 2 + 2, in: ctx)
            drawCenteredLine(title, font: NSFont.systemFont(ofSize: 15, weight: .bold),
                             color: color, centerX: size.width / 2, centerY: size.height - 27, in: ctx)
            if !subtitle.isEmpty {
                drawCenteredLine(subtitle, font: NSFont.monospacedSystemFont(ofSize: 10, weight: .medium),
                                 color: color, centerX: size.width / 2, centerY: 28, in: ctx)
            }
        } else {
            let outer = CGPath(roundedRect: CGRect(origin: .zero, size: size).insetBy(dx: 2.5, dy: 2.5),
                               cornerWidth: 5, cornerHeight: 5, transform: nil)
            ctx.addPath(outer)
            ctx.setLineWidth(2.6)
            ctx.strokePath()

            let inner = CGPath(roundedRect: CGRect(origin: .zero, size: size).insetBy(dx: 5.5, dy: 5.5),
                               cornerWidth: 3, cornerHeight: 3, transform: nil)
            ctx.addPath(inner)
            ctx.setLineWidth(0.8)
            ctx.strokePath()

            let titleCenterY: CGFloat = subtitle.isEmpty ? size.height / 2 : size.height - 24
            drawCenteredLine(title, font: NSFont.systemFont(ofSize: 24, weight: .bold),
                             color: color, centerX: size.width / 2, centerY: titleCenterY, in: ctx)
            if !subtitle.isEmpty {
                drawCenteredLine(subtitle, font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .medium),
                                 color: color.withAlphaComponent(0.85), centerX: size.width / 2, centerY: 16, in: ctx)
            }
        }
    }

    private func drawCenteredLine(_ text: String, font: NSFont, color: NSColor,
                                  centerX: CGFloat, centerY: CGFloat, in ctx: CGContext) {
        let attr = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
        let line = CTLineCreateWithAttributedString(attr)
        var ascent: CGFloat = 0, descent: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: centerX - width / 2, y: centerY - (ascent - descent) / 2)
        CTLineDraw(line, ctx)
    }
}

/// Pure vector ink annotation supporting:
/// - `CGBlendMode.multiply` for translucent highlighter strokes (preserving crisp black text underneath)
/// - Velocity-sensitive tapered vector outlines for calligraphic freehand pen strokes
final class VectorInkAnnotation: PDFAnnotation {
    let isMultiplyHighlighter: Bool
    private var normalizedTaperedPoints: [[CGPoint]]

    init(bounds: CGRect, color: NSColor, lineWidth: CGFloat, path: NSBezierPath,
         highlighter: Bool, normalizedTaperedPolygons: [[CGPoint]] = []) {
        self.isMultiplyHighlighter = highlighter
        self.normalizedTaperedPoints = normalizedTaperedPolygons
        super.init(bounds: bounds, forType: .ink, withProperties: nil)
        shouldDisplay = true
        shouldPrint = true
        self.color = highlighter ? color.withAlphaComponent(0.42) : color.withAlphaComponent(1)
        let border = PDFBorder()
        border.lineWidth = lineWidth
        self.border = border
        add(path)
        if highlighter { tag("highlighterPen") }
    }

    required init?(coder: NSCoder) {
        self.isMultiplyHighlighter = coder.decodeBool(forKey: "NovaInkMultiply")
        if let raw = coder.decodeObject(of: NSData.self, forKey: "NovaInkTapered") as Data?,
           let decoded = try? JSONDecoder().decode([[VectorStampPayload.Point]].self, from: raw) {
            self.normalizedTaperedPoints = decoded.map { $0.map { CGPoint(x: $0.x, y: $0.y) } }
        } else {
            self.normalizedTaperedPoints = []
        }
        super.init(coder: coder)
    }

    override func encode(with coder: NSCoder) {
        super.encode(with: coder)
        coder.encode(isMultiplyHighlighter, forKey: "NovaInkMultiply")
        let encoded = normalizedTaperedPoints.map { $0.map { VectorStampPayload.Point(x: $0.x, y: $0.y) } }
        if let raw = try? JSONEncoder().encode(encoded) {
            coder.encode(raw as NSData, forKey: "NovaInkTapered")
        }
    }

    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        context.saveGState()
        context.translateBy(x: bounds.minX, y: bounds.minY)
        if isMultiplyHighlighter {
            context.setBlendMode(.multiply)
            let baseColor = color.usingColorSpace(.sRGB) ?? color
            let alpha = min(0.55, max(0.32, baseColor.alphaComponent))
            context.setStrokeColor(baseColor.withAlphaComponent(alpha).cgColor)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.setLineWidth(border?.lineWidth ?? 12)
            for bezier in paths ?? [] {
                context.addPath(VectorInkGeometry.cgPath(from: bezier))
                context.strokePath()
            }
        } else if !normalizedTaperedPoints.isEmpty {
            context.setFillColor(color.cgColor)
            for polygon in normalizedTaperedPoints where polygon.count >= 3 {
                let path = CGMutablePath()
                let first = CGPoint(x: polygon[0].x * bounds.width, y: polygon[0].y * bounds.height)
                path.move(to: first)
                for p in polygon.dropFirst() {
                    path.addLine(to: CGPoint(x: p.x * bounds.width, y: p.y * bounds.height))
                }
                path.closeSubpath()
                context.addPath(path)
                context.fillPath()
            }
        } else {
            context.setStrokeColor(color.cgColor)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.setLineWidth(border?.lineWidth ?? 2.2)
            for bezier in paths ?? [] {
                context.addPath(VectorInkGeometry.cgPath(from: bezier))
                context.strokePath()
            }
        }
        context.restoreGState()
    }
}

/// Geometry utilities for smooth and velocity-tapered vector ink strokes.
enum VectorInkGeometry {
    static func cgPath(from bezier: NSBezierPath) -> CGPath {
        bezier.cgPath
    }

    static func smoothCGPath(from rawPoints: [CGPoint], minimumDistance: CGFloat = 1.0) -> CGPath {
        let bezier = InkBuilder.smoothPath(from: rawPoints, minimumDistance: minimumDistance)
        return cgPath(from: bezier)
    }

    /// Generates a closed variable-width vector outline polygon where fast segments thin slightly
    /// and stroke endpoints taper cleanly like a real fountain/rollerball pen.
    static func taperedOutlinePolygon(from rawPoints: [CGPoint], baseWidth: CGFloat) -> [CGPoint]? {
        var pts = [CGPoint]()
        for p in rawPoints {
            if let last = pts.last, hypot(p.x - last.x, p.y - last.y) < 0.8 { continue }
            pts.append(p)
        }
        if let last = rawPoints.last, let prev = pts.last, hypot(last.x - prev.x, last.y - prev.y) > 0.1 {
            pts.append(last)
        }
        guard pts.count >= 3 else { return nil }

        // Compute smoothed per-point half-width from local segment spacing (proxy for velocity) + endpoint taper.
        var halfWidths = [CGFloat](repeating: baseWidth * 0.5, count: pts.count)
        let minHalf = max(0.35, baseWidth * 0.24)
        let maxHalf = baseWidth * 0.68
        for i in 0..<pts.count {
            let dPrev = i > 0 ? hypot(pts[i].x - pts[i - 1].x, pts[i].y - pts[i - 1].y) : 0
            let dNext = i + 1 < pts.count ? hypot(pts[i + 1].x - pts[i].x, pts[i + 1].y - pts[i].y) : 0
            let step = (i == 0 || i == pts.count - 1) ? max(dPrev, dNext) : (dPrev + dNext) * 0.5
            // Faster strokes (larger point spacing) taper thinner; slower deliberate strokes are fuller.
            let velocityFactor = max(0.45, min(1.22, 1.18 - step * 0.032))
            let endTaper: CGFloat
            if i == 0 || i == pts.count - 1 { endTaper = 0.42 }
            else if i == 1 || i == pts.count - 2 { endTaper = 0.76 }
            else { endTaper = 1.0 }
            halfWidths[i] = max(minHalf, min(maxHalf, baseWidth * 0.5 * velocityFactor * endTaper))
        }
        // Simple 3-tap smoothing on widths to avoid kinks.
        if pts.count >= 4 {
            var smoothed = halfWidths
            for i in 1..<(pts.count - 1) {
                smoothed[i] = (halfWidths[i - 1] + 2 * halfWidths[i] + halfWidths[i + 1]) * 0.25
            }
            halfWidths = smoothed
        }

        var leftSide = [CGPoint]()
        var rightSide = [CGPoint]()
        leftSide.reserveCapacity(pts.count)
        rightSide.reserveCapacity(pts.count)

        for i in 0..<pts.count {
            let prev = pts[max(0, i - 1)]
            let next = pts[min(pts.count - 1, i + 1)]
            var dx = next.x - prev.x
            var dy = next.y - prev.y
            let len = hypot(dx, dy)
            if len < 0.0001 { dx = 1; dy = 0 } else { dx /= len; dy /= len }
            let nx = -dy, ny = dx
            let r = halfWidths[i]
            leftSide.append(CGPoint(x: pts[i].x + nx * r, y: pts[i].y + ny * r))
            rightSide.append(CGPoint(x: pts[i].x - nx * r, y: pts[i].y - ny * r))
        }

        return leftSide + rightSide.reversed()
    }

    static func taperedOutlinePath(from rawPoints: [CGPoint], baseWidth: CGFloat) -> CGPath? {
        guard let poly = taperedOutlinePolygon(from: rawPoints, baseWidth: baseWidth), poly.count >= 3 else {
            return nil
        }
        let path = CGMutablePath()
        path.move(to: poly[0])
        for p in poly.dropFirst() { path.addLine(to: p) }
        path.closeSubpath()
        return path
    }
}
