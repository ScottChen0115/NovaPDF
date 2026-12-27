import AppKit
import Observation
import PDFKit
import UniformTypeIdentifiers

@MainActor @Observable
final class PDFController: NSObject {
    let session: DocumentSession
    var document: PDFDocument { session.document }
    var name: String
    let project = ProjectContext()
    let primary = ReadingView()
    var secondary: ReadingView?
    var activeSecondary = false
    var view: ReadingView { activeSecondary ? (secondary ?? primary) : primary }
    let presentation = WorkspacePresentation()
    let stagedDiff = StagedDiffStore()
    let copilot: ProactiveCopilot
    let undo: UndoManager
    var comparison: DocumentComparisonSession?
    var mode = WorkspaceMode.read {
        didSet {
            guard mode != oldValue else { return }
            view.finishInline(); select(nil); tool = .pointer
        }
    }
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
    var ocrProgress: (current: Int, total: Int)?
    @ObservationIgnored var ocrTask: Task<Void, Never>?
    var exportProgress: (current: Int, total: Int)?
    var chosen: Set<Int> = []
    var error: String?
    var toast: WorkspaceToast?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    var query = "" { didSet { if oldValue != query { search() } } }
    var searchOptions = SearchOptions() { didSet { if oldValue != searchOptions { search() } } }
    var matches: [PDFSelection] = []
    var searchMessage: String?
    var matchIndex = 0
    var outline: [OutlineEntry]
    var placement: PDFAnnotationSubtype?
    var tool = CanvasTool.pointer {
        didSet { if tool == .eraser, oldValue != tool { prepareAnnotationIndex() } }
    }
    var selected: PDFAnnotation?
    var sheet: EditorSheet?
    var format = TextFormat()
    var inline: InlineDraft?
    var paragraphNotice: String?
    var showSearch = false
    var canUndo = false
    var canRedo = false
    @ObservationIgnored var askAgent: ((String) -> Void)?
    @ObservationIgnored var isAgentBusy: (() -> Bool)?
    @ObservationIgnored var saveFile: (() -> Void)?
    @ObservationIgnored var sourceURL: (() -> URL?)?
    var draft: NoteDraft?
    @ObservationIgnored var searchTask: Task<Void, Never>?
    @ObservationIgnored var exportTask: Task<Void, Never>?
    @ObservationIgnored var focusSearch: (() -> Void)?
    @ObservationIgnored var copiedObject: PDFAnnotation?

    init(document: PDFDocument, name: String, undo: UndoManager, lease: SnapshotLease? = nil,
         copilot: ProactiveCopilot? = nil) {
        session = DocumentSession(document: document, lease: lease)
        self.copilot = copilot ?? ProactiveCopilot()
        self.name = name
        self.undo = undo
        self.isLocked = document.isLocked
        undo.groupsByEvent = false
        outline = OutlineEntry.rootChildren(of: document.outlineRoot)
        super.init()
        stagedDiff.pdf = self
        project.primaryName = { [weak self] in self?.name ?? "" }
        project.primaryURL = { [weak self] in self?.sourceURL?() }
        project.primaryFingerprint = { [weak self] in await self?.session.persistentDocument() }
        project.willSwitchTab = { [weak self] _ in
            guard let self else { return }
            if isPrimaryDocumentActive {
                view.finishInline()
                dismissSelection()
                closeInlineAI(focus: false)
                select(nil)
            } else {
                project.activeLinkedView?.highlightedSelections = nil
            }
            searchTask?.cancel()
            matches = []
            matchIndex = 0
            view.highlightedSelections = nil
            presentation.pageStudio = false
        }
        view.owner = self
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.displayBox = .cropBox
        view.pageShadowsEnabled = true
        view.displaysPageBreaks = true
        view.pageBreakMargins = NSEdgeInsets(top: 16, left: 24, bottom: 16, right: 24)
        view.autoScales = false
        view.scaleFactor = 1
        view.document = document
        view.initialPage = document.page(at: 0)
        presentation.onThemeChange = { [weak self] in
            guard let self else { return }
            let desk = DesignTokens.canvasDesk(self.presentation.theme)
            for reader in [self.primary, self.secondary].compactMap({ $0 }) {
                if reader.backgroundColor != desk { reader.backgroundColor = desk }
                reader.refreshAdornments()
            }
            self.project.applyTheme(self.presentation.theme)
        }
        let center = NotificationCenter.default
        for notification in [NSNotification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange, .NSUndoManagerDidCloseUndoGroup] {
            center.addObserver(self, selector: #selector(syncUndo), name: notification, object: undo)
        }
        observe(primary)
    }

    @objc private func syncUndo() { canUndo = undo.canUndo; canRedo = undo.canRedo }
    var count: Int { _ = session.orderRevision; _ = isLocked; return document.pageCount }
    var selectedNumbers: [Int] { chosen.isEmpty ? [pageNumber] : chosen.sorted() }
    func syncView() {
        if let page = view.currentPage, let number = number(of: page), number != pageNumber { pageNumber = number }
        if scale != view.scaleFactor { scale = view.scaleFactor }
        let text = safeSelectionText(view.currentSelection)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if selectedText != text { selectedText = text; hasSelection = !text.isEmpty }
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
        let pages = Set((0..<document.pageCount).compactMap { document.page(at: $0) })
        session.invalidate(pages)
        refreshOutline()
        view.document = document
        view.initialPage = document.page(at: 0)
        revision += 1
        syncView()
        return true
    }
    func refreshOutline() {
        outline = OutlineEntry.rootChildren(of: document.outlineRoot)
    }
    var activeDisplayPageNumber: Int {
        isPrimaryDocumentActive ? pageNumber : project.activePageNumber
    }
    var activeDisplayPageCount: Int {
        isPrimaryDocumentActive ? count : (project.activeDocument?.pageCount ?? 1)
    }
    func jumpToDisplayPage(_ number: Int) {
        if isPrimaryDocumentActive {
            if let target = try? page(number) { jump(target) }
        } else if let linked = project.activeDocument {
            _ = project.navigate(to: linked.id, pageNumber: number)
        }
    }
    func notify(_ message: String, symbol: String = "info.circle", warning: Bool = false, action: WorkspaceToast.Action? = nil) {
        toastTask?.cancel()
        let entry = WorkspaceToast(message: message, symbol: symbol, isWarning: warning, action: action)
        toast = entry
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(2800))
            guard let self, !Task.isCancelled, self.toast?.id == entry.id else { return }
            self.toast = nil
        }
    }
    func dismissToast() {
        toastTask?.cancel()
        toast = nil
    }
    func suggestedBookmarkTitle(for number: Int? = nil) -> String {
        let target = number ?? pageNumber
        if let raw = (try? page(target))?.string {
            for line in raw.components(separatedBy: .newlines) {
                let clean = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if clean.count >= 2 {
                    return clean.count > 36 ? String(clean.prefix(36)) + "…" : clean
                }
            }
        }
        return "第 \(target) 页"
    }
    func exportAnnotationsMarkdown() -> String {
        var lines = ["# \(name) · 批注笔记", ""]
        var total = 0
        for index in 0..<count {
            guard let page = document.page(at: index) else { continue }
            var seenGroups = Set<String>()
            var pageItems = [PDFAnnotation]()
            for item in page.annotations where item.isEditableObject && !item.isPageDecoration && item.novaRole != "mask" {
                if let groupID = item.userName, groupID.hasPrefix("NovaPDF.group.") {
                    if !seenGroups.insert(groupID).inserted { continue }
                }
                pageItems.append(item)
            }
            guard !pageItems.isEmpty else { continue }
            let n = index + 1
            let chapter = outline.compactMap { entry -> (Int, String)? in
                guard let p = entry.page, let num = number(of: p), num <= n else { return nil }
                return (num, entry.title)
            }.max { $0.0 < $1.0 }?.1
            lines.append(chapter.map { "## 第 \(n) 页 · \($0)" } ?? "## 第 \(n) 页")
            lines.append("")
            for item in pageItems {
                total += 1
                let members = group(item).filter { $0.page === page }
                let quote = members.compactMap { page.selection(for: $0.bounds)?.string?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " ")
                let note = (item.popup?.contents ?? item.contents ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                lines.append("- **[\(item.caption)]** `[p.\(n)]`")
                if !quote.isEmpty && item.type != "FreeText" && item.type != "Text" {
                    lines.append("  > \(quote.replacingOccurrences(of: "\n", with: " "))")
                }
                if !note.isEmpty {
                    lines.append("  - 备注：\(note.replacingOccurrences(of: "\n", with: " "))")
                }
            }
            lines.append("")
        }
        if total == 0 {
            lines.append("_当前文档暂无批注。_")
        }
        return lines.joined(separator: "\n")
    }
    func prepareAnnotationIndex() {
        guard !document.isEncrypted, session.lease != nil else { return }
        Task { [session] in await session.annotations.prepare(session.lease) }
    }
    private(set) var sessionClosed = false
    func closeSession() {
        sessionClosed = true
        project.close()
        stagedDiff.rejectAll()
        copilot.muteSession()
        Task { [knowledge = session.knowledge] in await knowledge.close() }
        cancelBatchOCR()
        primary.citationTask?.cancel(); secondary?.citationTask?.cancel()
        primary.themeLayer.reset(); secondary?.themeLayer.reset()
        session.annotations.discardSourceIndex()
        session.previews.close()
        searchTask?.cancel()
        toastTask?.cancel()
        toast = nil
        cancelExport()
        dismissSelection()
        view.cancelInline()
        select(nil)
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
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.2
            context.allowsImplicitAnimation = context.duration > 0
            if let rect { view.go(to: rect.insetBy(dx: -8, dy: -8), on: page) }
            else { view.go(to: page) }
        }
        syncView()
    }
    func fitWidth() {
        guard let page = view.currentPage else { return }
        guard let width = try? PageGeometryEngine(page).displayedSize.width else { return }
        let columns: CGFloat = [.twoUp, .twoUpContinuous].contains(view.displayMode) ? 2 : 1
        guard width > 0 else { return }
        view.autoScales = false
        view.scaleFactor = max(view.minScaleFactor, (view.bounds.width / columns - 32) / width)
    }
    func fitPage() {
        guard let page = view.currentPage else { return }
        guard let height = try? PageGeometryEngine(page).displayedSize.height else { return }
        guard height > 0 else { return }
        fitWidth()
        view.scaleFactor = max(view.minScaleFactor, min(view.scaleFactor, (view.bounds.height - 24) / height))
    }
    func attempt(_ operation: () throws -> Void) {
        do { try operation() } catch { self.error = error.localizedDescription }
    }

    // Register the reciprocal edit even during undo, so AppKit also builds the redo stack.
    func edit(_ title: String, pages: [PDFPage], apply: @escaping @MainActor () -> Void,
              revert: @escaping @MainActor () -> Void) {
        edit(title, delta: .content(Set(pages)), apply: apply, revert: revert)
    }

    func edit(_ title: String, delta: DocumentDelta, apply: @escaping @MainActor () -> Void,
              revert: @escaping @MainActor () -> Void) {
        guard canPerformPrimaryActions else { return }
        let interval = documentSignposts.beginInterval("Edit transaction")
        defer { documentSignposts.endInterval("Edit transaction", interval) }
        let opensGroup = undo.groupingLevel == 0 && !undo.isUndoing && !undo.isRedoing
        if opensGroup { undo.beginUndoGrouping() }
        session.prepare(delta)
        apply()
        session.commit(delta)
        for reader in [primary, secondary].compactMap({ $0 }) where reader !== view {
            reader.documentView?.needsDisplay = true
            reader.refreshAdornments()
        }
        view.window?.makeFirstResponder(view)
        nonisolated(unsafe) let inverseDelta = delta.inverse
        undo.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated { target.edit(title, delta: inverseDelta, apply: revert, revert: apply) }
        }
        undo.setActionName(title)
        if opensGroup { undo.endUndoGrouping() }
        revision += 1
        syncUndo()
        view.refreshAdornments()
        switch delta {
        case .order:
            refreshFolios()
            refreshOutline()
            refreshSearch()
        case let .content(pages):
            guard let content = view.documentView else { syncView(); return }
            let visible = Set(view.visiblePages)
            for page in pages.intersection(visible) {
                let rect = view.convert(page.bounds(for: view.displayBox), from: page)
                content.setNeedsDisplay(content.convert(rect, from: view))
            }
        }
        syncView()
    }

    @discardableResult
    func mark(_ selection: PDFSelection?, type: PDFAnnotationSubtype, color: Ink, comment: String = "") throws -> [PDFAnnotation] {
        try requirePrimaryDocument()
        guard document.allowsCommenting else { throw WorkspaceError("此文档限制批注。") }
        guard let selection else { throw WorkspaceError("请先选中页面上的文字。") }
        let group = session.annotations.makeGroupID()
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
        let marked = changes.map(\.1)
        if type == .highlight { recordCopilotHighlight(marked) }
        view.clearSelection()
        return marked
    }

    func note(on page: PDFPage, at point: CGPoint, text: String, type: PDFAnnotationSubtype, box displayBox: PDFDisplayBox = .cropBox) throws -> PDFAnnotation {
        try requirePrimaryDocument()
        guard document.allowsCommenting else { throw WorkspaceError("此文档限制批注。") }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw WorkspaceError("请输入便签内容。") }
        let box = page.bounds(for: displayBox)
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
        try requirePrimaryDocument()
        guard document.allowsCommenting else { throw WorkspaceError("此文档限制批注。") }
        let previous = annotation.contents
        guard previous != text else { return }
        edit("编辑批注", pages: [annotation.page].compactMap { $0 }) { annotation.contents = text } revert: { annotation.contents = previous }
    }
    func add(_ items: [(PDFPage, PDFAnnotation)], title: String) {
        let annotations = items.flatMap { page, item in [(page, item)] + (item.popup.map { [(page, $0)] } ?? []) }
        edit(title, pages: items.map(\.0)) { for (page, item) in annotations where !page.annotations.contains(item) { page.addAnnotation(item) } }
        revert: { for (page, item) in annotations.reversed() where page.annotations.contains(item) { page.removeAnnotation(item) } }
    }
    func attachPopup(to annotation: PDFAnnotation, page: PDFPage) {
        let box = page.bounds(for: .cropBox)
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


}

struct NoteDraft: Identifiable {
    let id = UUID()
    let page: PDFPage
    let point: CGPoint
    let type: PDFAnnotationSubtype
    var existing: PDFAnnotation?
}

