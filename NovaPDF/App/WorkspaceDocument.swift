import AppKit
import SwiftUI
import PDFKit

final class WorkspaceDocument: NSDocument {
    private var loaded: PDFDocument?
    private var workspace: WorkspaceWindow?
    override class var autosavesInPlace: Bool { false }
    override func read(from data: Data, ofType typeName: String) throws {
        // NSDocument's default synchronous reading policy delivers this callback on the main thread.
        try MainActor.assumeIsolated {
            guard let pdf = PDFDocument(data: data), pdf.isLocked || pdf.pageCount > 0 else {
                throw WorkspaceError("文档为空或已损坏。")
            }
            loaded = pdf
        }
    }
    override func data(ofType typeName: String) throws -> Data {
        workspace?.pdf.view.finishInline()
        guard let data = loaded?.dataRepresentation() else { throw WorkspaceError("无法保存 PDF 数据。") }
        return data
    }
    override func makeWindowControllers() {
        if loaded == nil { loaded = FieldGuide.make() }
        guard let loaded else { return }
        let manager = undoManager ?? UndoManager()
        undoManager = manager
        let controller = PDFController(document: loaded, name: fileURL?.lastPathComponent ?? "NovaPDF 使用指南", undo: manager)
        controller.inspectorVisible = fileURL == nil
        let window = WorkspaceWindow(pdf: controller)
        workspace = window
        addWindowController(window)
    }
    override var displayName: String! {
        get { fileURL == nil ? "NovaPDF 使用指南" : super.displayName }
        set { super.displayName = newValue }
    }
    override var fileURL: URL? {
        didSet {
            if let fileURL { Task { @MainActor [weak self] in self?.workspace?.pdf.name = fileURL.lastPathComponent } }
        }
    }
    override func close() {
        workspace?.agent.stop()
        workspace?.pdf.cancelExport()
        workspace?.pdf.select(nil)
        super.close()
    }
}

@MainActor final class WorkspaceWindow: NSWindowController {
    let pdf: PDFController
    let agent: AgentSession
    init(pdf: PDFController) {
        self.pdf = pdf
        agent = AgentSession(pdf: pdf)
        let content = WorkspaceView(pdf: pdf, agent: agent)
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1240, height: 820),
                           styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                           backing: .buffered, defer: false)
        win.contentViewController = NSHostingController(rootView: content)
        win.setContentSize(NSSize(width: 1240, height: 820))
        win.minSize = NSSize(width: 960, height: 560)
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.setFrameAutosaveName("NovaPDF Workspace")
        win.center()
        super.init(window: win)
        shouldCascadeWindows = true
        pdf.saveFile = { [weak self] in (self?.document as? NSDocument)?.save(nil) }
        pdf.sourceURL = { [weak self] in (self?.document as? NSDocument)?.fileURL }
        pdf.askAgent = { [weak self] prompt in
            guard let self else { return }
            self.pdf.inspectorVisible = true
            self.agent.input = prompt
            self.agent.send(prompt)
        }
    }
    required init?(coder: NSCoder) { nil }
    @objc func exportFlat(_ sender: Any?) { pdf.view.finishInline(); pdf.exportFlattened() }
    @objc func printPDF(_ sender: Any?) { pdf.view.finishInline(); pdf.view.print(with: NSPrintInfo.shared, autoRotate: true) }
    @objc func findInPDF(_ sender: Any?) { pdf.focusSearch?() }
    @objc func goBackInPDF(_ sender: Any?) { pdf.view.goBack(sender) }
    @objc func goForwardInPDF(_ sender: Any?) { pdf.view.goForward(sender) }
    @objc func goToPageInPDF(_ sender: Any?) { pdf.sheet = .goToPage }
    @objc func toggleSidebarPanel(_ sender: Any?) { withAnimation(.easeOut(duration: 0.2)) { pdf.sidebarVisible.toggle() } }
    @objc func toggleAgent(_ sender: Any?) { withAnimation(.easeOut(duration: 0.2)) { pdf.inspectorVisible.toggle() } }
}

