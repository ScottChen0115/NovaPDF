import PDFKit
import SwiftUI

struct SearchOptions: Equatable, Sendable {
    var caseSensitive = false, wholeWord = false, regex = false
    func expression(_ query: String) throws -> NSRegularExpression {
        var pattern = regex ? query : Self.literalPattern(query)
        if wholeWord {
            let word = regex ? #"[\p{L}\p{N}_]"# : #"[\p{L}\p{N}\u2F00-\u2FD5_]"#
            pattern = "(?<!" + word + ")(?:" + pattern + ")(?!" + word + ")"
        }
        return try NSRegularExpression(pattern: pattern, options: caseSensitive ? [.anchorsMatchLines] : [.caseInsensitive, .anchorsMatchLines])
    }

    // Some PDFKit versions decode the same visible Chinese glyph as a Kangxi
    // radical (e.g. U+2F42 rather than U+6587). Expand literal search atoms,
    // never the page text: returned ranges remain original PDFKit UTF-16 offsets.
    // Only these single-scalar equivalences are allowed; regex syntax, ligatures,
    // account numbers, mathematical symbols and other compatibility pairs stay literal.
    private static let radicalAtoms: [Unicode.Scalar: String] = {
        var groups = [Unicode.Scalar: [Unicode.Scalar]]()
        for code in UInt32(0x2F00)...UInt32(0x2FD5) {
            guard let radical = Unicode.Scalar(code) else { continue }
            let units = String(radical).precomposedStringWithCompatibilityMapping.unicodeScalars
            guard units.count == 1, let ideograph = units.first, ideograph != radical else { continue }
            groups[ideograph, default: []].append(radical)
        }
        var atoms = [Unicode.Scalar: String]()
        for (ideograph, radicals) in groups {
            let members = [ideograph] + radicals
            let atom = "[" + members.map { String($0) }.joined() + "]"
            for member in members { atoms[member] = atom }
        }
        for (a, b): (Unicode.Scalar, Unicode.Scalar) in [
            ("\u{3001}", "\u{FF64}"), ("\u{3002}", "\u{FF61}"),
            ("\u{300C}", "\u{FF62}"), ("\u{300D}", "\u{FF63}")
        ] {
            let atom = "[\(a)\(b)]"
            atoms[a] = atom
            atoms[b] = atom
        }
        return atoms
    }()

    private static func literalPattern(_ query: String) -> String {
        guard query.unicodeScalars.contains(where: {
            (0x2F00...0x9FFF).contains($0.value) || (0xFF61...0xFF64).contains($0.value)
        }) else {
            return NSRegularExpression.escapedPattern(for: query)
        }
        var result = "", literal = ""
        for scalar in query.unicodeScalars {
            if let equivalent = radicalAtoms[scalar] {
                if !literal.isEmpty { result += NSRegularExpression.escapedPattern(for: literal); literal = "" }
                result += equivalent
            } else { literal.unicodeScalars.append(scalar) }
        }
        return result + NSRegularExpression.escapedPattern(for: literal)
    }
}
struct FindPanel: View {
    @Bindable var pdf: PDFController
    @FocusState private var focused: Bool
    @State private var expanded = false
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").font(.system(size: 12.5)).foregroundStyle(.secondary)
                    TextField("查找文档…", text: $pdf.query)
                        .font(.system(size: 13))
                        .textFieldStyle(.plain).focused($focused)
                        .onSubmit { pdf.nextMatch(1) }
                    Text(pdf.matches.isEmpty ? "0 / 0" : "\(pdf.matchIndex + 1) / \(pdf.matches.count)")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced)).monospacedDigit()
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(DesignTokens.surfaceSubtle, in: Capsule())
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(.background.opacity(0.75), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(DesignTokens.borderSubtle, lineWidth: 0.75))
                IconButton("chevron.up", "上一个 ⇧⌘G") { pdf.nextMatch(-1) }
                IconButton("chevron.down", "下一个 ⌘G") { pdf.nextMatch(1) }
                IconButton("xmark", "关闭") { pdf.closeFind() }
            }
            HStack(spacing: 6) {
                Toggle("Aa", isOn: $pdf.searchOptions.caseSensitive).help("区分大小写")
                Toggle("整词", isOn: $pdf.searchOptions.wholeWord)
                Toggle(".*", isOn: $pdf.searchOptions.regex).help("正则表达式")
                Spacer()
                if !pdf.matches.isEmpty, pdf.canPerformPrimaryActions, pdf.document.allowsCommenting {
                    Button("标记脱敏") {
                        pdf.attempt { _ = try pdf.markRedactions(matching: pdf.query, options: pdf.searchOptions) }
                    }.help("将所有匹配结果标记为待真脱敏区域")
                }
                Button(expanded ? "收起结果" : "查看结果") { expanded.toggle() }
            }.toggleStyle(.button).controlSize(.small)
            if let error = pdf.searchMessage { Text(error).font(.caption).foregroundStyle(.secondary) }
            if expanded {
                Rectangle().fill(DesignTokens.dividerHairline).frame(height: 1)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(pdf.matches.indices, id: \.self) { i in
                            if let page = pdf.matches[i].pages.first {
                                Button { pdf.revealMatch(i) } label: {
                                    HStack(alignment: .top, spacing: 8) {
                                        Text("P.\(pdf.displayPageNumber(of: page))")
                                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(DesignTokens.accentPrimary)
                                            .padding(.horizontal, 5).padding(.vertical, 1.5)
                                            .background(DesignTokens.accentSoft, in: Capsule())
                                        Text(pdf.context(of: pdf.matches[i], on: page))
                                            .font(.system(size: 12)).foregroundStyle(.primary.opacity(0.88)).lineLimit(2)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 6).padding(.vertical, 5)
                                    .background(i == pdf.matchIndex ? DesignTokens.accentSoft : .clear,
                                                in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                }.frame(maxHeight: 190)
            }
        }
        .padding(12).frame(maxWidth: 376)
        .modifier(StudioFloatingSurface(cornerRadius: 14))
        .onAppear { focused = true; pdf.focusSearch = { focused = true } }
        .onDisappear {
            pdf.focusSearch = nil
            if !pdf.showSearch { pdf.focusCanvas() }
        }
        .onExitCommand { pdf.closeFind() }
    }
}
