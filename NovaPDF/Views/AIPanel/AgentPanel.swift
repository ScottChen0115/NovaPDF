import SwiftUI

struct AgentPanel: View {
    @AppStorage("apiModel") private var model = APISettings.models[0]
    @Bindable var agent: AgentSession
    @State private var isPinned = true
    @FocusState private var composing: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "sparkles").foregroundStyle(.indigo).font(.system(size: 15, weight: .medium))
                VStack(alignment: .leading, spacing: 2) { Text("文档助手").font(.headline); Text(model).font(DesignTokens.metric).foregroundStyle(.secondary) }
                Spacer()
                IconButton("square.and.pencil", "新对话") { agent.reset() }
                    .disabled(agent.rows.isEmpty && !agent.busy && agent.notice == nil)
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
                    Text("查找段落、修改文字，或一起审阅这份文档。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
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
            if let numbers = agent.pendingDelete {
                VStack(alignment: .leading, spacing: 8) {
                    Text("删除所选的 \(numbers.count) 页？").font(.headline)
                    Text("第 " + numbers.map(String.init).joined(separator: "、") + " 页").font(.caption.monospaced())
                    HStack { Button("取消") { agent.decide(false) }; Button("确认", role: .destructive) { agent.decide(true) } }
                }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10)).padding(12)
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
                    MarkdownReply(source: row.text).equatable()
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

