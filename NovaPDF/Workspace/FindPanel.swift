import PDFKit
import SwiftUI

struct SearchOptions: Equatable, Sendable {
    var caseSensitive = false, wholeWord = false, regex = false
    func expression(_ query: String) throws -> NSRegularExpression {
        var pattern = regex ? query : NSRegularExpression.escapedPattern(for: query)
        if wholeWord { pattern = "(?<![\\p{L}\\p{N}_])(?:" + pattern + ")(?![\\p{L}\\p{N}_])" }
        return try NSRegularExpression(pattern: pattern, options: caseSensitive ? [.anchorsMatchLines] : [.caseInsensitive, .anchorsMatchLines])
    }
}
struct FindPanel: View {
    @Bindable var pdf: PDFController
    @FocusState private var focused: Bool
    @State private var expanded = false
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                TextField("查找文档", text: $pdf.query).textFieldStyle(.plain).focused($focused).onSubmit { pdf.nextMatch(1) }
                Text(pdf.matches.isEmpty ? "0 / 0" : "\(pdf.matchIndex + 1) / \(pdf.matches.count)").font(DesignTokens.metric)
                IconButton("chevron.up", "上一个 ⇧⌘G") { pdf.nextMatch(-1) }
                IconButton("chevron.down", "下一个 ⌘G") { pdf.nextMatch(1) }
                IconButton("xmark", "关闭") { pdf.closeFind() }
            }
            HStack {
                Toggle("Aa", isOn: $pdf.searchOptions.caseSensitive).help("区分大小写")
                Toggle("整词", isOn: $pdf.searchOptions.wholeWord)
                Toggle(".*", isOn: $pdf.searchOptions.regex).help("正则表达式")
                Spacer()
                if !pdf.matches.isEmpty, pdf.document.allowsCommenting {
                    Button("标记脱敏") {
                        pdf.attempt { _ = try pdf.markRedactions(matching: pdf.query, options: pdf.searchOptions) }
                    }.help("将所有匹配结果标记为待真脱敏区域")
                }
                Button(expanded ? "收起结果" : "查看结果") { expanded.toggle() }
            }.toggleStyle(.button).controlSize(.small)
            if let error = pdf.searchMessage { Text(error).font(.caption).foregroundStyle(.secondary) }
            if expanded {
                ScrollView {
                    LazyVStack(alignment: .leading) {
                        ForEach(pdf.matches.indices, id: \.self) { i in
                            if let page = pdf.matches[i].pages.first {
                                Button { pdf.revealMatch(i) } label: {
                                    HStack { Text("P.\(pdf.number(of: page) ?? 1)").font(DesignTokens.metric)
                                        Text(pdf.context(of: pdf.matches[i], on: page)).lineLimit(2) }
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                }.frame(maxHeight: 180)
            }
        }.padding(12).frame(maxWidth: 360).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .shadow(radius: 5).onAppear { focused = true; pdf.focusSearch = { focused = true } }
            .onDisappear {
                pdf.focusSearch = nil
                if !pdf.showSearch { pdf.focusCanvas() }
            }
            .onExitCommand { pdf.closeFind() }
    }
}
