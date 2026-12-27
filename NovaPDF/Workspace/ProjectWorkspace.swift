import AppKit
import Observation
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

struct LinkedOutlineEntry: Identifiable, Sendable {
    let id = UUID()
    let title: String
    let pageNumber: Int?
    let children: [LinkedOutlineEntry]?

    static func build(from root: PDFOutline?, in document: PDFDocument) -> [Self] {
        guard let root else { return [] }
        func read(_ node: PDFOutline) -> Self {
            let dest = node.destination ?? (node.action as? PDFActionGoTo)?.destination
            let pageNum: Int? = dest?.page.flatMap { page in
                let idx = document.index(for: page)
                return idx == NSNotFound ? nil : idx + 1
            }
            let kids = (0..<node.numberOfChildren).compactMap { node.child(at: $0) }.map(read)
            return Self(title: node.label ?? "未命名章节", pageNumber: pageNum, children: kids.isEmpty ? nil : kids)
        }
        return (0..<root.numberOfChildren).compactMap { root.child(at: $0) }.map(read)
    }
}

struct ProjectDocument: Identifiable, Sendable {
    let id: UUID
    let displayName: String
    let fileURL: URL
    let pageCount: Int
    let allowsCopying: Bool
    let fingerprint: DocumentFingerprint
    let lease: SnapshotLease

    func source(at pageNumber: Int) -> PageSource? {
        guard allowsCopying, pageCount > 0, (1...pageCount).contains(pageNumber) else { return nil }
        return .file(lease, pageNumber - 1)
    }
}

@MainActor @Observable final class ProjectContext {
    static let maximumDocuments = 20

    enum Pane: Equatable, Sendable { case main, secondary }
    struct Navigation: Identifiable, Equatable, Sendable {
        let id = UUID()
        let documentID: UUID
        let pageNumber: Int
        let quote: String?
        let pane: Pane
    }

    private var attachedDocuments = [ProjectDocument]()
    private var checkingPrimaryIdentity = false
    var documents: [ProjectDocument] { checkingPrimaryIdentity ? [] : attachedDocuments }
    private(set) var activeDocumentID: UUID?
    private(set) var secondaryDocumentID: UUID?
    private(set) var navigation: Navigation?
    private(set) var loadingCount = 0
    private(set) var activeLinkedOutline: [LinkedOutlineEntry] = []
    @ObservationIgnored weak var activeLinkedView: LinkedPDFView?
    @ObservationIgnored weak var secondaryLinkedView: LinkedPDFView?
    @ObservationIgnored let linkedThumbnailWorker = PageWorker()
    @ObservationIgnored private let linkedThumbnailCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 100
        return cache
    }()
    @ObservationIgnored private var pendingURLs = Set<URL>()
    @ObservationIgnored private var closed = false

    var activeDocument: ProjectDocument? { document(activeDocumentID) }
    var secondaryDocument: ProjectDocument? { document(secondaryDocumentID) }

    func document(_ id: UUID?) -> ProjectDocument? {
        guard let id else { return nil }
        return documents.first { $0.id == id }
    }

    private var lastPages = [UUID: Int]()
    @ObservationIgnored var primaryName: (@MainActor () -> String)?
    @ObservationIgnored var primaryURL: (@MainActor () -> URL?)?
    @ObservationIgnored var primaryFingerprint: (@MainActor () async -> DocumentFingerprint?)?
    @ObservationIgnored private var primaryFingerprints = Set<DocumentFingerprint>()
    @ObservationIgnored private var identityGeneration = UUID()
    @ObservationIgnored var willSwitchTab: (@MainActor (UUID?) -> Void)?

    @ObservationIgnored var didSwitchTab: (@MainActor (UUID?) -> Void)?
    @ObservationIgnored var didRemoveTab: (@MainActor (UUID) -> Void)?
    @ObservationIgnored var didClose: (@MainActor () -> Void)?

    var activePageNumber: Int { activeDocumentID.map(pageNumber(for:)) ?? 1 }

    func pageNumber(for id: UUID) -> Int { lastPages[id, default: 1] }

    func rememberPage(_ number: Int, for id: UUID) {
        guard let source = document(id), (1...source.pageCount).contains(number),
              number != lastPages[id, default: 1] else { return }
        lastPages[id] = number
    }
    func updateActiveOutline(_ entries: [LinkedOutlineEntry], for id: UUID) {
        guard activeDocumentID == id else { return }
        activeLinkedOutline = entries
    }
    func applyTheme(_ theme: PaperTheme) {
        activeLinkedView?.applyTheme(theme)
        secondaryLinkedView?.applyTheme(theme)
    }
    func cachedLinkedThumbnail(source: ProjectDocument, pageIndex: Int) -> NSImage? {
        linkedThumbnailCache.object(forKey: "\(source.id.uuidString)-\(pageIndex)" as NSString)
    }
    func linkedThumbnail(source: ProjectDocument, pageIndex: Int) async -> NSImage? {
        let key = "\(source.id.uuidString)-\(pageIndex)" as NSString
        if let cached = linkedThumbnailCache.object(forKey: key) { return cached }
        guard let cg = await linkedThumbnailWorker.thumbnail(.file(source.lease, pageIndex)) else { return nil }
        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        linkedThumbnailCache.setObject(image, forKey: key)
        return image
    }

    @discardableResult func attach(_ suppliedURL: URL) async throws -> ProjectDocument {
        guard !closed else { throw WorkspaceError("工作区已关闭。") }
        guard !checkingPrimaryIdentity else { throw WorkspaceError("正在重新验证主文档；请稍后添加关联文档。") }
        guard suppliedURL.isFileURL, suppliedURL.pathExtension.lowercased() == "pdf" else {
            throw WorkspaceError("请选择 PDF 文件。")
        }
        let url = suppliedURL.standardizedFileURL
        guard !matchesPrimaryURL(url) else { throw WorkspaceError("这份 PDF 已是主文档。") }
        if let existing = attachedDocuments.first(where: { $0.fileURL == url }) { return existing }
        guard attachedDocuments.count + pendingURLs.count < Self.maximumDocuments else {
            throw WorkspaceError("一个工作区最多关联 \(Self.maximumDocuments) 份 PDF。")
        }
        guard pendingURLs.insert(url).inserted else { throw WorkspaceError("正在打开这份关联 PDF。") }
        loadingCount = pendingURLs.count
        defer {
            pendingURLs.remove(url)
            loadingCount = pendingURLs.count
        }
        let incoming = try await openComparisonSource(suppliedURL)
        // Attach and compare share the same validation; only this method inserts.
        attachedDocuments.append(incoming)
        return incoming
    }

    func openComparisonSource(_ suppliedURL: URL) async throws -> ProjectDocument {
        guard !closed else { throw WorkspaceError("工作区已关闭。") }
        guard !checkingPrimaryIdentity else { throw WorkspaceError("正在重新验证主文档；请稍后选择关联文档。") }
        guard suppliedURL.isFileURL, suppliedURL.pathExtension.lowercased() == "pdf" else {
            throw WorkspaceError("请选择 PDF 文件。")
        }
        let url = suppliedURL.standardizedFileURL
        guard !matchesPrimaryURL(url) else { throw WorkspaceError("这份 PDF 已是主文档。") }
        if let existing = attachedDocuments.first(where: { $0.fileURL == url }) { return existing }
        let worker = Task { try await PageWorker().openProjectSnapshot(suppliedURL) }
        let snapshot = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        try Task.checkCancellation()
        guard !closed else { throw WorkspaceError("工作区已关闭。") }
        if let latest = await primaryFingerprint?() { primaryFingerprints.insert(latest) }
        guard !closed, !checkingPrimaryIdentity, !matchesPrimaryURL(url), !primaryFingerprints.contains(snapshot.fingerprint) else {
            throw WorkspaceError("不能将主文档或内容完全相同的副本作为关联来源。")
        }
        let aliases = [primaryName?() ?? ""] + attachedDocuments.map(\.displayName)
        let label = ProjectSourceLabel.unique(filename: url.lastPathComponent, excluding: aliases)
        return ProjectDocument(id: UUID(), displayName: label, fileURL: url, pageCount: snapshot.count,
                               allowsCopying: snapshot.allowsCopying, fingerprint: snapshot.fingerprint, lease: snapshot.lease)
    }

    private func matchesPrimaryURL(_ url: URL) -> Bool {
        guard let primary = primaryURL?() else { return false }
        return url.standardizedFileURL == primary.standardizedFileURL
            || url.resolvingSymlinksInPath().standardizedFileURL == primary.resolvingSymlinksInPath().standardizedFileURL
    }

    func primaryDidSave(at url: URL) {
        checkingPrimaryIdentity = true
        let generation = UUID()
        identityGeneration = generation
        let collisions = attachedDocuments.filter {
            $0.fileURL.resolvingSymlinksInPath().standardizedFileURL == url.resolvingSymlinksInPath().standardizedFileURL
        }.map(\.id)
        for id in collisions { remove(id) }
        let fingerprint = primaryFingerprint
        Task { [weak self] in
            let latest = await fingerprint?()
            guard let self, !closed, generation == identityGeneration else { return }
            if let latest {
                primaryFingerprints.insert(latest)
                let duplicates = attachedDocuments.filter { primaryFingerprints.contains($0.fingerprint) }.map(\.id)
                for id in duplicates { remove(id) }
            } else {
                // If the new root identity cannot be verified, do not leave a
                // possibly identical source selectable in the same workspace.
                for id in attachedDocuments.map(\.id) { remove(id) }
            }
            checkingPrimaryIdentity = false
        }
    }

    func select(_ id: UUID?) {
        guard id != activeDocumentID, id == nil || document(id) != nil else { return }
        willSwitchTab?(id)
        if id != nil, secondaryDocumentID == id { secondaryDocumentID = nil }
        activeDocumentID = id
        activeLinkedOutline = []
        didSwitchTab?(id)
    }

    func showInSecondary(_ id: UUID?) {
        guard id == nil || document(id) != nil else { return }
        if let id, activeDocumentID == id { select(nil) }
        secondaryDocumentID = id
    }

    @discardableResult func navigate(to id: UUID, pageNumber: Int, quote: String? = nil) -> Bool {
        guard let source = document(id), (1...source.pageCount).contains(pageNumber) else { return false }
        let pane: Pane
        if secondaryDocumentID == id { pane = .secondary }
        else { select(id); pane = .main }
        navigation = .init(documentID: id, pageNumber: pageNumber, quote: quote, pane: pane)
        return true
    }

    func remove(_ id: UUID) {
        if activeDocumentID == id { select(nil) }
        lastPages.removeValue(forKey: id)
        if secondaryDocumentID == id { secondaryDocumentID = nil }
        if navigation?.documentID == id { navigation = nil }
        attachedDocuments.removeAll { $0.id == id }
        didRemoveTab?(id)
    }

    func close() {
        closed = true
        didClose?()
        attachedDocuments.removeAll()
        lastPages.removeAll()
        activeLinkedOutline = []
        activeLinkedView = nil
        secondaryLinkedView = nil
        linkedThumbnailCache.removeAllObjects()
        activeDocumentID = nil
        secondaryDocumentID = nil
        navigation = nil
    }
}

extension PageWorker {
    func openProjectSnapshot(_ url: URL) throws -> (lease: SnapshotLease, count: Int,
                                                   allowsCopying: Bool, fingerprint: DocumentFingerprint) {
        try Task.checkCancellation()
        let (pdf, lease) = try DocumentFileStore.open(url)
        guard !pdf.isLocked, pdf.pageCount > 0 else {
            throw WorkspaceError("请选择已解锁的 PDF，或在独立窗口中打开受保护的文件。")
        }
        return (lease, pdf.pageCount, pdf.allowsCopying, try DocumentFingerprint.file(lease.url))
    }
}

extension PDFController {
    var isPrimaryDocumentActive: Bool { project.activeDocumentID == nil }
    var canPerformPrimaryActions: Bool {
        isPrimaryDocumentActive && (primary.window as? WorkspaceInputWindow)?.isLinkedDocumentFocused != true
    }

    func requirePrimaryDocument() throws {
        guard canPerformPrimaryActions else {
            throw WorkspaceError("关联 PDF 为只读。请先切回主文档再编辑。")
        }
    }

    func switchProjectTab(_ id: UUID?) {
        guard id != project.activeDocumentID else { return }
        project.select(id)
        if isPrimaryDocumentActive { focusCanvas() }
    }

    func displayProjectSplit(_ id: UUID) {
        if project.activeDocumentID != nil { switchProjectTab(nil) }
        if secondary != nil { toggleSplit() }
        project.showInSecondary(id)
        focusCanvas()
    }

    func attachProjectDocuments(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        sidebar = .project
        sidebarVisible = true
        Task { [weak self] in
            guard let self else { return }
            var failures = [String]()
            for url in urls {
                guard !self.sessionClosed else { return }
                if self.sourceURL?()?.standardizedFileURL == url.standardizedFileURL {
                    failures.append("「\(url.lastPathComponent)」已是主文档。")
                    continue
                }
                do { try await self.project.attach(url) }
                catch { failures.append("「\(url.lastPathComponent)」：\(error.localizedDescription)") }
            }
            if !failures.isEmpty, !self.sessionClosed { self.error = failures.joined(separator: "\n") }
        }
    }

    func chooseProjectDocuments() {
        guard let window = primary.window ?? (NSApp.keyWindow as? WorkspaceInputWindow) else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = true
        panel.message = "添加只读关联文件；不会修改原 PDF。"
        panel.beginSheetModal(for: window) { [weak self, weak panel] result in
            MainActor.assumeIsolated {
                guard result == .OK, let panel else { return }
                self?.attachProjectDocuments(panel.urls)
            }
        }
    }
}

struct ProjectTabStrip: View {
    let pdf: PDFController
    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 4) {
                tab(title: pdf.name, selected: pdf.project.activeDocumentID == nil) { pdf.switchProjectTab(nil) }
                ForEach(pdf.project.documents) { document in
                    tab(title: document.displayName, selected: pdf.project.activeDocumentID == document.id) {
                        pdf.switchProjectTab(document.id)
                    }.contextMenu {
                        Button("在右侧分屏打开") { pdf.displayProjectSplit(document.id) }
                        Button("与当前文档对比") { pdf.beginComparison(with: document) }
                        Button("从项目中移除") { pdf.project.remove(document.id) }
                    }
                }
                IconButton("plus", "添加关联 PDF") { pdf.chooseProjectDocuments() }
            }.padding(.horizontal, 10).padding(.vertical, 6)
        }.scrollIndicators(.hidden)
            .background(.thinMaterial)
            .overlay(alignment: .bottom) { Rectangle().fill(DesignTokens.dividerHairline).frame(height: 1) }
    }

    private func tab(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.caption.weight(selected ? .semibold : .regular)).lineLimit(1)
                .padding(.horizontal, 11).padding(.vertical, 5)
                .background(selected ? DesignTokens.accentPrimary.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 6))
        }.buttonStyle(.plain).help(title)
    }
}

struct LinkedDocumentViewport: View {
    let source: ProjectDocument
    let navigation: ProjectContext.Navigation?
    let project: ProjectContext
    var theme: PaperTheme = .crisp
    var isPrimaryPane: Bool = true
    var closeSplit: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: "lock")
                Text(source.displayName).lineLimit(1)
                Text("关联文档 · 只读").foregroundStyle(.secondary)
                Spacer()
                if let closeSplit { IconButton("xmark", "关闭关联分屏", action: closeSplit) }
            }.font(.caption)
                .padding(.horizontal, 10).padding(.vertical, 6).background(.thinMaterial)
            LinkedPDFCanvas(source: source, navigation: navigation, project: project, theme: theme, isPrimaryPane: isPrimaryPane)
        }
        .accessibilityLabel("只读关联 PDF")
    }
}

private struct LinkedPDFCanvas: NSViewRepresentable {
    let source: ProjectDocument
    let navigation: ProjectContext.Navigation?
    let project: ProjectContext
    let theme: PaperTheme
    let isPrimaryPane: Bool

    private func configure(_ view: LinkedPDFView) {
        let id = source.id
        if isPrimaryPane { project.activeLinkedView = view }
        else { project.secondaryLinkedView = view }
        view.reportPage = { [weak project] page in project?.rememberPage(page, for: id) }
        view.reportOutline = { [weak project] outline in
            if isPrimaryPane { project?.updateActiveOutline(outline, for: id) }
        }
        if view.sourceID != id {
            view.open(source, startingAt: project.pageNumber(for: id), theme: theme)
        } else {
            view.applyTheme(theme)
        }
    }

    func makeNSView(context: Context) -> LinkedPDFView {
        let view = LinkedPDFView()
        configure(view)
        return view
    }

    func updateNSView(_ view: LinkedPDFView, context: Context) {
        configure(view)
        if let navigation, navigation.documentID == source.id { view.follow(navigation) }
    }

    static func dismantleNSView(_ view: LinkedPDFView, coordinator: ()) {
        view.reset()
    }
}

@MainActor final class LinkedPDFView: PDFView {
    private(set) var sourceID: UUID?
    private var sourceLease: SnapshotLease?
    private var appliedNavigation: UUID?
    private var pulse: Task<Void, Never>?
    var reportPage: ((Int) -> Void)?
    var reportOutline: (([LinkedOutlineEntry]) -> Void)?
    private let noEditUndoManager = UndoManager()
    override var undoManager: UndoManager? { noEditUndoManager }

    private let themeSurface = ThemeSurface()
    private let themeWorker = PageWorker()
    private var activeTheme = PaperTheme.crisp
    private var themeJobs = [ViewportTheme.Key: Task<Void, Never>]()
    private var themeFrames = [ViewportTheme.Key: ThemeFrame]()

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: nil)
        guard window != nil else { return }
        themeSurface.wantsLayer = true
        if themeSurface.superview == nil {
            if let scroll = documentView?.enclosingScrollView {
                addSubview(themeSurface, positioned: .above, relativeTo: scroll)
            } else {
                addSubview(themeSurface)
            }
        }
        themeSurface.frame = bounds
        themeSurface.autoresizingMask = [.width, .height]
        if let clip = documentView?.enclosingScrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(
                self, selector: #selector(scheduleTheme), name: NSView.boundsDidChangeNotification, object: clip)
        }
        scheduleTheme()
    }

    override func layout() {
        super.layout()
        themeSurface.frame = bounds
        scheduleTheme()
    }

    func open(_ source: ProjectDocument, startingAt number: Int = 1, theme: PaperTheme = .crisp) {
        reset()
        sourceID = source.id
        sourceLease = source.lease
        activeTheme = theme
        let doc = PDFDocument(url: source.lease.url)
        document = doc
        backgroundColor = DesignTokens.canvasDesk(theme)
        displayMode = .singlePageContinuous
        displayDirection = .vertical
        displayBox = .cropBox
        autoScales = true
        if let page = doc?.page(at: number - 1) { go(to: page) }
        if let doc {
            let entries = LinkedOutlineEntry.build(from: doc.outlineRoot, in: doc)
            Task { @MainActor [weak self] in
                guard let self, self.sourceID == source.id else { return }
                self.reportOutline?(entries)
            }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(pageDidChange),
            name: .PDFViewPageChanged, object: self)
        NotificationCenter.default.addObserver(self, selector: #selector(scheduleTheme),
            name: .PDFViewScaleChanged, object: self)
        documentView?.needsDisplay = true
        scheduleTheme()
    }

    func applyTheme(_ theme: PaperTheme) {
        let desk = DesignTokens.canvasDesk(theme)
        if backgroundColor != desk { backgroundColor = desk }
        guard activeTheme != theme else { return }
        activeTheme = theme
        resetTheme()
        scheduleTheme()
    }

    @objc private func scheduleTheme() {
        guard activeTheme != .crisp else {
            resetTheme()
            return
        }
        guard window != nil, bounds.width > 16, bounds.height > 16,
              let sourceID, let sourceLease, let doc = document else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let backing = window?.backingScaleFactor ?? 2
        let scaleUnits = min(6, max(2, Int(ceil(scaleFactor * backing * 2))))
        let pages = visiblePages.isEmpty ? [currentPage ?? doc.page(at: 0)].compactMap { $0 } : visiblePages
        var visible = Set<ViewportTheme.Key>()
        for page in pages {
            let index = doc.index(for: page)
            guard index != NSNotFound else { continue }
            let key = ViewportTheme.Key(id: sourceID, revision: index, theme: activeTheme,
                                        scale: scaleUnits, forced: false, tile: nil)
            visible.insert(key)
            if let image = themeFrames[key]?.pixels {
                let rect = convert(page.bounds(for: .cropBox), from: page)
                themeSurface.place(image, key: key, rect: themeSurface.convert(rect, from: self))
            } else if themeFrames[key] == nil, themeJobs[key] == nil {
                let theme = activeTheme
                let lease = sourceLease
                themeJobs[key] = Task { [weak self, themeWorker] in
                    let frame = await themeWorker.themed(.file(lease, index), theme: theme,
                                                         scale: CGFloat(scaleUnits) / 2, force: false)
                    guard let self, !Task.isCancelled else { return }
                    self.themeJobs[key] = nil
                    self.themeFrames[key] = frame ?? ThemeFrame(pixels: nil, complex: true)
                    self.scheduleTheme()
                }
            }
        }
        for key in themeJobs.keys where !visible.contains(key) { themeJobs.removeValue(forKey: key)?.cancel() }
        themeSurface.keep(visible)
        themeFrames = themeFrames.filter { visible.contains($0.key) }
    }

    private func resetTheme() {
        for task in themeJobs.values { task.cancel() }
        themeJobs.removeAll()
        themeFrames.removeAll()
        themeSurface.keep([])
    }

    @objc private func pageDidChange() {
        scheduleTheme()
        guard let id = sourceID, let page = currentPage, let doc = document else { return }
        let number = doc.index(for: page)
        guard number != NSNotFound else { return }
        Task { @MainActor [weak self] in
            guard let self, sourceID == id else { return }
            reportPage?(number + 1)
        }
    }

    func reset() {
        NotificationCenter.default.removeObserver(self, name: .PDFViewPageChanged, object: self)
        NotificationCenter.default.removeObserver(self, name: .PDFViewScaleChanged, object: self)
        resetTheme()
        pulse?.cancel()
        pulse = nil
        highlightedSelections = nil
        document = nil
        sourceID = nil
        sourceLease = nil
        appliedNavigation = nil
    }

    func follow(_ navigation: ProjectContext.Navigation) {
        guard appliedNavigation != navigation.id, navigation.documentID == sourceID,
              let doc = document, let page = doc.page(at: navigation.pageNumber - 1) else { return }
        appliedNavigation = navigation.id
        pulse?.cancel()
        highlightedSelections = nil
        go(to: page)
        guard doc.allowsCopying, let quote = navigation.quote, !quote.isEmpty,
              let raw = page.string, let range = raw.range(of: quote, options: [.caseInsensitive, .diacriticInsensitive]),
              let selection = page.selection(for: NSRange(range, in: raw)), Self.canExpose(selection) else { return }
        selection.color = DesignTokens.accentNSColor.withAlphaComponent(0.35)
        go(to: selection.bounds(for: page).insetBy(dx: -8, dy: -8), on: page)
        highlightedSelections = [selection]
        pulse = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { self?.highlightedSelections = nil }
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let target = super.hitTest(point) else { return nil }
        let local = convert(point, from: superview)
        if widget(at: local) { return self }
        return target
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        if widget(at: local) { window?.makeFirstResponder(self); return }
        super.mouseDown(with: event)
    }

    private func widget(at point: CGPoint) -> Bool {
        guard let page = page(for: point, nearest: false) else { return false }
        let translated = convert(point, to: page)
        return page.annotations.contains { $0.type == "Widget" && $0.bounds.contains(translated) }
    }

    override func copy(_ sender: Any?) {
        guard document?.allowsCopying == true, let selection = currentSelection, Self.canExpose(selection) else { return }
        super.copy(sender)
    }

    static func canExpose(_ selection: PDFSelection) -> Bool {
        !selection.pages.isEmpty && selection.pages.allSatisfy { page in
            let rect = selection.bounds(for: page)
            return !rect.isEmpty && !page.annotations.contains {
                ($0.isRedaction || $0.novaRole == "mask") && $0.bounds.insetBy(dx: -1.5, dy: -1.5).intersects(rect)
            }
        }
    }
}
