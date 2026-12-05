import SwiftUI
import PDFKit

struct WorkspaceView: View {
    @Bindable var pdf: PDFController
    let agent: AgentSession
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var breathing = false
    @State private var sidebarWidth: CGFloat = 210
    @State private var inspectorWidth: CGFloat = 330
    var body: some View {
        VStack(spacing: 0) {
            WorkspaceToolbar(pdf: pdf)
            if pdf.mode != .read { EditingRibbon(pdf: pdf) }
            GeometryReader { geometry in
                let divider = WorkspaceDivider.thickness
                let remaining = geometry.size.width - 320
                    - (pdf.sidebarVisible ? divider : 0) - (pdf.inspectorVisible ? divider : 0)
                let left = pdf.sidebarVisible ? min(sidebarWidth, max(160, remaining - (pdf.inspectorVisible ? 280 : 0))) : 0
                let right = pdf.inspectorVisible ? min(inspectorWidth, max(280, remaining - left)) : 0
                HStack(spacing: 0) {
                    if pdf.sidebarVisible {
                        SidebarView(pdf: pdf).frame(width: left)
                        paneDivider(left: true, width: left, maximum: remaining - right) { width in
                            sidebarWidth = width
                            if pdf.inspectorVisible { inspectorWidth = right }
                        }
                    }
                    canvas.frame(maxWidth: .infinity, maxHeight: .infinity)
                    if pdf.inspectorVisible {
                        paneDivider(left: false, width: right, maximum: remaining - left) { width in
                            inspectorWidth = width
                            if pdf.sidebarVisible { sidebarWidth = left }
                        }
                        AgentPanel(agent: agent).frame(width: right)
                    }
                }
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .tint(.indigo)
        .onChange(of: pdf.mode) { _, mode in
            pdf.view.finishInline(); pdf.select(nil); pdf.tool = .pointer
            if mode == .pages { pdf.sidebarVisible = true; pdf.sidebar = .pages }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first, url.isFileURL, url.pathExtension.lowercased() == "pdf" else { return false }
            NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, error in
                if let error { NSApp.presentError(error) }
            }
            return true
        }
        .alert("NovaPDF", isPresented: Binding(get: { pdf.error != nil }, set: { if !$0 { pdf.error = nil } })) {
            Button("OK") { pdf.error = nil }
        } message: { Text(pdf.error ?? "") }
        .sheet(item: $pdf.sheet) { kind in EditorSheetView(kind: kind, pdf: pdf) }
        .sheet(item: $pdf.draft) { draft in NoteEditor(pdf: pdf, draft: draft) }
    }
    private func paneDivider(left: Bool, width: CGFloat, maximum: CGFloat,
                             update: @escaping (CGFloat) -> Void) -> some View {
        let resize: (CGFloat) -> Void = { update(max(left ? 160 : 280, min(maximum, $0))) }
        return WorkspaceDivider(width: width, direction: left ? 1 : -1, resize: resize)
            .frame(width: WorkspaceDivider.thickness)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(left ? "导航栏宽度" : "助手宽度")
            .accessibilityValue("\(Int(width)) 点")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: resize(width + 16)
                case .decrement: resize(width - 16)
                @unknown default: break
                }
            }
    }
    private var canvas: some View {
        ZStack {
            PDFCanvas(pdf: pdf, dark: scheme == .dark)
                .accessibilityLabel("PDF 文档")
            if pdf.isLocked {
                UnlockOverlay(pdf: pdf)
            }
            VStack(spacing: 8) {
                if let hint = pdf.tool.hint {
                    Button(hint + "  ×") { pdf.view.finishInline(); pdf.tool = .pointer }.buttonStyle(.bordered)
                }
                Spacer()
                if let progress = pdf.exportProgress {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("正在固化导出第 \(progress.current) / \(progress.total) 页…").font(.callout.monospacedDigit())
                        Button("取消") { pdf.cancelExport() }.buttonStyle(.bordered)
                    }.modifier(FloatingBar())
                } else if agent.busy {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(agent.liveAction.isEmpty ? "DeepSeek 正在处理…" : agent.liveAction).font(.callout)
                        Button("停止") { agent.stop() }.buttonStyle(.bordered)
                    }.modifier(FloatingBar())
                } else if !pdf.query.isEmpty {
                    HStack {
                        Text(pdf.matches.isEmpty ? "没有匹配项" : "\(pdf.matchIndex + 1) / \(pdf.matches.count) 个匹配项")
                        IconButton("chevron.up", "上一个匹配项") { pdf.nextMatch(-1) }
                        IconButton("chevron.down", "下一个匹配项") { pdf.nextMatch(1) }
                    }.font(.caption.monospacedDigit()).modifier(FloatingBar())
                }
            }.padding(12)
        }
        .overlay {
            if !agent.liveAction.isEmpty {
                Rectangle().strokeBorder(Color.indigo.opacity(breathing ? 0.85 : 0.35), lineWidth: 1.5)
                    .allowsHitTesting(false)
                    .onAppear { withAnimation(reduceMotion ? nil : .easeInOut(duration: 1.2).repeatForever(autoreverses: true)) { breathing = true } }
                    .onDisappear { breathing = false }
            }
        }
    }
}
struct PDFCanvas: NSViewRepresentable {
    let pdf: PDFController
    let dark: Bool
    func makeNSView(context: Context) -> PDFView { pdf.view }
    func updateNSView(_ view: PDFView, context: Context) {
        view.backgroundColor = dark ? NSColor(srgbRed: 22/255, green: 23/255, blue: 26/255, alpha: 1)
            : NSColor(srgbRed: 236/255, green: 238/255, blue: 242/255, alpha: 1)
    }
}
struct IconButton: View {
    let symbol: String
    let title: String
    let action: () -> Void
    init(_ symbol: String, _ title: String, action: @escaping () -> Void) { self.symbol = symbol; self.title = title; self.action = action }
    var body: some View {
        Button(action: action) { Image(systemName: symbol).font(.system(size: 14, weight: .medium)).frame(width: 24, height: 24) }
            .buttonStyle(.plain).help(title).accessibilityLabel(title)
    }
}
private struct FloatingBar: ViewModifier {
    func body(content: Content) -> some View {
        content.padding(.horizontal, 12).padding(.vertical, 6)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.08)))
            .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
    }
}
private struct UnlockOverlay: View {
    let pdf: PDFController
    @State private var password = ""
    @State private var wrong = false
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.doc").font(.system(size: 32, weight: .light)).foregroundStyle(.indigo)
            Text("此 PDF 受密码保护").font(.title3.weight(.semibold))
            Text("输入密码以查看和编辑「\(pdf.name)」。").font(.callout).foregroundStyle(.secondary)
            SecureField("输入文档密码", text: $password)
                .textFieldStyle(.roundedBorder).frame(width: 240)
                .onSubmit { submit() }
            if wrong {
                Text("密码不正确，请重试。").font(.caption).foregroundStyle(.red)
            }
            Button("解锁文档") { submit() }
                .buttonStyle(.borderedProminent).disabled(password.isEmpty)
        }
        .padding(28)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.primary.opacity(0.10)))
        .shadow(color: .black.opacity(0.14), radius: 16, y: 6)
    }
    private func submit() {
        guard !password.isEmpty else { return }
        if !pdf.unlock(password: password) {
            wrong = true
            password = ""
        }
    }
}
private struct NoteEditor: View {
    let pdf: PDFController
    let draft: NoteDraft
    @State private var text = ""
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(draft.existing == nil ? "添加便签" : "编辑备注")
                .font(.title3.weight(.semibold))
            Group {
                TextEditor(text: $text).font(.body).frame(width: 320, height: 100)
                HStack {
                    Spacer()
                    Button("取消") { dismiss() }
                    Button(draft.existing == nil ? "添加" : "保存") {
                        pdf.attempt {
                            if let existing = draft.existing { try pdf.comment(existing, text: text) }
                            else { _ = try pdf.note(on: draft.page, at: draft.point, text: text, type: draft.type) }
                        }
                        dismiss()
                    }.keyboardShortcut(.defaultAction).disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }.padding(24).onAppear { text = draft.existing?.popup?.contents ?? (draft.existing?.type == "FreeText" ? "" : draft.existing?.contents ?? "") }
    }
}

