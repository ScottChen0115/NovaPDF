import PDFKit
import SwiftUI

extension ReadingView {
    fileprivate func paint() {
        guard let owner else { return }
        themeLayer.draw(in: self, pdf: owner)
        drawCitation()
        drawStagedSuggestions(owner)
        if self === owner.view { owner.presentation.preview?.draw(in: self) }
        for page in visiblePages {
            NSColor.black.withAlphaComponent(0.22).setStroke()
            let edge = NSBezierPath(rect: convert(page.bounds(for: displayBox), from: page))
            edge.lineWidth = 0.5
            edge.stroke()
        }
        func outline(_ rect: CGRect, _ dashed: Bool = false) {
            DesignTokens.accentNSColor.withAlphaComponent(0.82).setStroke()
            let path = NSBezierPath(rect: rect)
            path.lineWidth = 1
            if dashed { path.setLineDash([4, 3], count: 2, phase: 0) }
            path.stroke()
        }
        NSColor.systemRed.withAlphaComponent(0.22).setFill()
        for item in pendingErase {
            if let page = item.page { convert(item.bounds, from: page).fill() }
        }
        if let (page, rect) = hover, owner.tool == .original, owner.inline == nil {
            outline(convert(rect, from: page), true)
        }
        if let selected = owner.selected, let page = selected.page, owner.inline == nil {
            if let group = selected.userName, group.hasPrefix("NovaPDF.group.") {
                for visible in visiblePages {
                    for segment in visible.annotations where segment.userName == group {
                        outline(convert(segment.bounds, from: visible))
                    }
                }
            } else {
                outline(convert(selected.bounds, from: page))
            }
            if selected.isResizableObject {
                for handle in handles(selected.bounds) {
                    let p = convert(handle, from: page)
                    let r = CGRect(x: p.x - 3.5, y: p.y - 3.5, width: 7, height: 7)
                    NSColor.white.setFill()
                    NSBezierPath(roundedRect: r, xRadius: 1.5, yRadius: 1.5).fill()
                    outline(r)
                }
            }
        }
        if let g = gesture, let end = g.points.last {
            if let preview = g.previewRect { outline(convert(preview, from: g.page), true) }
            if !g.snapGuides.isEmpty {
                NSColor.systemPink.withAlphaComponent(0.75).setStroke()
                for guide in g.snapGuides {
                    let line = NSBezierPath()
                    line.lineWidth = 1
                    line.setLineDash([3, 3], count: 2, phase: 0)
                    let a: CGPoint, b: CGPoint
                    switch guide.axis {
                    case .vertical:
                        a = convert(CGPoint(x: guide.position, y: guide.start), from: g.page)
                        b = convert(CGPoint(x: guide.position, y: guide.end), from: g.page)
                    case .horizontal:
                        a = convert(CGPoint(x: guide.start, y: guide.position), from: g.page)
                        b = convert(CGPoint(x: guide.end, y: guide.position), from: g.page)
                    }
                    line.move(to: a); line.line(to: b); line.stroke()
                }
            }
            if g.tool == .rectangle || g.tool == .mask { outline(convert(span(g.start, end), from: g.page), true) }
            if g.tool == .redaction {
                let rect = convert(span(g.start, end), from: g.page)
                NSColor.systemRed.withAlphaComponent(0.18).setFill()
                rect.fill()
                NSColor.systemRed.setStroke()
                let border = NSBezierPath(rect: rect)
                border.lineWidth = 1.5
                border.setLineDash([4, 3], count: 2, phase: 0)
                border.stroke()
            }
            if g.tool == .circle {
                DesignTokens.accentNSColor.withAlphaComponent(0.82).setStroke()
                let oval = NSBezierPath(ovalIn: convert(span(g.start, end), from: g.page))
                oval.lineWidth = 1.2
                oval.setLineDash([4, 3], count: 2, phase: 0)
                oval.stroke()
            }
            if g.tool == .line || g.tool == .arrow {
                let path = NSBezierPath()
                path.move(to: convert(g.start, from: g.page))
                path.line(to: convert(end, from: g.page))
                owner.ink.color.withAlphaComponent(1).setStroke()
                path.lineWidth = 2 * scaleFactor
                path.stroke()
            }
            if g.tool == .pen || g.tool == .highlighterPen {
                let viewPoints = g.points.map { convert($0, from: g.page) }
                let path = InkBuilder.smoothPath(from: viewPoints, minimumDistance: 0.5)
                let isHighlighter = g.tool == .highlighterPen
                NSGraphicsContext.saveGraphicsState()
                if isHighlighter {
                    NSGraphicsContext.current?.cgContext.setBlendMode(.multiply)
                }
                owner.ink.color.withAlphaComponent(isHighlighter ? 0.42 : 1).setStroke()
                path.lineWidth = (isHighlighter ? 12 : 2.2) * scaleFactor
                path.stroke()
                NSGraphicsContext.restoreGraphicsState()
            }
        }
    }
    func startInline(_ draft: InlineDraft, format: TextFormat) {
        guard let owner, owner.document.allowsCommenting else { return }
        owner.inline = draft
        owner.format = format
        if draft.paragraph != nil {
            let input = ParagraphInlineInput(frame: CGRect(x: 0, y: 0, width: 240, height: 80))
            input.reader = self
            input.string = draft.text
            input.isRichText = false
            input.isHorizontallyResizable = false
            input.isVerticallyResizable = true
            input.maxSize = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            input.autoresizingMask = [.width]
            input.textContainer?.containerSize = CGSize(width: input.frame.width, height: CGFloat.greatestFiniteMagnitude)
            input.textContainer?.widthTracksTextView = true
            input.textContainerInset = NSSize(width: 2, height: 2)
            input.drawsBackground = true
            input.backgroundColor = draft.paper ?? .textBackgroundColor
            input.setAccessibilityLabel("整段文字，按 Command-Return 确认")
            let scroll = NSScrollView(frame: input.frame)
            scroll.borderType = .noBorder
            scroll.wantsLayer = true
            scroll.layer?.borderWidth = 1
            scroll.layer?.borderColor = DesignTokens.accentNSColor.withAlphaComponent(0.72).cgColor
            scroll.layer?.cornerRadius = 3
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.documentView = input
            paragraphScroll = scroll
            paragraphInput = input
            addSubview(scroll, positioned: .above, relativeTo: nil)
            updateInlineFont()
            refreshAdornments()
            window?.makeFirstResponder(input)
            input.selectAll(nil)
            return
        }
        let input = InlineField(string: draft.text)
        input.reader = self
        input.isBordered = false
        input.focusRingType = .none
        input.drawsBackground = true
        input.backgroundColor = draft.paper ?? .textBackgroundColor
        input.wantsLayer = true
        input.layer?.borderWidth = 1
        input.layer?.borderColor = DesignTokens.accentNSColor.withAlphaComponent(0.72).cgColor
        input.layer?.cornerRadius = 2
        input.target = self
        input.action = #selector(finishInline)
        field = input
        addSubview(input, positioned: .above, relativeTo: nil)
        updateInlineFont()
        refreshAdornments()
        window?.makeFirstResponder(input)
        input.selectText(nil)
    }
    func updateInlineFont() {
        guard let style = owner?.format else { return }
        let displayFont = NSFontManager.shared.convert(style.font, toSize: style.size * scaleFactor)
        field?.font = displayFont
        field?.textColor = style.color
        paragraphInput?.font = displayFont
        paragraphInput?.textColor = style.color
        if let editor = field?.currentEditor() as? NSTextView {
            editor.font = field?.font
            editor.textColor = style.color
        }
        positionField()
    }
    func positionField() {
        guard let draft = owner?.inline else { return }
        var rect = convert(draft.bounds, from: draft.page)
        let paper = convert(draft.page.bounds(for: .cropBox), from: draft.page)
        if let paragraphScroll {
            let visible = paper.intersection(bounds)
            guard !visible.isEmpty else { return }
            rect.size.width = min(visible.width, max(rect.width + 6, 220))
            rect.size.height = min(visible.height, max(rect.height + 8, 96))
            rect.origin.x = min(max(rect.minX - 2, visible.minX), visible.maxX - rect.width)
            rect.origin.y = min(max(rect.minY - 2, visible.minY), visible.maxY - rect.height)
            paragraphScroll.frame = rect
        } else if let field {
            let fit = field.fittingSize
            rect.size.width = max(rect.width + 12, min(220, bounds.maxX - rect.minX))
            let newH = max(rect.height + 2, fit.height)
            let dy = (newH - rect.height) * 0.5
            rect.origin.y -= dy
            rect.size.height = newH
            field.frame = rect.intersection(paper)
        }
    }
    @objc func finishInline() {
        guard let owner, let value = paragraphInput?.string ?? field?.stringValue else { return }
        field?.removeFromSuperview()
        field = nil
        paragraphScroll?.removeFromSuperview()
        paragraphScroll = nil
        paragraphInput = nil
        owner.attempt { try owner.commitInline(value) }
        owner.inline = nil
        owner.tool = .pointer
        refreshAdornments()
    }
    func cancelInline() {
        field?.removeFromSuperview()
        field = nil
        paragraphScroll?.removeFromSuperview()
        paragraphScroll = nil
        paragraphInput = nil
        owner?.inline = nil
        refreshAdornments()
    }
    func context(_ event: NSEvent, item: PDFAnnotation?, owner: PDFController) -> Bool {
        let menu = NSMenu()
        menuActions = []
        func add(_ title: String, to parent: NSMenu, _ action: @escaping () -> Void) {
            let entry = NSMenuItem(title: title, action: #selector(invokeMenu(_:)), keyEquivalent: "")
            entry.tag = menuActions.count
            entry.target = self
            menuActions.append(action)
            parent.addItem(entry)
        }
        func colors(_ title: String, _ perform: @escaping (Ink) -> Void) {
            let root = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let sub = NSMenu()
            for ink in Ink.allCases { add(ink.title, to: sub) { perform(ink) } }
            root.submenu = sub
            menu.addItem(root)
        }
        if let item {
            owner.select(item)
            let canRecolor = item.isMarkup || ["Text", "Ink", "Square", "Circle", "Line", "FreeText"].contains(item.type ?? "")
            if canRecolor { colors("更改颜色") { ink in owner.attempt { try owner.recolor(item, ink: ink) } } }
            add("编辑批注", to: menu) { owner.openComment(item) }
            if item.isTransformableObject {
                menu.addItem(.separator())
                add("复制对象", to: menu) { _ = owner.copySelectedObject() }
                add("置于顶层", to: menu) { owner.attempt { try owner.reorderObject(item, action: .bringToFront) } }
                add("置于底层", to: menu) { owner.attempt { try owner.reorderObject(item, action: .sendToBack) } }
            }
            menu.addItem(.separator())
            add("删除此批注", to: menu) { owner.attempt { try owner.delete(item) } }
        } else if let s = currentSelection, !(s.string ?? "").isEmpty {
            func mark(_ type: PDFAnnotationSubtype, _ ink: Ink) {
                owner.attempt { _ = try owner.mark(s, type: type, color: ink) }
            }
            colors("高亮选中文字") { mark(.highlight, $0) }
            add("下划线", to: menu) { mark(.underline, owner.ink) }
            add("删除线", to: menu) { mark(.strikeOut, owner.ink) }
            if owner.safeSelectionText(s) != nil {
                add("复制", to: menu) {
                    guard let text = owner.safeSelectionText(s) else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                for task in ["解释", "翻译", "润色"] {
                    add("让文档助手 \(task)此段", to: menu) {
                        guard let text = owner.safeSelectionText(s) else { return }
                        owner.askAgent?("请\(task)以下选段：\n" + text)
                    }
                }
            }
        } else {
            return false
        }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
        menuActions = []
        return true
    }
    @objc private func invokeMenu(_ sender: NSMenuItem) {
        if menuActions.indices.contains(sender.tag) { menuActions[sender.tag]() }
    }
}
private final class ParagraphInlineInput: NSTextView {
    weak var reader: ReadingView?
    override func cancelOperation(_ sender: Any?) { reader?.cancelInline() }
    override func keyDown(with event: NSEvent) {
        if !hasMarkedText(), [36, 76].contains(event.keyCode), event.modifierFlags.contains(.command) {
            reader?.finishInline()
        } else { super.keyDown(with: event) }
    }
}
private final class InlineField: NSTextField {
    weak var reader: ReadingView?
    override func cancelOperation(_ sender: Any?) { reader?.cancelInline() }
}
final class PageAdornments: NSView {
    weak var reader: ReadingView?
    override var isFlipped: Bool { reader?.isFlipped ?? false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) { reader?.paint() }
}
extension PDFController {
    func openComment(_ item: PDFAnnotation) {
        guard let page = item.page else { return }
        draft = NoteDraft(page: page, point: item.bounds.origin, type: .text, existing: item)
    }
}
struct AnnotationBar: View {
    let pdf: PDFController
    let item: PDFAnnotation
    private var canRecolor: Bool {
        item.isMarkup || ["Text", "Ink", "Square", "Circle", "Line", "FreeText"].contains(item.type ?? "")
    }
    var body: some View {
        HStack(spacing: 7) {
            if canRecolor {
                ForEach(Ink.allCases, id: \.self) { ink in
                    Button {
                        pdf.attempt { try pdf.recolor(item, ink: ink) }
                    } label: {
                        Circle().fill(Color(nsColor: ink.color)).frame(width: 14, height: 14)
                    }.buttonStyle(.plain).help(ink.title)
                }
                Divider().frame(height: 16)
            }
            IconButton("square.and.pencil", "编辑备注") { pdf.openComment(item) }
            IconButton("trash", "删除") { pdf.attempt { try pdf.delete(item) } }
        }.padding(6).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(.primary.opacity(0.12))).fixedSize()
    }
}
