import SwiftUI
import UniformTypeIdentifiers

struct AgentPanel: View {
    @AppStorage("apiProvider") private var providerRaw = LLMProviderKind.deepSeek.rawValue
    @AppStorage("apiModel") private var model = APISettings.models[0]
    @AppStorage("apiVision") private var vision = false
    @Bindable var agent: AgentSession
    @State private var isPinned = true
    @State private var composerHovered = false
    @State private var launchPlaybook: DomainPlaybook?
    private var activeProvider: LLMProviderKind { LLMProviderKind(rawValue: providerRaw) ?? .deepSeek }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(DesignTokens.aiGradient.opacity(0.14))
                        .frame(width: 28, height: 28)
                    Image(systemName: "sparkles")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(DesignTokens.aiGradient)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("文档助手").font(.system(size: 13.5, weight: .semibold))
                    if let linked = agent.pdf.project.activeDocument {
                        Label(linked.displayName + " · 只读", systemImage: "lock")
                            .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Menu {
                        ForEach(activeProvider.models, id: \.self) { candidate in
                            Button {
                                model = candidate
                                vision = activeProvider.defaultVision(for: candidate)
                            } label: {
                                if candidate == model {
                                    Label(candidate, systemImage: "checkmark")
                                } else {
                                    Text(candidate)
                                }
                            }
                        }
                        Divider()
                        Button("更多模型与供应商设置…") {
                            (NSApp.delegate as? ApplicationDelegate)?.showSettings()
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(model).font(.system(size: 10.5, weight: .medium, design: .monospaced)).lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down").font(.system(size: 7.5, weight: .bold))
                        }
                        .foregroundStyle(.secondary)
                    }
                    .menuStyle(.borderlessButton)
                    .disabled(agent.busy)
                    .help(model)
                }
                Spacer(minLength: 0)
                HStack(spacing: 2) {
                    Menu {
                        ForEach(DomainPlaybook.allCases) { playbook in
                            Button { launchPlaybook = playbook } label: {
                                Label(playbook.rawValue, systemImage: playbook.icon)
                            }.disabled(!canRun(playbook))
                        }
                    } label: { Image(systemName: "rectangle.grid.2x2") }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("专业工作流")
                    .accessibilityLabel("专业工作流")
                    .disabled(agent.busy)
                    Menu {
                        Button("新对话") { agent.reset() }
                        if agent.pdf.project.activeDocumentID == nil, !agent.pdf.session.sensitiveEdits {
                            if !agent.storedChats.isEmpty { Divider() }
                            ForEach(agent.storedChats) { chat in
                                Menu(chat.title) {
                                    Button("打开") { agent.openHistory(chat) }
                                    Button("删除此对话", role: .destructive) {
                                        Task { await agent.deleteHistory(chat) }
                                    }
                                }
                            }
                        }
                    } label: { Image(systemName: "clock.arrow.circlepath") }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("历史对话")
                    .accessibilityLabel("历史对话")
                    .disabled(agent.busy)
                    IconButton("square.and.pencil", "新对话") { agent.reset() }
                        .disabled(agent.rows.isEmpty && !agent.busy && agent.notice == nil)
                    IconButton("square.and.arrow.up", "导出对话为 Markdown") { export() }.disabled(agent.rows.isEmpty)
                    IconButton("gearshape", "连接设置") { (NSApp.delegate as? ApplicationDelegate)?.showSettings() }
                    IconButton("sidebar.right", "收起助手") { agent.pdf.togglePanel(assistant: true) }
                }.fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 14).padding(.vertical, 11)
            hairline
            if agent.rows.isEmpty {
                ScrollView {
                    VStack(spacing: 18) {
                        VStack(spacing: 10) {
                            ZStack {
                                Circle().fill(DesignTokens.aiGradient.opacity(0.12)).frame(width: 50, height: 50)
                                Image(systemName: "sparkles")
                                    .font(.system(size: 21, weight: .medium))
                                    .foregroundStyle(DesignTokens.aiGradient)
                            }
                            .accessibilityHidden(true)
                            Text("NovaPDF 智能助手").font(.system(size: 16, weight: .semibold))
                            Text("语义定位证据、带引用总结，或直接协助批注与排版。")
                                .font(.system(size: 12)).foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.top, 20)
                        VStack(spacing: 8) {
                            ForEach(DomainPlaybook.allCases) { playbook in
                                ScenarioCardButton(title: playbook.rawValue, subtitle: playbook.subtitle, icon: playbook.icon,
                                                   disabled: !canRun(playbook)) { launchPlaybook = playbook }
                            }
                        }
                    }
                    .padding(16)
                }
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 18) {
                            ForEach(agent.rows) { row in MessageView(row: row, agent: agent).id(row.id) }
                            Color.clear.frame(height: 1).id("end")
                        }.padding(.horizontal, 14).padding(.vertical, 16)
                    }
                    .id(agent.threadID)
                    .onAppear { proxy.scrollTo("end", anchor: .bottom) }
                    .onChange(of: agent.rows.last?.text) { _, _ in if isPinned { proxy.scrollTo("end", anchor: .bottom) } }
                    .onChange(of: agent.rows.last?.actions.count) { _, _ in if isPinned { proxy.scrollTo("end", anchor: .bottom) } }
                    .contextMenu { Toggle("跟随回复", isOn: $isPinned) }
                }
            }
            if let report = agent.privacyPlaybookReport, agent.pdf.canPerformPrimaryActions,
               report.canExport(in: agent.pdf) {
                HStack(spacing: 8) {
                    Image(systemName: "eye.slash")
                    Text("仅导出已采纳的脱敏标记").font(.caption)
                    Spacer()
                    Button("导出真脱敏副本…") { agent.exportPrivacyCopy() }
                        .buttonStyle(.borderedProminent).controlSize(.small)
                }.padding(.horizontal, 14).padding(.vertical, 8)
            }
            if let request = agent.pendingApproval {
                let tint = request.isDestructive ? DesignTokens.warning : DesignTokens.accentPrimary
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 7) {
                        Image(systemName: request.isDestructive ? "exclamationmark.triangle.fill" : "checkmark.shield.fill")
                            .font(.system(size: 13)).foregroundStyle(tint)
                        Text(request.title).font(.system(size: 13, weight: .semibold))
                    }
                    Text(request.detail).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        Button("取消") { agent.decide(false) }.controlSize(.small)
                        Spacer()
                        if request.isDestructive {
                            Button(request.confirmTitle, role: .destructive) { agent.decide(true) }
                                .buttonStyle(.borderedProminent).tint(DesignTokens.deletion).controlSize(.small)
                        } else {
                            Button(request.confirmTitle) { agent.decide(true) }
                                .buttonStyle(.borderedProminent).controlSize(.small)
                        }
                    }
                }
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).stroke(tint.opacity(0.24), lineWidth: 0.75))
                .padding(.horizontal, 12).padding(.bottom, 8)
            }
            if let notice = agent.notice {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle").font(.caption).foregroundStyle(.secondary)
                    Text(notice).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    Spacer(minLength: 0)
                    if APISettings.isMissingCredentialError(notice) {
                        Button("打开设置…") {
                            (NSApp.delegate as? ApplicationDelegate)?.showSettings()
                        }
                        .buttonStyle(.borderedProminent).controlSize(.mini)
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
            }
            hairline
            VStack(alignment: .leading, spacing: 9) {
                if !agent.pdf.selectedText.isEmpty && !agent.busy {
                    if agent.pdf.presentation.selectedRegion != nil {
                        HStack(spacing: 6) {
                            Image(systemName: "text.quote").font(.caption2).foregroundStyle(DesignTokens.accentPrimary)
                            Text("已关联当前选段（\(agent.pdf.selectedText.count) 字）").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("引用到输入框") {
                                guard let text = agent.pdf.safeSelectionText(agent.pdf.view.currentSelection) else { return }
                                let snippet = String(text.prefix(1500))
                                agent.input = agent.input.isEmpty ? "关于以下选段：\n\(snippet)\n" : agent.input + "\n\(snippet)"
                            }
                            .font(.system(size: 11, weight: .medium)).buttonStyle(.plain)
                            .foregroundStyle(DesignTokens.accentPrimary)
                        }
                        .padding(.horizontal, 9).padding(.vertical, 5)
                        .background(DesignTokens.accentPrimary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(DesignTokens.accentPrimary.opacity(0.14), lineWidth: 0.5))
                    } else {
                        HStack(spacing: 6) {
                            Image(systemName: "text.quote").font(.caption2).foregroundStyle(DesignTokens.accentPrimary)
                            Text("已选 \(agent.pdf.selectedText.count) 字").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            ForEach(["解释", "翻译", "总结"], id: \.self) { action in
                                Button(action) {
                                    guard let text = agent.pdf.safeSelectionText(agent.pdf.view.currentSelection) else { return }
                                    agent.send("请\(action)以下选段：\n" + String(text.prefix(1500)))
                                }
                                .font(.system(size: 11, weight: .medium)).buttonStyle(.plain)
                                .foregroundStyle(DesignTokens.accentPrimary)
                                .padding(.horizontal, 7).padding(.vertical, 3)
                                .background(DesignTokens.accentSoft, in: Capsule())
                            }
                        }
                        .padding(.horizontal, 9).padding(.vertical, 6)
                        .background(DesignTokens.accentPrimary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(DesignTokens.accentPrimary.opacity(0.14), lineWidth: 0.5))
                    }
                }
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(["总结全文", "高亮核心数据", "逐页批注审阅"], id: \.self) { prompt in
                            QuickPromptChip(title: prompt) { agent.send(prompt) }
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    .padding(1) // Leave room for the chip strokes at the scroll edges.
                }.scrollIndicators(.hidden).disabled(agent.busy)
                VStack(alignment: .leading, spacing: 8) {
                    WorkspaceComposer(agent: agent).id(agent.transcriptScope)
                    HStack(spacing: 8) {
                        HStack(spacing: 2) {
                            ForEach([false, true], id: \.self) { deep in
                                Button(deep ? "深度思考" : "快速") { agent.deep = deep }
                                    .buttonStyle(SurfaceButton(active: agent.deep == deep))
                            }
                        }
                        .padding(2)
                        .background(DesignTokens.surfaceSubtle, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .disabled(agent.busy)
                        Spacer()
                        if agent.busy {
                            Button { agent.stop() } label: {
                                Image(systemName: "stop.circle.fill")
                                    .font(.system(size: 24))
                                    .foregroundStyle(DesignTokens.deletion)
                            }
                            .buttonStyle(.plain).help("停止生成")
                        } else {
                            let ready = !agent.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            Button { agent.sendComposer() } label: {
                                Image(systemName: "arrow.up.circle.fill")
                                    .font(.system(size: 25))
                                    .foregroundStyle(ready ? DesignTokens.accentPrimary : Color.secondary.opacity(0.35))
                            }
                            .buttonStyle(.plain).help("发送（回车）").disabled(!ready)
                        }
                    }
                }
                .padding(11)
                .background(.background, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(composerHovered ? DesignTokens.accentBorder : DesignTokens.borderStrong, lineWidth: 0.9)
                )
                .shadow(color: .black.opacity(0.04), radius: 4, y: 1)
                .onHover { composerHovered = $0 }
            }
            .padding(14)
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial)
        .sheet(item: $launchPlaybook) { choice in
            PlaybookLaunchPane(choice: choice, usesWorkspace: !agent.pdf.project.documents.isEmpty) { request in
                agent.startPlaybook(request)
            }
        }
        .onChange(of: agent.threadID) { _, _ in
            isPinned = true
            launchPlaybook = nil
        }
        .task(id: agent.pdf.project.activeDocumentID) { await agent.refreshHistory() }
        .onReceive(NotificationCenter.default.publisher(for: .workspaceCacheCleared)) { _ in
            Task { await agent.refreshHistory() }
        }
    }
    private func canRun(_ playbook: DomainPlaybook) -> Bool {
        guard !agent.busy, !agent.pdf.sessionClosed else { return false }
        switch playbook {
        case .contract, .privacy: return agent.pdf.canPerformPrimaryActions && !agent.pdf.isLocked
        case .academic, .finance: return !agent.pdf.isLocked || agent.pdf.project.activeDocumentID != nil
        }
    }

    private func export() {
        let scope = agent.transcriptScope
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.init(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = "NovaPDF 对话.md"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard agent.transcriptScope == scope, !agent.pdf.sessionClosed else { return }
        do { try agent.markdownTranscript().write(to: url, atomically: true, encoding: .utf8) }
        catch { agent.notice = error.localizedDescription }
    }

    private var hairline: some View { Rectangle().fill(DesignTokens.dividerHairline).frame(height: 1) }
}

private struct PlaybookLaunchPane: View {
    let choice: DomainPlaybook
    let usesWorkspace: Bool
    let onStart: (DomainPlaybookRequest) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var stance = ContractStance.neutral
    @State private var pageRange = ""
    @State private var compareProject = true
    @State private var useModel = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(choice.rawValue, systemImage: choice.icon).font(.title3.weight(.semibold))
            Text(choice.subtitle).font(.callout).foregroundStyle(.secondary)
            if choice == .contract {
                Picker("审阅立场", selection: $stance) {
                    ForEach(ContractStance.allCases) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
            }
            if choice == .finance || choice == .contract || choice == .privacy {
                let placeholder = choice == .privacy ? "页码（如 3 或 3-8；留空为全文）" : "页码范围（如 1-5, 8；留空为全文）"
                TextField(placeholder, text: $pageRange).textFieldStyle(.roundedBorder)
            }
            if choice == .academic, usesWorkspace {
                Toggle("包括项目中的关联 PDF", isOn: $compareProject)
            }
            if choice != .finance {
                Toggle(choice == .privacy ? "用已配置模型复核字段类型（不发送原文）" : "使用已配置模型分析选取后的证据",
                       isOn: $useModel)
                Text(choice == .privacy
                     ? "模型仅收到随机编号、风险类型和结构上下文。脱敏必须逐条采纳，导出为独立副本。"
                     : "无模型配置时会显示本地证据。模型结果须由你核对。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("运行工作流") {
                    dismiss()
                    onStart(.init(kind: choice, stance: stance, pageRange: pageRange,
                                  compareProject: compareProject && usesWorkspace, useModel: useModel && choice != .finance))
                }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            }
        }.padding(22).frame(width: 385)
    }
}

private struct ScenarioCardButton: View {
    let title: String
    let subtitle: String
    let icon: String
    let disabled: Bool
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 11) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(DesignTokens.accentSoft)
                        .frame(width: 32, height: 32)
                    Image(systemName: icon)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(DesignTokens.accentPrimary)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(.primary)
                    Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(hovered ? DesignTokens.accentPrimary : Color.secondary.opacity(0.45))
            }
            .padding(.horizontal, 11).padding(.vertical, 10)
            .background(hovered ? DesignTokens.surfaceHover : DesignTokens.surfaceSubtle,
                        in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(hovered ? DesignTokens.accentBorder : DesignTokens.borderSubtle, lineWidth: 0.75)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1)
        .onHover { hovered = $0 }
        .animation(.easeOut(duration: 0.12), value: hovered)
    }
}

private struct QuickPromptChip: View {
    let title: String
    let action: () -> Void
    @State private var hovered = false
    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(hovered ? DesignTokens.accentPrimary : .secondary)
                .padding(.horizontal, 8).padding(.vertical, 4.5)
                .background(hovered ? DesignTokens.accentSoft : DesignTokens.surfaceSubtle, in: Capsule())
                .overlay(Capsule().stroke(hovered ? DesignTokens.accentBorder : DesignTokens.borderSubtle, lineWidth: 0.75))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(.easeOut(duration: 0.12), value: hovered)
    }
}

private struct MessageView: View {
    let row: MessageRow
    let agent: AgentSession
    @State private var expanded = false
    @State private var hovered = false
    @State private var copied = false

    var body: some View {
        if row.isUser {
            HStack {
                Spacer(minLength: 28)
                Text(verbatim: row.text)
                    .font(.system(size: 13))
                    .textSelection(.enabled)
                    .lineSpacing(3)
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .background(DesignTokens.accentSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(DesignTokens.accentBorder.opacity(0.75), lineWidth: 0.75))
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    ZStack {
                        Circle().fill(DesignTokens.aiGradient.opacity(0.14)).frame(width: 18, height: 18)
                        Image(systemName: "sparkles").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(DesignTokens.aiGradient)
                    }
                    Text("文档助手").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(DesignTokens.accentPrimary)
                    Spacer()
                    if !row.text.isEmpty {
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(row.text, forType: .string)
                            copied = true
                            Task {
                                try? await Task.sleep(for: .seconds(1.4))
                                copied = false
                            }
                        } label: {
                            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(copied ? DesignTokens.addition : .secondary)
                                .frame(width: 22, height: 22)
                        }
                        .buttonStyle(.plain)
                        .opacity(hovered || copied ? 1 : 0)
                        .help("复制回复")
                    }
                }
                if !row.thinking.isEmpty {
                    DisclosureGroup(isExpanded: $expanded) {
                        Text(verbatim: row.thinking)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineSpacing(2.5)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 4)
                    } label: {
                        Label("思考过程", systemImage: "brain.head.profile")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .background(DesignTokens.surfaceSubtle, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(DesignTokens.borderSubtle, lineWidth: 0.5))
                }
                if !row.text.isEmpty {
                    MarkdownReply(source: row.text, onWorkspaceCite: { citation in
                        agent.pdf.revealWorkspaceCitation(.init(page: citation.page, quote: citation.quote,
                                                               documentName: citation.documentName ?? row.sourceName))
                    }).equatable()
                }
                if !row.actions.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(row.actions) { action in
                            Button { action.reveal(in: agent.pdf) } label: {
                                Label(action.title, systemImage: "arrow.up.right")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .lineLimit(2)
                                    .padding(.vertical, 4.5).padding(.horizontal, 9)
                                    .background(DesignTokens.accentSoft, in: Capsule())
                                    .overlay(Capsule().stroke(DesignTokens.accentBorder.opacity(0.6), lineWidth: 0.5))
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(DesignTokens.accentPrimary)
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .onHover { hovered = $0 }
        }
    }
}

