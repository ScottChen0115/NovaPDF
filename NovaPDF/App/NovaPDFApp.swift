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
    private var settings: NSWindow?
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
        action(file, "以兼容阅读模式打开…", "open:", target: compatibilityReader)
        action(file, "打开使用指南", "newDocument:", "n", target: NSDocumentController.shared)
        file.addItem(.separator())
        action(file, "保存", "saveDocument:", "s")
        action(file, "另存为…", "saveDocumentAs:", "s", modifiers: [.command, .shift])
        action(file, "固化导出…", "exportFlat:", "s", modifiers: [.command, .option, .shift])
        file.addItem(.separator())
        action(file, "打印…", "printPDF:", "p")
        action(file, "关闭", "performClose:", "w")
        let edit = menu("编辑")
        action(edit, "撤销", "undo:", "z")
        action(edit, "重做", "redo:", "z", modifiers: [.command, .shift])
        edit.addItem(.separator())
        for (title, selector, key) in [("剪切","cut:","x"),("复制","copy:","c"),("粘贴","paste:","v"),("全选","selectAll:","a")] {
            action(edit, title, selector, key)
        }
        action(edit, "查找…", "findInPDF:", "f")
        let view = menu("显示")
        action(view, "切换侧边栏", "toggleSidebarPanel:", "s", modifiers: [.command, .control])
        action(view, "AI 助手", "toggleAgent:", "a", modifiers: [.shift, .command])
        view.addItem(.separator())
        action(view, "前往页面…", "goToPageInPDF:", "g", modifiers: [.command, .option])
        action(view, "后退", "goBackInPDF:", "[")
        action(view, "前进", "goForwardInPDF:", "]")
        let window = menu("窗口")
        action(window, "最小化", "performMiniaturize:", "m")
        action(window, "缩放", "performZoom:")
        NSApp.windowsMenu = window
        NSApp.mainMenu = main
    }
}

