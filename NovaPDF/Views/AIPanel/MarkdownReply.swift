import SwiftUI

struct ReplyBlock: Identifiable {
    enum Style: Equatable {
        case paragraph, heading(Int), code(String?)
    }

    let id: Int
    let style: Style
    let content: AttributedString
    var marker: String?
    var listDepth = 0
    var quoted = false

    static func parse(_ source: String) -> [Self] {
        guard let markdown = try? AttributedString(markdown: source), !markdown.characters.isEmpty else {
            return source.isEmpty ? [] : [Self(id: 0, style: .paragraph, content: AttributedString(source))]
        }
        var items = Set<Int>()
        return markdown.runs[\.presentationIntent].enumerated().map { index, run in
            let (intent, range) = run
            let components = intent?.components ?? [] // Innermost block first.
            var style = Style.paragraph
            var ordinal: Int?
            var marker: String?
            var depth = 0
            var quoted = false
            for component in components {
                switch component.kind {
                case .header(let level): style = .heading(level)
                case .codeBlock(let language): style = .code(language)
                case .listItem(let number):
                    if depth == 0, items.insert(component.identity).inserted { ordinal = number }
                case .orderedList, .unorderedList:
                    if depth == 0, let ordinal {
                        marker = component.kind == .orderedList ? "\(ordinal)." : "•"
                    }
                    depth += 1
                case .blockQuote: quoted = true
                default: break
                }
            }
            var content = AttributedString(markdown[range])
            content.presentationIntent = nil
            if case .code = style {} else { DocumentCitation.link(&content) }
            return Self(id: index, style: style, content: content, marker: marker, listDepth: depth, quoted: quoted)
        }
    }
}

struct MarkdownReply: View, Equatable {
    let source: String
    var onCite: ((Int, String?) -> Void)? = nil
    var onWorkspaceCite: ((DocumentCitation) -> Void)? = nil

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.source == rhs.source
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(ReplyBlock.parse(source)) { block in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if block.listDepth > 0 {
                        Text(verbatim: block.marker ?? "").monospacedDigit().foregroundStyle(.secondary)
                            .frame(minWidth: 16, alignment: .trailing)
                    }
                    switch block.style {
                    case .code(let language):
                        CodeExcerpt(language: language, code: String(block.content.characters))
                    case .heading(let level):
                        Text(block.content).font(level == 1 ? .title3.bold() : .headline)
                            .accessibilityAddTraits(.isHeader)
                    case .paragraph:
                        Text(block.content).lineSpacing(3)
                    }
                }
                .padding(.leading, CGFloat(max(0, min(block.listDepth - 1, 4))) * 10)
                .padding(.leading, block.quoted ? 9 : 0)
                .overlay(alignment: .leading) {
                    if block.quoted { Capsule().fill(.secondary.opacity(0.3)).frame(width: 2) }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .textSelection(.enabled)
        .environment(\.openURL, OpenURLAction { url in
            if let citation = DocumentCitation(url: url) {
                if let onWorkspaceCite { onWorkspaceCite(citation) }
                else if citation.documentName == nil { onCite?(citation.page, citation.quote) }
                return .handled
            }
            return .systemAction
        })
    }
}

private struct CodeExcerpt: View {
    let language: String?
    let code: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(verbatim: language ?? "代码")
                    .font(.caption.monospaced()).foregroundStyle(.secondary)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc").frame(width: 24, height: 22)
                }
                .buttonStyle(.borderless).accessibilityLabel("复制代码").help("复制代码")
            }.padding(.horizontal, 8)
            Divider()
            ScrollView(.horizontal) {
                // CommonMark terminates each fenced block with a newline; avoid an extra blank row onscreen.
                Text(verbatim: code.hasSuffix("\n") ? String(code.dropLast()) : code)
                    .font(.system(size: 12, design: .monospaced)).lineSpacing(3)
                    .fixedSize().padding(8)
            }
        }
        .background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 7))
        .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(.primary.opacity(0.10)) }
    }
}
