import AppKit
import Observation
import PDFKit
import UniformTypeIdentifiers

@MainActor @Observable
final class PDFController: NSObject {
    var document: PDFDocument
    var name: String
    let view = ReadingView()
    let undo: UndoManager
    var mode = WorkspaceMode.read
    var sidebar = SidebarTab.pages
    var sidebarVisible = true
    var inspectorVisible = false
    var ink = Ink.yellow
    var pageNumber = 1
    var scale: CGFloat = 1
    var revision = 0
    var hasSelection = false
    var selectedText = ""
    var isLocked = false
    var exportProgress: (current: Int, total: Int)?
    var chosen: Set<Int> = []
    var error: String?
    var query = "" { didSet { if oldValue != query { search() } } }
    var matches: [PDFSelection] = []
    var matchIndex = 0
    var outline: [OutlineEntry]
    var placement: PDFAnnotationSubtype?
    var tool = CanvasTool.pointer
    var selected: PDFAnnotation?
    var sheet: EditorSheet?
    var format = TextFormat()
    var inline: InlineDraft?
    var showSearch = false
    var canUndo = false
    var canRedo = false
    @ObservationIgnored var askAgent: ((String) -> Void)?
    @ObservationIgnored var saveFile: (() -> Void)?
    @ObservationIgnored var sourceURL: (() -> URL?)?
    var draft: NoteDraft?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored var exportTask: Task<Void, Never>?
    @ObservationIgnored private let thumbnailCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 120
        return cache
    }()
    @ObservationIgnored var focusSearch: (() -> Void)?

    init(document: PDFDocument, name: String, undo: UndoManager) {
        self.document = document
        self.name = name
        self.undo = undo
        self.isLocked = document.isLocked
        undo.groupsByEvent = false
        outline = document.outlineRoot.map { OutlineEntry(node: $0).children ?? [] } ?? []
        super.init()
        view.owner = self
        view.document = document
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.displayBox = .cropBox
        view.pageShadowsEnabled = true
        view.displaysPageBreaks = true
        view.pageBreakMargins = NSEdgeInsets(top: 16, left: 24, bottom: 16, right: 24)
        view.autoScales = false
        view.scaleFactor = 1
        let center = NotificationCenter.default
        for notification in [NSNotification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange, .NSUndoManagerDidCloseUndoGroup] {
            center.addObserver(self, selector: #selector(syncUndo), name: notification, object: undo)
        }
        center.addObserver(self, selector: #selector(syncView), name: .PDFViewPageChanged, object: view)
        center.addObserver(self, selector: #selector(syncView), name: .PDFViewScaleChanged, object: view)
        center.addObserver(self, selector: #selector(syncView), name: .PDFViewSelectionChanged, object: view)
    }

    @objc private func syncUndo() { canUndo = undo.canUndo; canRedo = undo.canRedo }
    var count: Int { _ = revision; return document.pageCount }
    var selectedNumbers: [Int] { chosen.isEmpty ? [pageNumber] : chosen.sorted() }
    @objc private func syncView() {
        if let page = view.currentPage, let number = number(of: page) { pageNumber = number }
        scale = view.scaleFactor
        let text = view.currentSelection?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        selectedText = text
        hasSelection = !text.isEmpty
    }
    var hasTextLayer: Bool {
        let sample = min(count, 5)
        for i in 0..<sample {
            if let text = document.page(at: i)?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                return true
            }
        }
        return false
    }
    func unlock(password: String) -> Bool {
        guard document.unlock(withPassword: password), !document.isLocked, document.pageCount > 0 else { return false }
        isLocked = false
        refreshOutline()
        view.document = document
        revision += 1
        syncView()
        return true
    }
    func refreshOutline() {
        outline = document.outlineRoot.map { OutlineEntry(node: $0).children ?? [] } ?? []
    }
    func thumbnail(for page: PDFPage) -> NSImage {
        let key = "\(ObjectIdentifier(page).hashValue)-\(revision)-\(page.rotation)" as NSString
        if let cached = thumbnailCache.object(forKey: key) { return cached }
        let image = page.thumbnail(of: NSSize(width: 224, height: 276), for: .cropBox)
        thumbnailCache.setObject(image, forKey: key)
        return image
    }
    func cancelExport() {
        exportTask?.cancel()
        exportTask = nil
        exportProgress = nil
    }
    func number(of page: PDFPage) -> Int? {
        let index = document.index(for: page)
        return index < document.pageCount ? index + 1 : nil
    }
    func page(_ number: Int) throws -> PDFPage {
        guard number > 0, number <= document.pageCount, let page = document.page(at: number - 1)
        else { throw WorkspaceError("页码 \(number) 超出范围。") }
        return page
    }
    func jump(_ page: PDFPage, rect: CGRect? = nil) {
        guard number(of: page) != nil else { return }
        if [.singlePageContinuous, .twoUpContinuous].contains(view.displayMode),
           !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
           let clip = view.documentView?.enclosingScrollView?.contentView, view.window != nil {
            let area = view.convert(rect ?? page.bounds(for: view.displayBox), from: page)
            let target = clip.convert(area, from: view)
            var bounds = clip.bounds
            bounds.origin.y = clip.isFlipped ? target.minY - 16 : target.maxY - bounds.height + 16
            if target.maxX > bounds.maxX || target.minX < bounds.minX { bounds.origin.x = target.midX - bounds.width / 2 }
            let destination = clip.constrainBoundsRect(bounds).origin
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                clip.animator().setBoundsOrigin(destination)
            }
        } else if let rect { view.go(to: rect.insetBy(dx: -8, dy: -8), on: page) }
        else { view.go(to: page) }
        syncView()
    }
    func fitWidth() {
        guard let page = view.currentPage else { return }
        let box = page.bounds(for: view.displayBox)
        let width = page.rotation % 180 == 0 ? box.width : box.height
        let columns: CGFloat = [.twoUp, .twoUpContinuous].contains(view.displayMode) ? 2 : 1
        guard width > 0 else { return }
        view.autoScales = false
        view.scaleFactor = max(view.minScaleFactor, (view.bounds.width / columns - 32) / width)
    }
    func fitPage() {
        guard let page = view.currentPage else { return }
        let box = page.bounds(for: view.displayBox)
        let height = page.rotation % 180 == 0 ? box.height : box.width
        guard height > 0 else { return }
        fitWidth()
        view.scaleFactor = max(view.minScaleFactor, min(view.scaleFactor, (view.bounds.height - 24) / height))
    }
    func attempt(_ operation: () throws -> Void) {
        do { try operation() } catch { self.error = error.localizedDescription }
    }

    // Register the reciprocal edit even during undo, so AppKit also builds the redo stack.
    func edit(_ title: String, apply: @escaping @MainActor () -> Void,
              revert: @escaping @MainActor () -> Void) {
        let opensGroup = undo.groupingLevel == 0 && !undo.isUndoing && !undo.isRedoing
        if opensGroup { undo.beginUndoGrouping() }
        apply()
        view.window?.makeFirstResponder(view)
        undo.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated { target.edit(title, apply: revert, revert: apply) }
        }
        undo.setActionName(title)
        if opensGroup { undo.endUndoGrouping() }
        revision += 1
        syncUndo()
        view.refreshAdornments()
        view.layoutDocumentView()
        view.documentView?.needsDisplay = true
        syncView()
    }

    @discardableResult
    func mark(_ selection: PDFSelection?, type: PDFAnnotationSubtype, color: Ink, comment: String = "") throws -> [PDFAnnotation] {
        guard document.allowsCommenting else { throw WorkspaceError("此文档限制批注。") }
        guard let selection else { throw WorkspaceError("请先选中页面上的文字。") }
        let group = "NovaPDF.group." + UUID().uuidString
        var changes: [(PDFPage, PDFAnnotation)] = []
        for line in selection.selectionsByLine() {
            for page in line.pages {
                let rect = line.bounds(for: page)
                guard !rect.isEmpty else { continue }
                let annotation = PDFAnnotation(bounds: rect, forType: type, withProperties: nil)
                annotation.userName = group
                annotation.quadrilateralPoints = [
                    CGPoint(x: 0, y: rect.height), CGPoint(x: rect.width, y: rect.height),
                    .zero, CGPoint(x: rect.width, y: 0)
                ].map { NSValue(point: $0) }
                annotation.color = color.color
                annotation.contents = comment.isEmpty ? nil : comment
                if !comment.isEmpty { attachPopup(to: annotation, page: page) }
                changes.append((page, annotation))
            }
        }
        guard !changes.isEmpty else { throw WorkspaceError("选区中没有文字。") }
        add(changes, title: "标记选段")
        view.clearSelection()
        return changes.map(\.1)
    }

    func note(on page: PDFPage, at point: CGPoint, text: String, type: PDFAnnotationSubtype) throws -> PDFAnnotation {
        guard document.allowsCommenting else { throw WorkspaceError("此文档限制批注。") }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw WorkspaceError("请输入便签内容。") }
        let box = page.bounds(for: .mediaBox)
        let width = min(box.width, type == .text ? 22 : 180)
        let height = min(box.height, type == .text ? 22 : 64)
        let rect = CGRect(x: max(box.minX, min(point.x, box.maxX - width)),
                          y: max(box.minY, min(point.y, box.maxY - height)), width: width, height: height)
        let annotation = PDFAnnotation(bounds: rect, forType: type, withProperties: nil)
        annotation.contents = text
        if type == .freeText {
            annotation.font = .systemFont(ofSize: 13)
            annotation.fontColor = .black
            annotation.color = NSColor(calibratedWhite: 1, alpha: 0.90)
        } else {
            annotation.iconType = .comment
            annotation.color = Ink.yellow.color
            attachPopup(to: annotation, page: page)
        }
        add([(page, annotation)], title: type == .text ? "添加便签" : "添加文字")
        return annotation
    }
    func replaceText(of annotation: PDFAnnotation, with text: String) throws {
        guard document.allowsCommenting else { throw WorkspaceError("此文档限制批注。") }
        let previous = annotation.contents
        guard previous != text else { return }
        edit("编辑批注") { annotation.contents = text } revert: { annotation.contents = previous }
    }
    func add(_ items: [(PDFPage, PDFAnnotation)], title: String) {
        let annotations = items.flatMap { page, item in [(page, item)] + (item.popup.map { [(page, $0)] } ?? []) }
        edit(title) { for (page, item) in annotations where !page.annotations.contains(item) { page.addAnnotation(item) } }
        revert: { for (page, item) in annotations.reversed() where page.annotations.contains(item) { page.removeAnnotation(item) } }
    }
    func attachPopup(to annotation: PDFAnnotation, page: PDFPage) {
        let box = page.bounds(for: .mediaBox)
        let width = min(200, box.width), height = min(92, box.height)
        let bounds = CGRect(x: max(box.minX, min(annotation.bounds.maxX + 8, box.maxX - width)),
                            y: max(box.minY, min(annotation.bounds.minY, box.maxY - height)), width: width, height: height)
        let popup = PDFAnnotation(bounds: bounds, forType: .popup, withProperties: nil)
        popup.isOpen = false
        annotation.popup = popup
    }

    func exactSelection(_ quote: String, on page: PDFPage) throws -> PDFSelection {
        let words = quote.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty, let source = page.string else { throw WorkspaceError("没有可检索的文字。") }
        let string = source as NSString
        var range = string.range(of: quote, options: .literal)
        if range.location == NSNotFound {
            let pattern = words.map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: "\\s+")
            range = string.range(of: pattern, options: .regularExpression)
        }
        guard range.location != NSNotFound, let result = page.selection(for: range) else {
            throw WorkspaceError("在指定页面未找到引文。")
        }
        return result
    }

    private func search() {
        searchTask?.cancel()
        matches = []
        matchIndex = 0
        view.highlightedSelections = []
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return }
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self, !Task.isCancelled else { return }
            var results: [PDFSelection] = []
            for index in 0..<document.pageCount {
                guard !Task.isCancelled else { return }
                if let page = document.page(at: index) {
                    for range in Self.ranges(of: needle, in: page.string ?? "") {
                        if let selection = page.selection(for: range) {
                            selection.color = NSColor.systemYellow.withAlphaComponent(0.55)
                            results.append(selection)
                        }
                    }
                }
                await Task.yield()
            }
            guard !Task.isCancelled else { return }
            matches = results
            view.highlightedSelections = results
            if let first = results.first { view.go(to: first) }
        }
    }
    static func ranges(of query: String, in text: String) -> [NSRange] {
        let string = text as NSString
        guard !query.isEmpty else { return [] }
        var cursor = 0
        var result: [NSRange] = []
        while cursor < string.length {
            let found = string.range(of: query, options: .caseInsensitive, range: NSRange(location: cursor, length: string.length - cursor))
            guard found.location != NSNotFound, found.length > 0 else { break }
            result.append(found)
            cursor = NSMaxRange(found)
        }
        return result
    }
    func nextMatch(_ direction: Int) {
        guard !matches.isEmpty else { return }
        matchIndex = (matchIndex + direction + matches.count) % matches.count
        view.go(to: matches[matchIndex])
    }
    func refreshSearch() { if !query.isEmpty { search() } }
}

struct NoteDraft: Identifiable {
    let id = UUID()
    let page: PDFPage
    let point: CGPoint
    let type: PDFAnnotationSubtype
    var existing: PDFAnnotation?
}

