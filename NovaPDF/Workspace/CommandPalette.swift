import SwiftUI

struct CommandPalette: View {
    let pdf: PDFController
    @State private var query = ""
    @State private var index = 0
    @FocusState private var focused: Bool
    var body: some View {
        let items = CommandCatalog.matches(query, pdf: pdf)
        VStack(alignment: .leading, spacing: 0) {
            HStack { Image(systemName: "command"); TextField("搜索命令或输入页码", text: $query)
                .textFieldStyle(.plain).focused($focused).onSubmit { if items.indices.contains(index) { run(items[index]) } } }
                .padding(.horizontal, 12).frame(height: 40)
            Divider()
            ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                Button { run(item) } label: {
                    HStack { Text(item.title); Spacer(); Text(item.reason ?? item.shortcut).font(DesignTokens.metric).foregroundStyle(.secondary) }
                        .padding(.horizontal, 12).frame(height: 32).contentShape(Rectangle())
                        .background(i == index ? DesignTokens.accentPrimary.opacity(0.12) : .clear)
                }.buttonStyle(.plain).disabled(item.reason != nil)
            }
            if items.isEmpty { Text("没有匹配的命令").foregroundStyle(.secondary).padding(12) }
        }.padding(4).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .shadow(color: .black.opacity(0.18), radius: 16, y: 4)
            .onChange(of: query) { index = 0 }.onAppear { focused = true }
            .onKeyPress(.upArrow) { index = max(0, index-1); return .handled }
            .onKeyPress(.downArrow) { index = min(max(0, items.count-1), index+1); return .handled }
            .onExitCommand { pdf.presentation.palette = false; pdf.focusCanvas() }
    }
    private func run(_ item: WorkspaceCommand) {
        guard item.reason == nil else { return }
        pdf.presentation.palette = false; pdf.focusCanvas(); item.action()
    }
}
