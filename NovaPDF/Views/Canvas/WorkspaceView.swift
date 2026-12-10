import SwiftUI
import PDFKit

struct WorkspaceView: View {
    @Bindable var pdf: PDFController
    let agent: AgentSession
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(ProactiveCopilot.settingsKey) private var proactiveEnabled = true
    @State private var breathing = false
    @State private var sidebarWidth: CGFloat = 210
    @State private var inspectorWidth: CGFloat = 330
    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geometry in
                let divider = WorkspaceDivider.thickness
                let remaining = geometry.size.width - 320
                    - (pdf.sidebarVisible ? divider : 0) - (pdf.inspectorVisible ? divider : 0)
                let left = pdf.sidebarVisible ? min(sidebarWidth, max(160, remaining - (pdf.inspectorVisible ? 280 : 0))) : 0
                let right = pdf.inspectorVisible ? min(inspectorWidth, max(280, remaining - left)) : 0
                HStack(spacing: 0) {
                    if pdf.sidebarVisible {
                        SidebarView(pdf: pdf).frame(width: left).transition(.move(edge: .leading).combined(with: .opacity))
                        Color.clear.frame(width: divider)
                    }
                    VStack(spacing: 0) {
                        if !pdf.project.documents.isEmpty { ProjectTabStrip(pdf: pdf) }
                        Group {
                            if pdf.presentation.pageStudio && pdf.isPrimaryDocumentActive {
                                PageStudioView(pdf: pdf)
                            } else if let linked = pdf.project.secondaryDocument {
                                HSplitView {
                                    projectPrimaryViewport
                                    LinkedDocumentViewport(source: linked,
                                        navigation: pdf.project.navigation.flatMap { $0.pane == .secondary ? $0 : nil },
                                        project: pdf.project, closeSplit: { pdf.project.showInSecondary(nil) })
                                }
                            } else if let secondary = pdf.secondary, pdf.isPrimaryDocumentActive {
                                if pdf.presentation.splitAxis == .horizontal {
                                    HSplitView { viewport(pdf.primary); viewport(secondary) }
                                } else { VSplitView { viewport(pdf.primary); viewport(secondary) } }
                            } else { projectPrimaryViewport }
                        }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    if pdf.inspectorVisible {
                        Color.clear.frame(width: divider)
                        AgentPanel(agent: agent).frame(width: right).transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
                .overlay(alignment: .leading) {
                    if pdf.sidebarVisible {
                        paneDivider(left: true, width: left, maximum: remaining - right) { sidebarWidth = $0 }
                            .offset(x: left - 3.5)
                    }
                }
                .overlay(alignment: .trailing) {
                    if pdf.inspectorVisible {
                        paneDivider(left: false, width: right, maximum: remaining - left) { inspectorWidth = $0 }
                            .offset(x: 3.5 - right)
                    }
                }
            }
        }
        .overlay {
            if pdf.presentation.palette {
                GeometryReader { g in
                    ZStack(alignment: .top) {
                        Color.black.opacity(0.08).onTapGesture { pdf.presentation.palette = false; pdf.focusCanvas() }
                        CommandPalette(pdf: pdf).frame(width: min(560, g.size.width-48)).padding(.top, g.size.height*0.20)
                    }
                }
            }
        }
        .tint(DesignTokens.accentPrimary)
        .onChange(of: proactiveEnabled) { _, enabled in pdf.copilot.settingsChanged(enabled) }
        .onChange(of: pdf.mode) { _, mode in
            if mode == .pages { pdf.sidebarVisible = true; pdf.sidebar = .pages }
            else { pdf.presentation.pageStudio = false }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first, url.isFileURL, url.pathExtension.lowercased() == "pdf" else { return false }
            NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, error in
                if let error { NSApp.presentError(error) }
            }
            return true
        }
        .alert("NovaPDF", isPresented: Binding(get: { pdf.error != nil }, set: { if !$0 { pdf.error = nil } })) {
            Button("好") { pdf.error = nil }
        } message: { Text(pdf.error ?? "") }
        .sheet(item: $pdf.sheet) { kind in EditorSheetView(kind: kind, pdf: pdf) }
        .sheet(item: $pdf.draft) { draft in NoteEditor(pdf: pdf, draft: draft) }
        .sheet(item: $pdf.comparison) { comparison in
            DocumentCompareView(comparison: comparison) { pdf.askAgent?($0) }
        }
    }
    @ViewBuilder private var projectPrimaryViewport: some View {
        if let linked = pdf.project.activeDocument {
            LinkedDocumentViewport(source: linked,
                navigation: pdf.project.navigation.flatMap { $0.pane == .main ? $0 : nil },
                project: pdf.project)
        } else {
            viewport(pdf.primary)
        }
    }
    private func paneDivider(left: Bool, width: CGFloat, maximum: CGFloat,
                             update: @escaping (CGFloat) -> Void) -> some View {
        let resize: (CGFloat) -> Void = { update(max(left ? 160 : 280, min(maximum, $0))) }
        return WorkspaceDivider(width: width, direction: left ? 1 : -1, resize: resize, reset: { update(left ? 210 : 330) })
            .frame(width: 8)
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
    private func viewport(_ reader: ReadingView) -> some View {
        let active = reader === pdf.view
        return ZStack {
            PDFCanvas(pdf: pdf, reader: reader)
                .accessibilityLabel("PDF 文档")
            if pdf.isLocked {
                UnlockOverlay(pdf: pdf)
            }
            if active { VStack(spacing: 8) {
                if pdf.mode != .read {
                    ToolIsland(pdf: pdf).frame(maxWidth: pdf.mode == .edit && (pdf.inline != nil || pdf.selected?.type == "FreeText") ? 820 : (pdf.mode == .pages ? 390 : 490))
                }
                if let hint = pdf.tool.hint {
                    Button { pdf.view.finishInline(); pdf.tool = .pointer } label: {
                        HStack(spacing: 6) {
                            Text(hint).font(.caption.weight(.medium))
                            Image(systemName: "xmark").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                        }
                    }.buttonStyle(.plain).modifier(FloatingBar())
                }
                Spacer()
                if proactiveEnabled, !agent.busy, let suggestion = pdf.canvasCopilotSuggestion {
                    HStack {
                        Spacer()
                        CopilotCapsule(suggestion: suggestion, accept: pdf.activateCopilotSuggestion, dismiss: pdf.copilot.muteSession)
                    }
                }
                if pdf.copilot.scanning {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在本机查找同类脱敏项…").font(.caption)
                    }.modifier(FloatingBar())
                }
                if !pdf.stagedDiff.hunks.isEmpty { StagedDiffReviewBar(pdf: pdf) }
                if let notice = pdf.paragraphNotice {
                    Button { pdf.paragraphNotice = nil } label: {
                        Label(notice, systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(DesignTokens.warning)
                        Image(systemName: "xmark").font(.caption2)
                    }.buttonStyle(.plain).modifier(FloatingBar())
                }
                if let progress = pdf.ocrProgress {
                    HStack(spacing: 10) {
                        ProgressView(value: Double(progress.current), total: Double(progress.total)).frame(width: 68)
                        Text("识别页面 \(progress.current) / \(progress.total)").font(.callout.monospacedDigit())
                        Button("取消") { pdf.cancelBatchOCR() }.buttonStyle(.bordered)
                    }.modifier(FloatingBar())
                } else if let progress = pdf.exportProgress {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("正在固化导出第 \(progress.current) / \(progress.total) 页…").font(.callout.monospacedDigit())
                        Button("取消") { pdf.cancelExport() }.buttonStyle(.bordered)
                    }.modifier(FloatingBar())
                } else if agent.busy {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(agent.liveAction.isEmpty ? "文档助手正在处理…" : agent.liveAction).font(.callout)
                        Button("停止") { agent.stop() }.buttonStyle(.bordered)
                    }.modifier(FloatingBar())
                } else if pdf.pendingRedactionCount > 0 {
                    HStack(spacing: 10) {
                        Image(systemName: "eye.slash.fill").foregroundStyle(.red)
                        Text("已标记 \(pdf.pendingRedactionCount) 处待真脱敏区域 · 普通保存仍保留底层原文").font(.caption)
                        Button("导出真脱敏副本") { pdf.exportRedactedCopy() }
                            .buttonStyle(.borderedProminent).controlSize(.small)
                    }.modifier(FloatingBar())
                }
            }.padding(12) }
        }
        .overlay(alignment: .topTrailing) {
            if active, pdf.showSearch { FindPanel(pdf: pdf).padding(12) }
            else if active, let draft = pdf.presentation.preview { LiveInspector(draft: draft, pdf: pdf).padding(.top, 56).padding(.trailing, 12) }
        }
        .overlay(alignment: .bottomLeading) {
            if pdf.presentation.theme != .crisp, let page = reader.currentPage,
               reader.themeLayer.complexPages.contains(pdf.session.record(for: page).id) {
                let id = pdf.session.record(for: page).id
                Button {
                    reader.themeLayer.toggle(id); reader.refreshAdornments()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "photo.on.rectangle.angled").font(.caption2)
                        Text(reader.themeLayer.isForced(id) ? "此页已手动调色 · 恢复原色" : "此页含复杂图像已保持原色 · 切换反色").font(.caption)
                    }
                }.buttonStyle(.plain).modifier(FloatingBar()).padding(12)
            }
        }
        .overlay {
            if active, pdf.presentation.inlineEdit == nil, let region = pdf.presentation.selectedRegion {
                GeometryReader { g in
                    let width = min(pdf.presentation.answer == nil ? 336.0 : 356, max(1,g.size.width-12))
                    SelectionCard(region: region, pdf: pdf, agent: agent).frame(width: width)
                        .modifier(StudioFloatingSurface(cornerRadius: pdf.presentation.answer == nil ? 18 : 14))
                        .modifier(SelectionPlacement(anchor: region.anchor, available: g.size))
                }

            }
        }
        .overlay { if active { SmartTableOverlay(pdf: pdf, reader: reader, agent: agent) } }
        .overlay { if active { InlineEditOverlay(pdf: pdf, agent: agent, reader: reader) } }
        .overlay { if active && pdf.secondary != nil { Rectangle().strokeBorder(DesignTokens.focusRing.opacity(0.48)).allowsHitTesting(false) } }
        .overlay {
            if !agent.liveAction.isEmpty {
                Rectangle().strokeBorder(DesignTokens.accentPrimary.opacity(breathing ? 0.78 : 0.28), lineWidth: 1.5)
                    .allowsHitTesting(false)
                    .onAppear { withAnimation(reduceMotion ? nil : .easeInOut(duration: 1.2).repeatForever(autoreverses: true)) { breathing = true } }
                    .onDisappear { breathing = false }
            }
        }
    }
}
struct PDFCanvas: NSViewRepresentable {
    let pdf: PDFController
    let reader: ReadingView
    func makeNSView(context: Context) -> PDFView { reader }
    func updateNSView(_ view: PDFView, context: Context) {
        let desk = DesignTokens.canvasDesk(pdf.presentation.theme)
        if view.backgroundColor != desk {
            view.backgroundColor = desk
            reader.refreshAdornments()
        }
    }

}
struct IconButton: View {
    let symbol: String
    let title: String
    let action: () -> Void
    @State private var hovered = false
    init(_ symbol: String, _ title: String, action: @escaping () -> Void) { self.symbol = symbol; self.title = title; self.action = action }
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(.primary.opacity(hovered ? 0.95 : 0.72))
                .frame(width: 26, height: 26)
                .background(hovered ? DesignTokens.surfaceHover : .clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(.easeOut(duration: 0.12), value: hovered)
        .help(title).accessibilityLabel(title)
    }
}
private struct FloatingBar: ViewModifier {
    func body(content: Content) -> some View {
        content.padding(.horizontal, 12).padding(.vertical, 7)
            .modifier(StudioFloatingSurface(cornerRadius: 13))
    }
}
private struct UnlockOverlay: View {
    let pdf: PDFController
    @State private var password = ""
    @State private var wrong = false
    var body: some View {
        VStack(spacing: 16) {
            ZStack {
                Circle().fill(DesignTokens.accentSoft).frame(width: 56, height: 56)
                Image(systemName: "lock.doc.fill").font(.system(size: 24, weight: .medium)).foregroundStyle(DesignTokens.accentPrimary)
            }
            VStack(spacing: 5) {
                Text("此 PDF 受密码保护").font(.title3.weight(.semibold))
                Text("输入密码以查看和编辑「\(pdf.name)」。").font(.callout).foregroundStyle(.secondary)
            }
            SecureField("输入文档密码", text: $password)
                .textFieldStyle(.roundedBorder).frame(width: 250)
                .onSubmit { submit() }
            if wrong {
                Text("密码不正确，请重试。").font(.caption).foregroundStyle(DesignTokens.deletion)
            }
            Button("解锁文档") { submit() }
                .buttonStyle(.borderedProminent).controlSize(.large).disabled(password.isEmpty)
        }
        .padding(30)
        .modifier(StudioFloatingSurface(cornerRadius: 18))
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

