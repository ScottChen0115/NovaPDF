import PDFKit
import Observation

/// Each visible paper image is uploaded once. Scrolling moves a compositor layer.
@MainActor final class ThemeSurface: NSView {
    private var tiles = [ViewportTheme.Key: CALayer]()
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func place(_ image: CGImage, key: ViewportTheme.Key, rect: CGRect) {
        guard let layer else { return }
        let tile: CALayer
        if let cached = tiles[key] { tile = cached }
        else {
            tile = CALayer()
            tile.contents = image
            tile.contentsGravity = .resize
            tiles[key] = tile
            layer.addSublayer(tile)
        }
        if tile.frame != rect { tile.frame = rect }
    }
    func keep(_ visible: Set<ViewportTheme.Key>) {
        for key in tiles.keys where !visible.contains(key) { tiles.removeValue(forKey: key)?.removeFromSuperlayer() }
    }
}

@MainActor @Observable final class ViewportTheme {
    struct Key: Hashable {
        let id: UUID, revision: Int, theme: PaperTheme, scale: Int, forced: Bool
    }
    private let worker = PageWorker()
    @ObservationIgnored private var jobs = [Key: Task<Void, Never>]()
    @ObservationIgnored private var frames = [Key: ThemeFrame]()
    private(set) var complexPages = Set<UUID>()
    private var forced = Set<UUID>()

    func hasFrame(for id: UUID) -> Bool { frames.contains { $0.key.id == id && $0.value.pixels != nil } }

    func isForced(_ id: UUID) -> Bool { forced.contains(id) }
    func toggle(_ id: UUID) { if !forced.insert(id).inserted { forced.remove(id) } }

    private func key(for page: PDFPage, in view: ReadingView, pdf: PDFController) -> Key {
        let r = pdf.session.record(for: page)
        let scale = min(6, max(2, Int(ceil(view.scaleFactor * (view.window?.backingScaleFactor ?? 2) * 2))))
        return Key(id: r.id, revision: r.revision, theme: pdf.presentation.theme, scale: scale, forced: forced.contains(r.id))
    }

    func draw(in view: ReadingView, pdf: PDFController) {
        guard pdf.presentation.theme != .crisp else { return }
        for page in view.visiblePages {
            let key = key(for: page, in: view, pdf: pdf)
            guard frames[key]?.pixels != nil else { continue }
            for selection in (view.highlightedSelections ?? []) + [view.currentSelection].compactMap({ $0 }) {
                guard selection.pages.contains(page) else { continue }
                (selection.color ?? NSColor.selectedTextBackgroundColor).withAlphaComponent(0.35).setFill()
                for line in selection.selectionsByLine() where line.pages.contains(page) {
                    view.convert(line.bounds(for: page), from: page).fill()
                }
            }
        }
    }

    func schedule(in view: ReadingView, pdf: PDFController) {
        let theme = pdf.presentation.theme
        guard theme != .crisp else {
            if !jobs.isEmpty || !frames.isEmpty { reset(); view.themeSurface.keep([]) }
            return
        }
        guard view.window != nil else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let activeFormEditing = (view.window?.firstResponder as? NSView)?.isDescendant(of: view) == true
            && view.window?.firstResponder is NSTextView && view.field == nil
        var visible = Set<Key>()
        for page in view.visiblePages {
            let key = key(for: page, in: view, pdf: pdf)
            let liveEditingPage = (view.gesture?.object != nil && view.gesture?.page === page)
                || (pdf.inline?.page === page)
                || (activeFormEditing && page.annotations.contains { $0.type == "Widget" })
            if liveEditingPage { continue }
            visible.insert(key)
            if let image = frames[key]?.pixels {
                let rect = view.convert(page.bounds(for: .cropBox), from: page)
                view.themeSurface.place(image, key: key, rect: view.themeSurface.convert(rect, from: view))
            } else if frames[key] == nil, jobs[key] == nil, let source = pdf.session.source(for: page) {
                jobs[key] = Task { [weak self, weak view, worker] in
                    let frame = await worker.themed(source, theme: theme, scale: CGFloat(key.scale)/2, force: key.forced)
                    guard let self, !Task.isCancelled else { return }
                    jobs[key] = nil
                    frames[key] = frame ?? ThemeFrame(pixels: nil, complex: true)
                    if frames[key]?.complex == true { complexPages.insert(key.id) } else { complexPages.remove(key.id) }
                    view?.refreshAdornments()
                }
            }
        }
        for key in jobs.keys where !visible.contains(key) { jobs.removeValue(forKey: key)?.cancel() }
        view.themeSurface.keep(visible)
        frames = frames.filter { visible.contains($0.key) }
    }

    func reset() {
        for task in jobs.values { task.cancel() }
        jobs.removeAll()
        frames.removeAll()
        complexPages.removeAll()
    }
}
