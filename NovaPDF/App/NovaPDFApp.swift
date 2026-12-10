import AppKit
import SwiftUI

@main @MainActor
enum NovaPDFApp {
    static func main() {
        let app = NSApplication.shared
        let delegate = ApplicationDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        delegate.installMenus()
        withExtendedLifetime(delegate) { app.run() }
    }
}
@MainActor final class ApplicationDelegate: NSObject, NSApplicationDelegate {
    private let recentFiles = RecentFilesMenu()
    private var settings: NSWindow?
    private lazy var shortcutReference = ShortcutReferenceController()
    private let compatibilityReader = CompatibilityReader()
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool { true }
    func applicationOpenUntitledFile(_ sender: NSApplication) -> Bool {
        do { _ = try NSDocumentController.shared.openUntitledDocumentAndDisplay(true); return true }
        catch { NSApp.presentError(error); return false }
    }
    @objc func showSettings() {
        if settings == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView()))
            window.title = "NovaPDF 设置"
            window.styleMask = [.closable, .titled]
            window.isReleasedWhenClosed = false
            window.center()
            settings = window
        }
        settings?.makeKeyAndOrderFront(nil)
    }
    @objc func showShortcutReference(_ sender: Any?) { shortcutReference.show() }

    func installMenus() {
        let main = NSMenu()
        func menu(_ name: String) -> NSMenu {
            let item = NSMenuItem()
            let submenu = NSMenu(title: name)
            main.addItem(item)
            item.submenu = submenu
            return submenu
        }
        func action(_ menu: NSMenu, _ title: String, _ selector: String, _ key: String = "",
                    modifiers: NSEvent.ModifierFlags = .command, target: AnyObject? = nil) {
            let item = menu.addItem(withTitle: title, action: NSSelectorFromString(selector), keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            item.target = target
        }
        let app = menu("NovaPDF")
        action(app, "关于 NovaPDF", "orderFrontStandardAboutPanel:")
        app.addItem(.separator())
        action(app, "设置…", "showSettings", ",", target: self)
        app.addItem(.separator())
        action(app, "隐藏 NovaPDF", "hide:", "h")
        action(app, "退出 NovaPDF", "terminate:", "q")
        let file = menu("文件")
        action(file, "打开文件…", "openDocument:", "o", target: NSDocumentController.shared)
        action(file, "添加关联文档到工作区…", "addProjectPDFs:", "o", modifiers: [.command, .shift])
        let recent = NSMenuItem(title: "打开最近使用的文件", action: nil, keyEquivalent: "")
        file.addItem(recent); recent.submenu = recentFiles.menu
        action(file, "以兼容阅读模式打开…", "open:", target: compatibilityReader)
        action(file, "打开使用指南", "newDocument:", "n", target: NSDocumentController.shared)
        file.addItem(.separator())
        action(file, "保存", "savePrimaryPDF:", "s")
        action(file, "另存为…", "savePrimaryPDFAs:", "s", modifiers: [.command, .shift])
        action(file, "导出真脱敏副本…", "exportRedacted:")
        action(file, "固化导出…", "exportFlat:", "s", modifiers: [.command, .option, .shift])
        file.addItem(.separator())
        action(file, "打印…", "printPDF:", "p")
        action(file, "关闭", "performClose:", "w")
        let edit = menu("编辑")
        action(edit, "撤销", "undoPrimaryEdit:", "z")
        action(edit, "重做", "redoPrimaryEdit:", "z", modifiers: [.command, .shift])
        edit.addItem(.separator())
        for (title, selector, key) in [("剪切","cut:","x"),("复制","copy:","c"),("粘贴","paste:","v"),("全选","selectAll:","a")] {
            action(edit, title, selector, key)
        }
        action(edit, "原位 AI 编辑…", "showInlineAI:", "i")
        action(edit, "接受当前 AI 建议", "acceptSuggestedEdit:", "y")
        action(edit, "拒绝当前 AI 建议（⌘N）", "rejectSuggestedEdit:")
        action(edit, "接受全部 AI 建议", "acceptAllSuggestedEdits:", "y", modifiers: [.command, .shift])
        action(edit, "批量 OCR…", "openBatchOCR:")
        action(edit, "查找…", "findInPDF:", "f")
        let view = menu("显示")
        action(view, "切换侧边栏", "toggleSidebarPanel:", "s", modifiers: [.command, .control])
        action(view, "命令面板…", "showCommandPalette:", "p", modifiers: [.command, .shift])
        action(view, "智能命令或原位编辑…", "showSmartEdit:", "k")
        action(view, "单文档分屏", "splitPDF:", "d", modifiers: [.control,.command])
        action(view, "对比两份 PDF…", "comparePDFs:", "d", modifiers: [.option, .command])
        action(view, "切换全屏", "toggleFullScreen:", "f", modifiers: [.control,.command])
        for (title, key) in [("放大","+"),("缩小","-"),("实际大小","0"),("适应页面","9")] {
            action(view, title, "performZoom:", key)
        }
        action(edit, "下一个匹配", "nextPDFMatch:", "g")
        action(edit, "上一个匹配", "previousPDFMatch:", "g", modifiers: [.shift,.command])
        let item = NSMenuItem(title: "纸张外观", action: nil, keyEquivalent: "")
        view.addItem(item)
        let themes = NSMenu(title: "纸张外观"); item.submenu = themes
        for theme in PaperTheme.allCases { action(themes, theme.rawValue, "changePaperTheme:") }
        action(view, "文档助手", "toggleAgent:", "a", modifiers: [.shift, .command])
        view.addItem(.separator())
        action(view, "前往页面…", "goToPageInPDF:", "g", modifiers: [.command, .option])
        action(view, "后退", "goBackInPDF:", "[")
        action(view, "前进", "goForwardInPDF:", "]")
        let window = menu("窗口")
        action(window, "最小化", "performMiniaturize:", "m")
        action(window, "缩放", "performZoom:")
        let help = menu("帮助")
        action(help, "快捷键列表", "showShortcutReference:", "/", target: self)
        NSApp.helpMenu = help
        NSApp.windowsMenu = window
        NSApp.mainMenu = main
    }
}

