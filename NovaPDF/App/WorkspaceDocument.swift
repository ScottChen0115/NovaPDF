import AppKit
import SwiftUI
import PDFKit

final class WorkspaceDocument: NSDocument {
    private var lease: SnapshotLease?
    override func read(from url: URL, ofType typeName: String) throws {
        let (document, lease) = try DocumentFileStore.open(url)
        try MainActor.assumeIsolated { try install(document, lease: lease) }
    }

    @MainActor private func install(_ document: PDFDocument, lease: SnapshotLease?) throws {
        guard document.isLocked || document.pageCount > 0 else { throw WorkspaceError("文档为空或已损坏。") }
        self.lease = lease
        loaded = document
        if let previous = workspace {
            previous.agent.stop()
            previous.pdf.closeSession()
            let frame = previous.window?.frame
            removeWindowController(previous)
            previous.close()
            undoManager?.removeAllActions()
            makeWindowControllers()
            if let frame { workspace?.window?.setFrame(frame, display: false) }
            showWindows()
        }
    }

    override func canAsynchronouslyWrite(to url: URL, ofType typeName: String,
                                         for saveOperation: NSDocument.SaveOperationType) -> Bool { false }

    override func write(to url: URL, ofType typeName: String) throws {
        try MainActor.assumeIsolated { try writePDF(to: url) }
    }

    @MainActor private func writePDF(to url: URL) throws {
        workspace?.pdf.view.finishInline()
        guard let loaded, !loaded.isLocked else { throw WorkspaceError("请先解锁文档。") }
        let directory = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                     appropriateFor: url, create: true)
        let temporary = directory.appendingPathComponent("document.pdf")
        defer {
            try? FileManager.default.removeItem(at: temporary)
            try? FileManager.default.removeItem(at: directory)
        }
        guard loaded.write(to: temporary), let check = PDFDocument(url: temporary),
              (!loaded.isEncrypted || check.isEncrypted),
              check.isLocked || check.pageCount == loaded.pageCount else { throw WorkspaceError("无法完整写入 PDF。") }
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: url)
        }
    }
    private var loaded: PDFDocument?
    private var workspace: WorkspaceWindow?
    override class var autosavesInPlace: Bool { false }
    override func read(from data: Data, ofType typeName: String) throws {
        // NSDocument's default synchronous reading policy delivers this callback on the main thread.
        try MainActor.assumeIsolated {
            guard let pdf = PDFDocument(data: data), pdf.isLocked || pdf.pageCount > 0 else {
                throw WorkspaceError("文档为空或已损坏。")
            }
            try install(pdf, lease: nil)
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
        let controller = PDFController(document: loaded, name: fileURL?.lastPathComponent ?? "NovaPDF 使用指南", undo: manager, lease: lease)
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
        workspace?.pdf.closeSession()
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

