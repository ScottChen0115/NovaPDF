import PDFKit
import Observation
import SwiftUI

enum SplitAxis: String { case horizontal, vertical }

@MainActor @Observable final class WorkspacePresentation {
    @ObservationIgnored var onThemeChange: (() -> Void)?
    var theme = PaperTheme(rawValue: UserDefaults.standard.string(forKey: "readingTheme") ?? "") ?? .crisp {
        didSet {
            UserDefaults.standard.set(theme.rawValue, forKey: "readingTheme")
            if theme != oldValue { onThemeChange?() }
        }
    }
    var palette = false
    var pageStudio = false
    var splitAxis = SplitAxis.horizontal
    var preview: DecorationDraft?
    var selectedRegion: SelectionRegion?
    var answer: SelectionAnswer?
    var inlineEdit: InlineEditSession?
    var boxedRegion: InlineArea?
    var cropSession: VisualCropSession?
    let smartTable = SmartTableHover()
}

extension PDFController {
    func togglePanel(assistant: Bool) {
        let animation: Animation? = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .spring(duration: 0.22, bounce: 0.12)
        withAnimation(animation) {
            if assistant { inspectorVisible.toggle() } else { sidebarVisible.toggle() }
        }
    }

    func toggleSplit(_ axis: SplitAxis? = nil) {
        if project.secondaryDocumentID != nil {
            project.showInSecondary(nil)
            if axis == nil { return }
            if project.activeDocumentID != nil { switchProjectTab(nil) }
        }
        if let id = project.activeDocumentID {
            displayProjectSplit(id)
            return
        }
        if let axis { presentation.splitAxis = axis }
        if secondary != nil, axis == nil {
            activate(primary)
            if let secondary {
                NotificationCenter.default.removeObserver(self, name: nil, object: secondary)
                secondary.themeLayer.reset()
                secondary.releaseHand()
                secondary.document = nil
            }
            secondary = nil
        } else if secondary == nil {
            let new = ReadingView()
            new.owner = self
            new.displayMode = view.displayMode
            new.displayBox = .cropBox
            new.pageBreakMargins = primary.pageBreakMargins
            new.document = document
            new.autoScales = false
            new.scaleFactor = view.scaleFactor
            if let page = view.currentPage { new.initialPage = page; new.go(to: page) }
            secondary = new
            observe(new)
        }
    }

    func activate(_ next: ReadingView) {
        guard next !== view, next === primary || next === secondary else { return }
        view.finishInline()
        view.highlightedSelections = nil
        closeInlineAI(focus: false)
        presentation.boxedRegion = nil
        dismissSelection()
        selected = nil
        presentation.preview = nil
        activeSecondary = next === secondary
        if !matches.isEmpty { next.highlightedSelections = matches }
        syncView()
        next.refreshAdornments()
    }
    func observe(_ reader: ReadingView) {
        let center = NotificationCenter.default
        for name in [Notification.Name.PDFViewPageChanged, .PDFViewScaleChanged, .PDFViewSelectionChanged] {
            center.addObserver(self, selector: #selector(viewChanged(_:)), name: name, object: reader)
        }
    }
    @objc func viewChanged(_ note: Notification) {
        guard (note.object as? PDFView) === view else { return }
        if note.name != .PDFViewSelectionChanged, presentation.selectedRegion != nil { dismissSelectionIfIdle() }
        if note.name == .PDFViewPageChanged, let preview = presentation.preview, view.currentPage !== preview.page {
            presentation.preview = nil
        }
        view.overlay.needsDisplay = true
        syncView()
    }

    func focusCanvas() { view.window?.makeFirstResponder(view) }
    func openFind() { showSearch = true; presentation.palette = false; focusSearch?() }
    func closeFind() {
        showSearch = false
        query = ""
        project.activeLinkedView?.highlightedSelections = nil
    }
}
