import PDFKit

extension ReadingView {
    @objc func endErase() {
        selectionAnchor = nil
        draggingText = false
        erasePrevious = nil
        pendingErase.removeAll()
        overlay.needsDisplay = true
    }
    private func erase(to point: CGPoint, owner: PDFController) {
        let previous = erasePrevious ?? point
        let steps = max(1, Int(ceil(hypot(point.x - previous.x, point.y - previous.y) / 3)))
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let cursor = CGPoint(x: previous.x + (point.x - previous.x) * t, y: previous.y + (point.y - previous.y) * t)
            if let page = page(for: cursor, nearest: false), let item = hit(page, convert(cursor, to: page)),
                item.novaRole == nil
            {
                if pendingErase.insert(item).inserted {
                    for member in owner.session.annotations.indexedMembers(of: item) {
                        pendingErase.insert(member)
                        if let page = member.page {
                            overlay.setNeedsDisplay(convert(member.bounds, from: page).insetBy(dx: -2, dy: -2))
                        }
                    }
                }
            }
        }
        erasePrevious = point
    }
    func handleCanvasEvent(_ event: NSEvent) -> Bool {
        guard let owner, let window, event.window === window else { return false }
        if handHeld, let clip = documentView?.enclosingScrollView?.contentView {
            let at = event.locationInWindow
            if event.type == .leftMouseDown { panStart = (at, clip.bounds); NSCursor.closedHand.set(); return true }
            if let (start, bounds) = panStart, event.type == .leftMouseDragged {
                let delta = clip.convert(at, from: nil), origin = clip.convert(start, from: nil)
                let next = bounds.offsetBy(dx: origin.x-delta.x, dy: origin.y-delta.y)
                clip.scroll(to: clip.constrainBoundsRect(next).origin); return true
            }
            if event.type == .leftMouseUp { panStart = nil; NSCursor.openHand.set(); return true }
        }
        if event.type == .leftMouseDown || event.type == .keyDown {
            selectionAnchor = nil
            draggingText = false
        }
        if event.type == .keyDown {
            if erasePrevious != nil { endErase() }
            guard window.firstResponder === self || (window.firstResponder as? NSView)?.isDescendant(of: self) == true,
                !(window.firstResponder is NSTextView), inlineFieldFrame == nil
            else { return false }
            if [51, 117].contains(event.keyCode), let item = owner.selected {
                owner.attempt { try owner.delete(item) }
                return true
            }
            if event.keyCode == 53 {
                owner.tool = .pointer
                owner.select(nil)
                hover = nil
                return true
            }
            return false
        }
        let point = convert(event.locationInWindow, from: nil)
        if let anchor = selectionAnchor, [.leftMouseDragged, .leftMouseUp].contains(event.type) {
            let start = convert(anchor.point, from: anchor.page)
            if draggingText || hypot(point.x - start.x, point.y - start.y) >= 3 {
                draggingText = true
                if owner.selected != nil { owner.selected = nil; refreshAdornments() }
                if event.type == .leftMouseDragged, !visibleRect.contains(point) { _ = autoscroll(with: event) }
                if let end = page(for: point, nearest: true) {
                    let endPoint = convert(point, to: end)
                    let selection = end === anchor.page
                        ? end.selection(from: anchor.point, to: endPoint)
                        : owner.document.selection(from: anchor.page, at: anchor.point, to: end, at: endPoint)
                    setCurrentSelection(selection, animate: false)
                }
            }
            if event.type == .leftMouseUp { selectionAnchor = nil; draggingText = false }
            return true
        }
        if erasePrevious != nil {
            if event.type == .leftMouseDragged || event.type == .leftMouseUp {
                erase(to: point, owner: owner)
                if event.type == .leftMouseUp {
                    // Persisted groups may span pages never shown in this window.
                    // Complete their lookup once at commit, outside the drag loop.
                    var visited = Set<String>()
                    var items = Set<PDFAnnotation>()
                    for item in pendingErase where item.page != nil {
                        if let key = item.userName, key.hasPrefix("NovaPDF.group."), !visited.insert(key).inserted { continue }
                        items.formUnion(owner.group(item))
                    }
                    endErase()
                    if !items.isEmpty { owner.attempt { try owner.exchange(removing: Array(items), adding: [], title: "擦除批注") } }
                }
                return true
            }
            if event.type == .leftMouseDown { endErase() }
        }
        if let g = gesture, [.leftMouseDragged, .leftMouseUp].contains(event.type) {
            updateGesture(event, point: convert(point, to: g.page), owner: owner)
            return true
        }
        guard bounds.contains(point), !isHiddenOrHasHiddenAncestor else {
            if hover != nil {
                hover = nil
                overlay.needsDisplay = true
            }
            return false
        }
        if let mini, !mini.isHidden, mini.frame.contains(point) { return false }
        let expandsExistingLine = event.type == .leftMouseDown && event.clickCount > 1
            && owner.tool == .original && owner.inline?.paragraph == nil
        if let inlineFieldFrame, inlineFieldFrame.contains(point), !expandsExistingLine { return false }
        guard let page = page(for: point, nearest: false) else { return false }
        let p = convert(point, to: page)
        if event.type == .mouseMoved {
            if owner.tool == .original, let line = page.selectionForLine(at: p),
                line.bounds(for: page).insetBy(dx: -2, dy: -2).contains(p)
            {
                setHover((page, line.bounds(for: page)))
            } else {
                setHover(nil)
            }
            return false
        }
        let item = hit(page, p)
        if event.type == .rightMouseDown { return context(event, item: item, owner: owner) }
        guard event.type == .leftMouseDown else { return false }
        if inlineFieldFrame != nil {
            if expandsExistingLine { cancelInline() }
            else { finishInline() }
        }
        if owner.tool == .eraser {
            guard owner.document.allowsCommenting else { return true }
            window.makeFirstResponder(self)
            erase(to: point, owner: owner)
            return true
        }
        if owner.tool == .pointer, owner.document.allowsCommenting, let selected = owner.selected,
            selected.isResizableObject, selected.page === page
        {
            let threshold = 7 / max(0.1, scaleFactor)
            if let i = handles(selected.bounds).firstIndex(where: { hypot($0.x - p.x, $0.y - p.y) < threshold }) {
                gesture = Gesture(
                    page: page, start: p, points: [p], tool: .pointer, object: selected, original: selected.bounds,
                    snapshot: ObjectGeometrySnapshot(annotation: selected), handle: i)
                return true
            }
        }
        if let item, owner.tool == .pointer || (owner.tool == .original && item.type == "FreeText") {
            owner.select(item)
            if item.type == "FreeText", event.clickCount == 2 || owner.tool == .original {
                if let (draft, style) = owner.reopenParagraph(item) {
                    startInline(draft, format: style)
                    return true
                }
                startInline(
                    InlineDraft(
                        page: page, bounds: item.bounds, text: item.contents ?? "", paper: nil,
                        existing: item, initialFormat: owner.format),
                    format: owner.format)
            } else if item.isTransformableObject, owner.document.allowsCommenting {
                let duplicate = event.modifierFlags.contains(.option)
                gesture = Gesture(
                    page: page, start: p, points: [p], tool: .pointer, object: item, original: item.bounds,
                    snapshot: ObjectGeometrySnapshot(annotation: item), optionDuplicate: duplicate)
            } else if owner.tool == .pointer {
                selectionAnchor = (page, p)
                draggingText = false
            }
            return true
        }
        owner.select(nil)
        switch owner.tool {
        case .pointer: return false
        case .note:
            owner.draft = NoteDraft(page: page, point: p, type: .text)
            owner.tool = .pointer
        case .original:
            if event.clickCount > 1 || event.modifierFlags.contains(.option) {
                if let target = try? owner.paragraphTarget(on: page, at: p) {
                    let (draft, style) = owner.paragraphDraft(page: page, target: target)
                    startInline(draft, format: style)
                    return true
                }
            }
            if let line = page.selectionForLine(at: p), line.bounds(for: page).insetBy(dx: -2, dy: -2).contains(p) {
                let (draft, style) = owner.lineDraft(page: page, selection: line)
                startInline(draft, format: style)
            }
        case .text:
            startInline(
                .init(
                    page: page,
                    bounds: CGRect(
                        x: p.x, y: p.y - owner.format.size,
                        width: max(24, min(180, page.bounds(for: .cropBox).maxX - p.x)), height: owner.format.size * 1.5
                    ), text: "", paper: nil), format: owner.format)
        default:
            gesture = Gesture(page: page, start: p, points: [p], tool: owner.tool)
        }
        return true
    }
    private func updateGesture(_ event: NSEvent, point: CGPoint, owner: PDFController) {
        guard var g = gesture else { return }
        let box = g.page.bounds(for: .cropBox)
        let p = CGPoint(x: max(box.minX, min(point.x, box.maxX)), y: max(box.minY, min(point.y, box.maxY)))
        g.points.append(p)
        if let object = g.object {
            var r = g.original
            if let i = g.handle {
                var x1 = r.minX
                var x2 = r.maxX
                var y1 = r.minY
                var y2 = r.maxY
                let isCorner = [0, 2, 4, 6].contains(i)
                let lockAspect = object.type == "Stamp" && isCorner && !event.modifierFlags.contains(.shift) && g.original.height > 0
                if lockAspect {
                    let ratio = g.original.width / g.original.height
                    let anchorX = [0, 6].contains(i) ? r.maxX : r.minX
                    let anchorY = [0, 2].contains(i) ? r.maxY : r.minY
                    let dx = max(8, abs(p.x - anchorX))
                    let dy = max(8, abs(p.y - anchorY))
                    let width: CGFloat
                    let height: CGFloat
                    if dx / max(0.01, ratio) >= dy {
                        width = dx
                        height = max(8, dx / ratio)
                    } else {
                        height = dy
                        width = max(8, dy * ratio)
                    }
                    x1 = [0, 6].contains(i) ? anchorX - width : anchorX
                    x2 = [0, 6].contains(i) ? anchorX : anchorX + width
                    y1 = [0, 2].contains(i) ? anchorY - height : anchorY
                    y2 = [0, 2].contains(i) ? anchorY : anchorY + height
                } else {
                    if [0, 6, 7].contains(i) { x1 = min(p.x, x2 - 8) }
                    if [2, 3, 4].contains(i) { x2 = max(p.x, x1 + 8) }
                    if [0, 1, 2].contains(i) { y1 = min(p.y, y2 - 8) }
                    if [4, 5, 6].contains(i) { y2 = max(p.y, y1 + 8) }
                }
                r = CGRect(x: x1, y: y1, width: x2 - x1, height: y2 - y1)
                g.snapGuides = []
            } else {
                r.origin.x = max(box.minX, min(box.maxX - r.width, r.minX + p.x - g.start.x))
                r.origin.y = max(box.minY, min(box.maxY - r.height, r.minY + p.y - g.start.y))
                if !event.modifierFlags.contains(.command) {
                    let siblings = g.page.annotations.filter { $0 !== object && $0.isTransformableObject }.map(\.bounds)
                    let snapped = ObjectGeometry.snap(rect: r, in: box, siblings: siblings)
                    r = snapped.0
                    g.snapGuides = snapped.1
                } else {
                    g.snapGuides = []
                }
            }
            if g.optionDuplicate {
                g.previewRect = r
            } else if let snap = g.snapshot {
                ObjectGeometry.apply(bounds: r, to: object, from: snap)
                refreshAdornments()
            }
        } else if g.tool.markup != nil {
            setCurrentSelection(g.page.selection(from: g.start, to: p), animate: false)
        }
        gesture = g
        overlay.needsDisplay = true
        guard event.type == .leftMouseUp else { return }
        gesture = nil
        owner.attempt {
            try owner.checkEditing()
            let r = span(g.start, p)
            if let object = g.object, let before = g.snapshot {
                if g.optionDuplicate {
                    if let target = g.previewRect, target != g.original {
                        _ = try owner.duplicateObject(object, to: target, on: g.page)
                    }
                } else {
                    let after = ObjectGeometrySnapshot(annotation: object)
                    if before.bounds != after.bounds {
                        let oldFont = object.font
                        let reflow = try? owner.paragraphResizeStyle(object, on: g.page)
                        owner.edit("调整对象", pages: [g.page]) {
                            after.restore(to: object)
                            if let reflow { ParagraphReflowEngine.applyFont(reflow.0, to: object) }
                        } revert: {
                            before.restore(to: object)
                            if reflow != nil, let oldFont { ParagraphReflowEngine.applyFont(oldFont, to: object) }
                        }
                        if let reflow { owner.paragraphNotice = reflow.1 ? ParagraphReflowEngine.overflowNotice : nil }
                    }
                }
            } else if let type = g.tool.markup {
                if let selection = currentSelection { _ = try owner.mark(selection, type: type, color: owner.ink) }
                owner.tool = .pointer
            } else if [.mask, .rectangle].contains(g.tool), r.width >= 2, r.height >= 2 {
                let fill = g.tool == .mask ? PageRendering.paper(on: g.page, near: r) : nil
                let a = owner.rectangle(r, fill: fill, stroke: fill == nil ? owner.ink.color : .clear)
                if fill != nil { a.tag("mask") }
                owner.add([(g.page, a)], title: g.tool == .mask ? "局部擦除" : "矩形框")
                owner.tool = .pointer
                owner.select(a)
            } else if g.tool == .circle, r.width >= 2, r.height >= 2 {
                let a = InkBuilder.circleAnnotation(rect: r, stroke: owner.ink.color)
                owner.add([(g.page, a)], title: "椭圆")
                owner.tool = .pointer
                owner.select(a)
            } else if g.tool == .redaction, r.width >= 2, r.height >= 2 {
                // Inspect locally before the new area becomes masked. Only retain a category.
                let category: SensitiveCategory? = owner.copilot.canInspectLocally
                    ? owner.safeSelectionText(g.page.selection(for: r)).flatMap(SensitiveCategory.detect(in:))
                    : nil
                let a = InkBuilder.redactionAnnotation(rect: r)
                owner.add([(g.page, a)], title: "标记脱敏区域")
                if let category { owner.copilot.didMarkSensitiveRegion(category) }
                owner.tool = .pointer
                owner.select(a)
            } else if [.line, .arrow].contains(g.tool),
                      let a = InkBuilder.lineAnnotation(from: g.start, to: p, color: owner.ink.color,
                                                        arrow: g.tool == .arrow) {
                owner.add([(g.page, a)], title: g.tool == .arrow ? "箭头" : "直线")
                owner.tool = .pointer
                owner.select(a)
            } else if [.pen, .highlighterPen].contains(g.tool), g.points.count > 1 {
                let isHighlighter = g.tool == .highlighterPen
                if let a = InkBuilder.inkAnnotation(points: g.points, color: owner.ink.color,
                                                    lineWidth: isHighlighter ? 12 : 2.2,
                                                    highlighter: isHighlighter) {
                    owner.add([(g.page, a)], title: isHighlighter ? "荧光笔" : "自由画笔")
                }
            }
        }
    }
    func span(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }
}
