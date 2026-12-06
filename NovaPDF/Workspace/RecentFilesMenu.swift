import AppKit

@MainActor final class RecentFilesMenu: NSObject, NSMenuDelegate {
    let menu = NSMenu(title: "打开最近使用的文件")
    override init() { super.init(); menu.delegate = self }
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let controller = NSDocumentController.shared
        for url in controller.recentDocumentURLs {
            let item = menu.addItem(withTitle: url.lastPathComponent, action: #selector(open(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = url; item.toolTip = url.path
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        menu.addItem(withTitle: "清除菜单", action: #selector(NSDocumentController.clearRecentDocuments(_:)), keyEquivalent: "").target = controller
    }
    @objc private func open(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, error in
            if let error { NSApp.presentError(error) }
        }
    }
}
