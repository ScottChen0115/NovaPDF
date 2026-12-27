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

    private var coordinatedWrite = false

    override func writeSafely(to url: URL, ofType typeName: String, for saveOperation: NSDocument.SaveOperationType) throws {
        MainActor.assumeIsolated { coordinatedWrite = true }
        defer { MainActor.assumeIsolated { coordinatedWrite = false } }
        try super.writeSafely(to: url, ofType: typeName, for: saveOperation)
        if [.saveOperation, .saveAsOperation].contains(saveOperation) {
            MainActor.assumeIsolated { rotateSnapshot(at: url) }
        }
    }

    @MainActor private func rotateSnapshot(at url: URL) {
        guard loaded?.isEncrypted == false, let fresh = try? SnapshotLease(copying: url) else { return }
        lease = fresh
        workspace?.pdf.session.rotateSnapshot(fresh)
        workspace?.pdf.project.primaryDidSave(at: url)
    }

    override func write(to url: URL, ofType typeName: String) throws {
        try MainActor.assumeIsolated {
            try writePDF(to: url)
            if !coordinatedWrite { rotateSnapshot(at: url) }
        }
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
        window.window?.representedURL = fileURL
    }
    override var displayName: String! {
        get { fileURL == nil ? "NovaPDF 使用指南" : super.displayName }
        set { super.displayName = newValue }
    }
    override var fileURL: URL? {
        didSet {
            let url = fileURL
            Task { @MainActor [weak self] in
                self?.workspace?.window?.representedURL = url
                if let url { self?.workspace?.pdf.name = url.lastPathComponent }
            }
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
    let nativeToolbar: NativeToolbarController
    let agent: AgentSession
    init(pdf: PDFController) {
        self.pdf = pdf
        nativeToolbar = NativeToolbarController(pdf: pdf)
        agent = AgentSession(pdf: pdf)
        let content = WorkspaceView(pdf: pdf, agent: agent)
        let win = WorkspaceInputWindow(contentRect: NSRect(x: 0, y: 0, width: 1240, height: 820),
                           styleMask: [.titled, .closable, .miniaturizable, .resizable],
                           backing: .buffered, defer: false)
        win.contentViewController = NSHostingController(rootView: content)
        win.setContentSize(NSSize(width: 1240, height: 820))
        win.minSize = NSSize(width: 960, height: 560)
        win.pdf = pdf
        win.titleVisibility = .visible
        win.toolbarStyle = .unifiedCompact
        win.toolbar = nativeToolbar.toolbar
        win.setFrameAutosaveName("NovaPDF Workspace")
        win.center()
        super.init(window: win)
        shouldCascadeWindows = true
        pdf.saveFile = { [weak self] in self?.savePrimaryPDF(nil) }
        pdf.sourceURL = { [weak self] in (self?.document as? NSDocument)?.fileURL }
        pdf.isAgentBusy = { [weak self] in self?.agent.busy ?? false }
        pdf.askAgent = { [weak self] prompt in
            guard let self else { return }
            self.pdf.inspectorVisible = true
            self.agent.input = prompt
            self.agent.send(prompt)
        }
    }
    required init?(coder: NSCoder) { nil }
    private func route(_ shortcut: InlineEditShortcut) -> Bool {
        (window as? WorkspaceInputWindow)?.performInlineShortcut(shortcut, pdf: pdf) ?? false
    }
    @objc func addProjectPDFs(_ sender: Any?) { pdf.chooseProjectDocuments() }
    @objc func undoPrimaryEdit(_ sender: Any?) { performWorkspaceUndo(redo: false) }
    @objc func redoPrimaryEdit(_ sender: Any?) { performWorkspaceUndo(redo: true) }
    private func performWorkspaceUndo(redo: Bool) {
        if let manager = (window?.firstResponder as? NSTextView)?.undoManager, manager !== pdf.undo {
            if redo { manager.redo() } else { manager.undo() }
            return
        }
        guard pdf.canPerformPrimaryActions else { return }
        if redo { pdf.undo.redo() } else { pdf.undo.undo() }
    }
    @objc func savePrimaryPDF(_ sender: Any?) {
        guard pdf.canPerformPrimaryActions else {
            pdf.notify("关联 PDF 为只读；切回主文档可保存。", symbol: "lock", warning: true, action: .switchToPrimary)
            return
        }
        (document as? NSDocument)?.save(sender)
    }
    @objc func savePrimaryPDFAs(_ sender: Any?) {
        guard pdf.canPerformPrimaryActions else {
            pdf.notify("关联 PDF 为只读；切回主文档可另存为。", symbol: "lock", warning: true, action: .switchToPrimary)
            return
        }
        (document as? NSDocument)?.saveAs(sender)
    }
    @objc func showCommandPalette(_ sender: Any?) { _ = route(.palette) }
    @objc func showSmartEdit(_ sender: Any?) { _ = route(.smart) }
    @objc func showInlineAI(_ sender: Any?) { _ = route(.inline) }
    @objc func acceptSuggestedEdit(_ sender: Any?) { _ = route(.accept) }
    @objc func rejectSuggestedEdit(_ sender: Any?) { _ = route(.reject) }
    @objc func acceptAllSuggestedEdits(_ sender: Any?) { _ = route(.acceptAll) }
    @objc func comparePDFs(_ sender: Any?) { pdf.beginComparison() }
    @objc func splitPDF(_ sender: Any?) { pdf.toggleSplit() }
    @objc func nextPDFMatch(_ sender: Any?) { pdf.nextMatch(1) }
    @objc func previousPDFMatch(_ sender: Any?) { pdf.nextMatch(-1) }
    @objc func changePaperTheme(_ sender: NSMenuItem) {
        if let theme = PaperTheme(rawValue: sender.title) { pdf.presentation.theme = theme }
    }
    @objc func performZoom(_ sender: NSMenuItem) {
        if !pdf.isPrimaryDocumentActive, let linked = pdf.project.activeLinkedView {
            switch sender.keyEquivalent {
            case "+": linked.zoomIn(nil)
            case "-": linked.zoomOut(nil)
            case "0": linked.autoScales = false; linked.scaleFactor = 1
            default: linked.autoScales = true
            }
            return
        }
        guard pdf.canPerformPrimaryActions else { return }
        switch sender.keyEquivalent {
        case "+": pdf.view.zoomIn(nil)
        case "-": pdf.view.zoomOut(nil)
        case "0": pdf.view.scaleFactor = 1
        default: pdf.fitPage()
        }
    }
    @objc func exportRedacted(_ sender: Any?) {
        pdf.attempt { try pdf.requirePrimaryDocument(); pdf.exportRedactedCopy() }
    }
    @objc func exportFlat(_ sender: Any?) {
        pdf.attempt { try pdf.requirePrimaryDocument(); pdf.view.finishInline(); pdf.exportFlattened() }
    }
    @objc func printPDF(_ sender: Any?) {
        if !pdf.isPrimaryDocumentActive, let linked = pdf.project.activeLinkedView {
            linked.print(with: NSPrintInfo.shared, autoRotate: true)
            return
        }
        pdf.attempt { try pdf.requirePrimaryDocument(); pdf.view.finishInline(); pdf.view.print(with: NSPrintInfo.shared, autoRotate: true) }
    }
    @objc func openBatchOCR(_ sender: Any?) { if pdf.canPerformPrimaryActions { pdf.sheet = .batchOCR } }
    @objc func findInPDF(_ sender: Any?) { pdf.openFind() }
    @objc func goBackInPDF(_ sender: Any?) {
        if !pdf.isPrimaryDocumentActive { pdf.project.activeLinkedView?.goBack(sender); return }
        if pdf.canPerformPrimaryActions, !route(.previous) { pdf.view.goBack(sender) }
    }
    @objc func goForwardInPDF(_ sender: Any?) {
        if !pdf.isPrimaryDocumentActive { pdf.project.activeLinkedView?.goForward(sender); return }
        if pdf.canPerformPrimaryActions, !route(.next) { pdf.view.goForward(sender) }
    }
    @objc func goToPageInPDF(_ sender: Any?) { pdf.sheet = .goToPage }
    @objc func toggleSidebarPanel(_ sender: Any?) { pdf.togglePanel(assistant: false) }
    @objc func toggleAgent(_ sender: Any?) { pdf.togglePanel(assistant: true) }
}

