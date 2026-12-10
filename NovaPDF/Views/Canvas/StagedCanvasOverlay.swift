import PDFKit
import SwiftUI

extension ReadingView {
    /// Draw against the viewport, never attach a preview PDFAnnotation. Save,
    /// print and export therefore see exactly the approved document.
    func drawStagedSuggestions(_ owner: PDFController) {
        let store = owner.stagedDiff
        guard !store.hunks.isEmpty, document === owner.document,
              NSGraphicsContext.current != nil, NSPrintOperation.current == nil else { return }
        // AppKit may paint layer-backed views into an offscreen context even
        // for a visible window. Only printing is excluded; native PDF export
        // reads the page itself and cannot see this view-only adornment.
        let activeID = store.activeHunk?.id
        let visible = Dictionary(uniqueKeysWithValues: visiblePages.compactMap { page -> (Int, PDFPage)? in
            let index = owner.document.index(for: page)
            return index == NSNotFound ? nil : (index + 1, page)
        })
        for hunk in store.hunks {
            guard let page = visible[hunk.pageNumber] else { continue }
            let paper = convert(page.bounds(for: displayBox), from: page).standardized.intersection(bounds)
            guard !paper.isEmpty, !paper.isNull else { continue }
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSBezierPath(rect: paper).addClip()
            let focused = hunk.id == activeID
            let source = convert(hunk.anchorRect, from: page).standardized
            func ghost(_ rect: CGRect, color: NSColor, fill opacity: CGFloat, dashed: Bool = true) {
                guard !rect.isNull, !rect.isInfinite else { return }
                let rect = rect.standardized
                let path = NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3)
                color.withAlphaComponent(opacity).setFill()
                path.fill()
                color.withAlphaComponent(focused ? 0.94 : 0.7).setStroke()
                path.lineWidth = focused ? 1.5 : 1.2
                if dashed { path.setLineDash([4, 3], count: 2, phase: 0) }
                path.stroke()
            }
            if focused {
                ghost(source.insetBy(dx: -3, dy: -3), color: DesignTokens.accentNSColor, fill: 0.06, dashed: false)
            }
            func replacement(_ rects: [CGRect], _ newText: String) {
                for target in rects {
                    let r = convert(target, from: page)
                    NSColor(DesignTokens.deletion).withAlphaComponent(0.14).setFill()
                    r.fill()
                    let line = NSBezierPath()
                    line.move(to: CGPoint(x: r.minX, y: r.midY))
                    line.line(to: CGPoint(x: r.maxX, y: r.midY))
                    NSColor(DesignTokens.deletion).setStroke()
                    line.lineWidth = 1
                    line.stroke()
                }
                // Do not display a stale proposed rewrite over a newly protected area.
                guard !page.annotations.contains(where: { annotation in
                    annotation.isRedaction && rects.contains { $0.intersects(annotation.bounds) }
                }) else { return }
                let width = min(max(120, source.width), min(350, paper.width))
                let height = min(50, paper.height)
                let x = max(paper.minX, min(source.minX, paper.maxX - width))
                let y = isFlipped ? source.maxY + 3 : source.minY - height - 3
                let card = CGRect(x: x, y: max(paper.minY, min(paper.maxY - height, y)), width: width, height: height)
                NSColor.textBackgroundColor.withAlphaComponent(0.96).setFill()
                NSBezierPath(roundedRect: card, xRadius: 3, yRadius: 3).fill()
                ghost(card, color: NSColor(DesignTokens.addition), fill: 0.16)
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.labelColor
                ]
                (newText as NSString).draw(with: card.insetBy(dx: 5, dy: 3),
                                          options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                          attributes: attributes, context: nil)
            }
            switch hunk.kind {
            case let .replaceText(rects, _, newText, _): replacement(rects, newText)
            case let .replaceAnnotation(_, newText): replacement([hunk.anchorRect], newText)
            case let .markup(rects, _, ink, _):
                for rect in rects { ghost(convert(rect, from: page), color: ink.color, fill: 0.22) }
            case .note:
                ghost(source, color: NSColor(DesignTokens.warning), fill: 0.20)
            case let .redaction(rects, _):
                for rect in rects { ghost(convert(rect, from: page), color: .black, fill: 0.76) }
            case .removeAnnotations:
                ghost(source, color: NSColor(DesignTokens.deletion), fill: 0.18)
            case .decoration, .crop, .organize, .outline:
                ghost(source, color: DesignTokens.accentNSColor, fill: 0.12)
            }
        }
    }
}
