import PDFKit
import UniformTypeIdentifiers

/// A separate PDFKit window for inspecting the source file with native event
/// handling. Form interactions in this window never enter the editor's document.
@MainActor final class CompatibilityReader: NSObject, NSWindowDelegate {
    private struct FileAccess {
        let url: URL
        let scoped: Bool
    }
    private var windows = [NSWindow: FileAccess]()

    @objc func open(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.title = "以兼容阅读模式打开"
        panel.allowedContentTypes = [.pdf]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { _ = try present(url) } catch { NSApp.presentError(error) }
    }

    func present(_ url: URL) throws -> NSWindow {
        let scoped = url.startAccessingSecurityScopedResource()
        guard let doc = PDFDocument(url: url), doc.isLocked || doc.pageCount > 0 else {
            if scoped { url.stopAccessingSecurityScopedResource() }
            throw WorkspaceError("无法打开 PDF。")
        }
        let reader = PDFView()
        reader.document = doc
        reader.displayMode = .singlePageContinuous
        reader.displayBox = .cropBox
        reader.autoScales = true
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 840, height: 720),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.contentView = reader
        window.title = "\(url.lastPathComponent) · 兼容阅读"
        window.isReleasedWhenClosed = false
        window.delegate = self
        windows[window] = FileAccess(url: url, scoped: scoped)
        window.center()
        window.makeKeyAndOrderFront(nil)
        return window
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, let access = windows.removeValue(forKey: window) else { return }
        if access.scoped { access.url.stopAccessingSecurityScopedResource() }
    }
}
