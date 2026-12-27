import AppKit
import Observation
import PDFKit

@MainActor final class NativeToolbarController: NSObject, NSToolbarDelegate, NSMenuDelegate {
    let toolbar = NSToolbar(identifier: "NovaPDF.workspace")
    let pdf: PDFController
    private let modes = NSSegmentedControl(labels: WorkspaceMode.allCases.map(\.rawValue), trackingMode: .selectOne, target: nil, action: nil)
    private let pageItem = NSToolbarItem(itemIdentifier: .init("page"))
    private let zoom = NSMenuToolbarItem(itemIdentifier: .init("appearance"))
    init(pdf: PDFController) {
        self.pdf = pdf
        super.init()
        modes.target = self; modes.action = #selector(changeMode)
        modes.setAccessibilityLabel("工作模式")
        pageItem.isBordered = true
        pageItem.label = "前往页面"
        pageItem.toolTip = "前往页面（⌥⌘G）"
        pageItem.target = self
        pageItem.action = #selector(goToPage)
        pageItem.visibilityPriority = .high
        toolbar.displayMode = .iconOnly; toolbar.sizeMode = .small; toolbar.delegate = self
        toolbar.centeredItemIdentifier = .init("mode")
        zoom.menu = appearanceMenu()
        zoom.menu.delegate = self
        refresh()
    }
    private func refresh() {
        withObservationTracking {
            let segment = WorkspaceMode.allCases.firstIndex(of: pdf.mode) ?? 0
            if modes.selectedSegment != segment { modes.selectedSegment = segment }
            let current = pdf.activeDisplayPageNumber
            let total = pdf.activeDisplayPageCount
            let pageLabel = "\(current) / \(total)"
            if pageItem.title != pageLabel { pageItem.title = pageLabel }
            let percent = "\(Int((pdf.scale * 100).rounded()))%"
            if zoom.title != percent { zoom.title = percent; zoom.label = percent }
            zoom.toolTip = "第 \(current) / \(total) 页 · 缩放与外观"
        } onChange: { [weak self] in Task { @MainActor in self?.refresh() } }
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        for item in menu.items {
            guard let key = item.representedObject as? String else { continue }
            let checked: Bool
            switch key {
            case "single": checked = pdf.view.displayMode == .singlePage
            case "continuous": checked = pdf.view.displayMode == .singlePageContinuous
            case "two": checked = pdf.view.displayMode == .twoUpContinuous
            default: checked = key == pdf.presentation.theme.rawValue
            }
            item.state = checked ? .on : .off
        }
    }
    private func appearanceMenu() -> NSMenu {
        let menu = NSMenu()
        func addGroup(_ entries: [(String, String)]) {
            for (title, key) in entries {
                let item = menu.addItem(withTitle: title, action: #selector(appearance(_:)), keyEquivalent: "")
                item.target = self; item.representedObject = key; item.state = pdf.presentation.theme.rawValue == key ? .on : .off
            }
        }
        addGroup([("放大", "in"), ("缩小", "out"), ("实际大小", "actual"), ("适应宽度", "width"), ("适应页面", "fit")])
        menu.addItem(.separator())
        addGroup([("单页", "single"), ("连续", "continuous"), ("双页", "two")])
        menu.addItem(.separator())
        addGroup(PaperTheme.allCases.map { ($0.rawValue, $0.rawValue) })
        return menu
    }
    @objc private func appearance(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        if !pdf.isPrimaryDocumentActive, let linked = pdf.project.activeLinkedView {
            switch key {
            case "in": linked.zoomIn(nil)
            case "out": linked.zoomOut(nil)
            case "actual": linked.autoScales = false; linked.scaleFactor = 1
            case "width", "fit": linked.autoScales = true
            case "single": linked.displayMode = .singlePage
            case "continuous": linked.displayMode = .singlePageContinuous
            case "two": linked.displayMode = .twoUpContinuous
            default: if let theme = PaperTheme(rawValue: key) { pdf.presentation.theme = theme }
            }
            return
        }
        switch key {
        case "in": pdf.view.zoomIn(nil)
        case "out": pdf.view.zoomOut(nil)
        case "actual": pdf.view.scaleFactor = 1
        case "width": pdf.fitWidth()
        case "fit": pdf.fitPage()
        case "single": pdf.view.displayMode = .singlePage
        case "continuous": pdf.view.displayMode = .singlePageContinuous
        case "two": pdf.view.displayMode = .twoUpContinuous
        default: if let theme = PaperTheme(rawValue: key) { pdf.presentation.theme = theme }
        }
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(toolbar) }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.init("side"), .init("page"), .flexibleSpace, .init("mode"), .flexibleSpace, .init("split"), .init("appearance"), .init("find"), .init("palette"), .init("agent")]
    }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if id.rawValue == "page" { return pageItem }
        if id.rawValue == "appearance" { zoom.showsIndicator = true; zoom.visibilityPriority = .high; return zoom }
        let item = NSToolbarItem(itemIdentifier: id)
        if id.rawValue == "mode" { item.view = modes; item.label = "工作模式"; item.visibilityPriority = .high; return item }
        let spec: (String,String,Selector)
        switch id.rawValue {
        case "side": spec = ("侧边栏","sidebar.left",#selector(sidebar))
        case "split": spec = ("分屏 ⌃⌘D","rectangle.split.2x1",#selector(split))
        case "find": spec = ("查找 ⌘F","magnifyingglass",#selector(find))
        case "palette": spec = ("命令面板 ⌘K","command",#selector(palette))
        case "agent": spec = ("文档助手 ⇧⌘A","sparkles",#selector(agent))
        default: return nil
        }
        item.label = spec.0; item.toolTip = spec.0
        item.image = NSImage(systemSymbolName: spec.1, accessibilityDescription: spec.0)
        item.target = self; item.action = spec.2
        item.visibilityPriority = id.rawValue == "split" || id.rawValue == "palette" ? .low : .standard
        return item
    }
    @objc private func changeMode() { pdf.mode = WorkspaceMode.allCases[modes.selectedSegment] }
    @objc private func goToPage() { pdf.sheet = .goToPage }
    @objc private func sidebar() { pdf.togglePanel(assistant: false) }
    @objc private func split() { pdf.toggleSplit() }
    @objc private func find() { pdf.openFind() }
    @objc private func palette() { pdf.presentation.palette.toggle() }
    @objc private func agent() { pdf.togglePanel(assistant: true) }
}
