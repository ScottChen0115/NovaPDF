import SwiftUI
import UniformTypeIdentifiers

struct AgentPanel: View {
    @AppStorage("apiProvider") private var providerRaw = LLMProviderKind.deepSeek.rawValue
    @AppStorage("apiModel") private var model = APISettings.models[0]
    @AppStorage("apiVision") private var vision = false
    @Bindable var agent: AgentSession
    @State private var isPinned = true
    @FocusState private var composing: Bool
    private var activeProvider: LLMProviderKind { LLMProviderKind(rawValue: providerRaw) ?? .deepSeek }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "sparkles").foregroundStyle(.indigo).font(.system(size: 15, weight: .medium))
                VStack(alignment: .leading, spacing: 2) {
                    Text("文档助手").font(.headline)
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
                            Text(model).font(DesignTokens.metric).lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .semibold))
                        }.foregroundStyle(.secondary)
                    }
                    .menuStyle(.borderlessButton).fixedSize()
                    .disabled(agent.busy)
                }
                Spacer()
                IconButton("square.and.pencil", "新对话") { agent.reset() }
                    .disabled(agent.rows.isEmpty && !agent.busy && agent.notice == nil)
                IconButton("square.and.arrow.up", "导出对话为 Markdown") { export() }.disabled(agent.rows.isEmpty)
                IconButton("gearshape", "连接设置") { (NSApp.delegate as? ApplicationDelegate)?.showSettings() }
                IconButton("sidebar.right", "收起助手") { agent.pdf.togglePanel(assistant: true) }
            }.padding(16)
            hairline
            if agent.rows.isEmpty {
                Spacer()
                VStack(spacing: 12) {
                    Image(systemName: "doc.text.magnifyingglass").font(.system(size: 28, weight: .light))
                        .foregroundStyle(.indigo).accessibilityHidden(true)
                    Text("文档助手").font(.system(size: 20, weight: .semibold))
                    ForEach(scenarios, id: \.title) { scenario in
                        Button(action: scenario.action) {
                            Label(scenario.title, systemImage: scenario.icon)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }.buttonStyle(.bordered).disabled(agent.busy || agent.pdf.isLocked)
                    }
                }.frame(maxWidth:.infinity).multilineTextAlignment(.center).padding(24)
                Spacer()
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 24) {
                            ForEach(agent.rows) { row in MessageView(row: row, agent: agent).id(row.id) }
                            Color.clear.frame(height: 1).id("end")
                        }.padding(16)
                    }.onChange(of: agent.rows.last?.text) { _, _ in if isPinned { proxy.scrollTo("end", anchor: .bottom) } }
                    .onChange(of: agent.rows.last?.actions.count) { _, _ in if isPinned { proxy.scrollTo("end", anchor: .bottom) } }
                    .contextMenu { Toggle("跟随回复", isOn: $isPinned) }
                }
            }
            if let request = agent.pendingApproval {
                VStack(alignment: .leading, spacing: 8) {
                    Text(request.title).font(.headline)
                    Text(request.detail).font(.caption.monospaced())
                    HStack {
                        Button("取消") { agent.decide(false) }
                        if request.isDestructive {
                            Button(request.confirmTitle, role: .destructive) { agent.decide(true) }
                        } else {
                            Button(request.confirmTitle) { agent.decide(true) }.buttonStyle(.borderedProminent)
                        }
                    }
                }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .background((request.isDestructive ? Color.orange : Color.indigo).opacity(0.1), in: RoundedRectangle(cornerRadius: 10)).padding(12)
            }
            if let notice = agent.notice { Text(notice).font(.callout).foregroundStyle(.secondary).textSelection(.enabled).padding(12) }
            hairline
            VStack(alignment: .leading, spacing: 10) {
                if !agent.pdf.selectedText.isEmpty && !agent.busy {
                    HStack(spacing: 6) {
                        Image(systemName: "text.quote").font(.caption2).foregroundStyle(.indigo)
                        Text("已选 \(agent.pdf.selectedText.count) 字").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        ForEach(["解释", "翻译", "总结"], id: \.self) { action in
                            Button(action) {
                                agent.send("请\(action)以下选段：\n" + String(agent.pdf.selectedText.prefix(1500)))
                            }
                            .font(.system(size: 11, weight: .medium)).buttonStyle(.plain)
                            .foregroundStyle(.indigo)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.indigo.opacity(0.09), in: RoundedRectangle(cornerRadius: 5))
                        }
                    }
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(.indigo.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))
                }
                HStack(spacing: 5) {
                    ForEach(["总结全文", "高亮核心数据", "逐页批注审阅"], id: \.self) { prompt in
                        Button(prompt) { agent.send(prompt) }.font(.system(size: 11)).buttonStyle(.plain).padding(.horizontal,6).padding(.vertical,4).overlay(RoundedRectangle(cornerRadius:6).stroke(.primary.opacity(0.14)))
                    }
                }.disabled(agent.busy)
                VStack(alignment: .leading, spacing: 10) {
                    AssistantComposer(text: $agent.input) { agent.send(agent.input) }
                        .overlay(alignment: .topLeading) {
                            if agent.input.isEmpty {
                                Text("询问这份文档…").foregroundStyle(.secondary).font(DesignTokens.body)
                                    .padding(.top, 4).padding(.leading, 6).allowsHitTesting(false)
                            }
                        }
                    HStack {
                        HStack(spacing:0) {
                            ForEach([false,true],id:\.self) { deep in
                                Button(deep ? "深度思考" : "快速") { agent.deep=deep }
                                    .buttonStyle(SurfaceButton(active:agent.deep == deep))
                            }
                        }.disabled(agent.busy)
                        Spacer()
                        if agent.busy {
                            IconButton("stop.circle.fill", "停止") { agent.stop() }
                        } else {
                            Button { agent.send(agent.input) } label: {
                                Image(systemName: "arrow.up.circle.fill").font(.system(size: 25)).foregroundStyle(.indigo)
                            }.buttonStyle(.plain).help("发送（回车）").disabled(agent.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                }.padding(12).background(.background, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.12)))
            }.padding(16)
        }.background(.regularMaterial)
    }
    private var scenarios: [(title: String, icon: String, action: () -> Void)] {
        let pdf = agent.pdf
        let reading: (String, String, () -> Void)
        if pdf.hasTextLayer {
            reading = ("按章节提炼要点", "list.bullet.rectangle", {
                agent.send(pdf.outline.isEmpty ? "按页码范围提炼文档要点，注明已覆盖范围和引用。" : "按目录章节提炼要点，注明已覆盖范围和引用。")
            })
        } else {
            reading = ("批量 OCR 并生成摘要", "text.viewfinder", {
                pdf.startBatchOCR(Array(0..<pdf.count).map { $0 + 1 }) { _ in
                    agent.send("用新生成的文字层总结文档，注明已覆盖范围和页码引用。")
                }
            })
        }
        return [
            reading,
            ("定位文档证据", "magnifyingglass", { agent.input = "请定位支持以下问题的原文并标注引用：" }),
            ("智能排查敏感信息", pdf.pendingRedactionCount > 0 ? "eye.slash.fill" : "eye.slash",
             { agent.send("请先排查文档中可能存在的敏感信息，报告类型和页码，不要输出完整敏感值。") })
        ]
    }

    private func export() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.init(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = "NovaPDF 对话.md"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try agent.markdownTranscript().write(to: url, atomically: true, encoding: .utf8) }
        catch { agent.notice = error.localizedDescription }
    }

    private var hairline: some View { Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1) }
}
private struct MessageView: View {
    let row: MessageRow
    let agent: AgentSession
    @State private var expanded = false
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(row.isUser ? "你" : "文档助手", systemImage: row.isUser ? "person.crop.circle" : "sparkles")
                .font(.caption.weight(.semibold)).foregroundStyle(row.isUser ? Color.secondary : .indigo)
            if !row.thinking.isEmpty {
                DisclosureGroup("思考过程", isExpanded: $expanded) {
                    Text(verbatim: row.thinking).font(.caption).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }.font(.caption).foregroundStyle(.secondary)
            }
            if !row.text.isEmpty {
                if row.isUser {
                    Text(verbatim: row.text).textSelection(.enabled).lineSpacing(3)
                } else {
                    MarkdownReply(source: row.text, onCite: agent.pdf.revealCitation).equatable()
                }
            }
            ForEach(row.actions) { action in
                Button { action.reveal(in: agent.pdf) } label: {
                    Label(action.title, systemImage: "arrow.up.right").font(.caption.weight(.medium)).lineLimit(2)
                        .padding(.vertical, 4).padding(.horizontal, 8).background(.indigo.opacity(0.09), in: Capsule())
                }.buttonStyle(.plain).foregroundStyle(.indigo)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

