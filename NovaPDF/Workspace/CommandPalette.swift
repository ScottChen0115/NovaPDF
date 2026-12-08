import SwiftUI

struct CommandPalette: View {
    let pdf: PDFController
    @State private var query = ""
    @State private var index = 0
    @FocusState private var focused: Bool
    var body: some View {
        let items = CommandCatalog.matches(query, pdf: pdf)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").font(.system(size: 14, weight: .medium)).foregroundStyle(.secondary)
                TextField("搜索命令或输入页码…", text: $query)
                    .font(.system(size: 14.5))
                    .textFieldStyle(.plain).focused($focused)
                    .onSubmit { if items.indices.contains(index) { run(items[index]) } }
                StudioKeycap(text: "ESC")
            }
            .padding(.horizontal, 14).frame(height: 46)
            Rectangle().fill(DesignTokens.dividerHairline).frame(height: 1)
            VStack(spacing: 2) {
                ForEach(Array(items.enumerated()), id: \.element.id) { i, item in
                    Button { run(item) } label: {
                        HStack {
                            Text(item.title)
                                .font(.system(size: 13, weight: i == index ? .medium : .regular))
                                .foregroundStyle(item.reason != nil ? .secondary : (i == index ? DesignTokens.accentPrimary : .primary))
                            Spacer()
                            if let reason = item.reason {
                                Text(reason).font(.caption).foregroundStyle(.secondary)
                            } else if !item.shortcut.isEmpty {
                                StudioKeycap(text: item.shortcut)
                            }
                        }
                        .padding(.horizontal, 10).frame(height: 34).contentShape(Rectangle())
                        .background(i == index ? DesignTokens.accentSoft : .clear,
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }.buttonStyle(.plain).disabled(item.reason != nil)
                }
                if items.isEmpty {
                    Text("没有匹配的命令").font(.callout).foregroundStyle(.secondary).padding(16)
                }
            }
            .padding(6)
        }
        .modifier(StudioFloatingSurface(cornerRadius: 15))
        .onChange(of: query) { index = 0 }.onAppear { focused = true }
        .onKeyPress(.upArrow) { index = max(0, index - 1); return .handled }
        .onKeyPress(.downArrow) { index = min(max(0, items.count - 1), index + 1); return .handled }
        .onExitCommand { pdf.presentation.palette = false; pdf.focusCanvas() }
    }
    private func run(_ item: WorkspaceCommand) {
        guard item.reason == nil else { return }
        pdf.presentation.palette = false; pdf.focusCanvas(); item.action()
    }
}
