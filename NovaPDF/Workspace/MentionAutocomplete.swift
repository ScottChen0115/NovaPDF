import PDFKit
import SwiftUI

struct MentionDraft: Equatable, Sendable {
    let query: String
    let range: NSRange

    /// NSTextView selection offsets are UTF-16. Do not mistake an @ inside an
    /// email address or a selection spanning lines for a reference invocation.
    static func parse(_ text: String, at caret: NSRange) -> Self? {
        let input = text as NSString
        guard caret.length == 0, caret.location >= 0, caret.location <= input.length else { return nil }
        let prefix = input.substring(to: caret.location) as NSString
        let marker = prefix.range(of: "@", options: .backwards)
        guard marker.location != NSNotFound else { return nil }
        if marker.location > 0 {
            let before = prefix.substring(to: marker.location)
            guard let previous = before.last, previous.isWhitespace || "([{（【「：《，、".contains(previous) else { return nil }
        }
        let range = NSRange(location: marker.location, length: caret.location - marker.location)
        let query = prefix.substring(from: NSMaxRange(marker))
        guard query.count <= 100, !query.contains(where: \.isNewline) else { return nil }
        return .init(query: query, range: range)
    }

    func removing(from text: String) -> String {
        let string = text as NSString
        guard NSMaxRange(range) <= string.length, string.substring(with: range) == "@" + query else { return text }
        return string.replacingCharacters(in: range, with: "")
    }
}

struct MentionPlacement: Equatable, Sendable {
    let x: CGFloat
    let y: CGFloat
}

struct ComposerInsertion: Equatable {
    let id = UUID()
    let caret: Int
}

@MainActor enum MentionSuggestions {
    static func candidates(pdf: PDFController, query: String, localTableCount: Int) -> [WorkspaceMention] {
        let labels = WorkspaceSourceLabels(pdf: pdf)
        let activeID = pdf.project.activeDocumentID
        guard let current = labels.label(for: activeID) else { return [] }
        let page = activeID == nil ? pdf.pageNumber : pdf.project.activePageNumber
        let normalized = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var items = labels.items.map { WorkspaceMention(documentID: $0.id, scope: .document, title: $0.name) }
        if current.pageCount > 0, (1...current.pageCount).contains(page) {
            items.append(.init(documentID: activeID, scope: .pages(page...page), title: "当前页 p\(page)"))
        }
        items.append(.init(documentID: activeID, scope: .annotations, title: "全部批注"))
        items.append(.init(documentID: activeID, scope: .tables, title: "全书表格"))
        for index in 0..<localTableCount {
            items.append(.init(documentID: activeID, scope: .table(page: page, number: index + 1),
                               title: "表\(index + 1)（第\(page)页）"))
        }
        if activeID == nil {
            var titles = [(String, Int)]()
            func flatten(_ entries: [OutlineEntry], depth: Int) {
                guard depth < 16 else { return }
                for entry in entries {
                    if let target = entry.page, let number = pdf.number(of: target) { titles.append((entry.title, number)) }
                    if let children = entry.children { flatten(children, depth: depth + 1) }
                    if titles.count >= 500 { return }
                }
            }
            flatten(pdf.outline, depth: 0)
            for (index, item) in titles.enumerated() {
                let end = titles.dropFirst(index + 1).first { $0.1 > item.1 }.map { $0.1 - 1 } ?? current.pageCount
                guard end >= item.1 else { continue }
                items.append(.init(documentID: nil, scope: .section(item.0, item.1...end), title: item.0))
            }
        }
        if let range = pageRange(normalized, limit: current.pageCount) {
            let title = range.lowerBound == range.upperBound ? "p\(range.lowerBound)" : "p\(range.lowerBound)-\(range.upperBound)"
            items.insert(.init(documentID: activeID, scope: .pages(range), title: title), at: 0)
        }
        if let table = explicitTable(normalized, currentPage: page, pageCount: current.pageCount) {
            items.insert(.init(documentID: activeID, scope: .table(page: table.0, number: table.1),
                               title: "表\(table.1)（第\(table.0)页）"), at: 0)
        }
        var seen = Set<WorkspaceMention.Scope>()
        let filtered = items.filter {
            let compact = $0.title.lowercased().filter { !$0.isWhitespace }
            return normalized.isEmpty || compact.contains(normalized.filter { !$0.isWhitespace })
                || $0.title.lowercased().contains(normalized)
                || ($0.scope == .tables && ["表", "table", "tables"].contains(normalized))
        }.filter { item in
            if case .document = item.scope { return true }
            return seen.insert(item.scope).inserted
        }
        if let chosen = explicitTable(normalized, currentPage: page, pageCount: current.pageCount),
           !filtered.contains(where: { $0.scope == .table(page: chosen.0, number: chosen.1) }) {
            return Array(([items[0]] + filtered).prefix(10))
        }
        return Array(filtered.prefix(10))
    }

    nonisolated static func pageRange(_ text: String, limit: Int) -> ClosedRange<Int>? {
        let compact = text.lowercased().filter { !$0.isWhitespace }
        guard compact.first == "p", limit > 0 else { return nil }
        let bounds = compact.dropFirst().split(separator: "-", omittingEmptySubsequences: false)
        guard (1...2).contains(bounds.count), let first = Int(bounds[0]), first > 0, first <= limit else { return nil }
        if bounds.count == 1 { return first...first }
        guard let last = Int(bounds[1]), last >= first, last <= limit else { return nil }
        return first...last
    }

    private static func explicitTable(_ text: String, currentPage: Int, pageCount: Int) -> (Int, Int)? {
        let pattern = /^(?:表|table)\s*([0-9]+)(?:\s*(?:p\.?\s*([0-9]+)|[（(]?\s*第\s*([0-9]+)\s*页[）)]?))?$/
        guard let match = text.wholeMatch(of: pattern), let number = Int(match.1), number > 0 else { return nil }
        let page = (match.2 ?? match.3).flatMap { Int($0) } ?? currentPage
        guard page > 0, page <= pageCount else { return nil }
        return (page, number)
    }
}

struct WorkspaceComposer: View {
    @Bindable var agent: AgentSession
    @State private var draft: MentionDraft?
    @State private var placement = MentionPlacement(x: 0, y: 0)
    @State private var dismissed: MentionDraft?
    @State private var selectedIndex = 0
    @State private var tableCount = 0
    @State private var insertion: ComposerInsertion?

    private var matches: [WorkspaceMention] {
        guard let draft, draft != dismissed, !agent.busy else { return [] }
        return MentionSuggestions.candidates(pdf: agent.pdf, query: draft.query, localTableCount: tableCount)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if !agent.mentions.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(agent.mentions) { mention in
                            Button {
                                agent.mentions.removeAll { $0 == mention }
                            } label: {
                                Label(mention.title, systemImage: "xmark").lineLimit(1)
                            }
                            .buttonStyle(.bordered).controlSize(.small)
                            .help("移除引用：\(mention.title)")
                        }
                    }
                }
            }
            AssistantComposer(text: $agent.input, insertion: insertion, mentionOpen: !matches.isEmpty,
                              onCaret: update, onKey: handleKey) {
                agent.sendComposer()
            }
            .overlay(alignment: .topLeading) {
                if agent.input.isEmpty {
                    Text("询问、下达指令，或输入 @ 引用…")
                        .foregroundStyle(.secondary.opacity(0.75))
                        .font(DesignTokens.body)
                        .padding(.top, 4).padding(.leading, 6).allowsHitTesting(false)
                }
            }
            .overlay(alignment: .topLeading) {
                if !matches.isEmpty {
                    let anchorOffset = max(3, -placement.y)
                    menu
                        .alignmentGuide(.top) { $0.height + anchorOffset }
                        .offset(x: min(64, max(0, placement.x - 24)), y: max(0, placement.y))
                }
            }
            .zIndex(3)
        }
        .task(id: suggestionKey) {
            tableCount = 0
            guard let key = suggestionKey else { return }
            let page = key.page
            do {
                let ast: PageLayoutAST
                if let id = agent.pdf.project.activeDocumentID,
                   let document = agent.pdf.project.documents.first(where: { $0.id == id && $0.allowsCopying }),
                   let source = document.source(at: page) {
                    ast = try await PageWorker().layout(source, on: page)
                } else if agent.pdf.project.activeDocumentID == nil {
                    ast = try await agent.pdf.pageLayout(page)
                } else { return }
                try Task.checkCancellation()
                guard key == suggestionKey else { return }
                tableCount = ast.blocks.filter { $0.table != nil }.count
            } catch { }
        }
    }

    private struct SuggestionKey: Hashable {
        let id: UUID?
        let page: Int
        let revision: Int
    }

    private var suggestionKey: SuggestionKey? {
        guard draft != nil else { return nil }
        let id = agent.pdf.project.activeDocumentID
        return .init(id: id, page: id == nil ? agent.pdf.pageNumber : agent.pdf.project.activePageNumber,
                     revision: agent.pdf.revision)
    }

    private var menu: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text("添加文档上下文").font(.caption).foregroundStyle(.secondary).padding(.horizontal, 8).padding(.vertical, 4)
            ForEach(Array(matches.enumerated()), id: \.element.id) { index, item in
                Button { choose(item) } label: {
                    HStack {
                        Image(systemName: symbol(item.scope)).frame(width: 17)
                        Text(item.title).lineLimit(1)
                        Spacer(minLength: 2)
                        if index == selectedIndex { StudioKeycap(text: "Tab") }
                    }
                    .font(.caption).padding(.horizontal, 7).padding(.vertical, 4)
                    .background(index == selectedIndex ? DesignTokens.accentSoft : .clear, in: RoundedRectangle(cornerRadius: 6))
                }.buttonStyle(.plain)
            }
        }
        .padding(4)
        .frame(width: 225)
        .modifier(StudioFloatingSurface(cornerRadius: 10))
        .accessibilityLabel("工作区引用建议")
    }

    private func symbol(_ scope: WorkspaceMention.Scope) -> String {
        switch scope {
        case .document: "doc"
        case .pages: "number"
        case .section: "bookmark"
        case .table, .tables: "tablecells"
        case .annotations: "highlighter"
        }
    }

    private func update(_ token: MentionDraft?, _ position: MentionPlacement) {
        if token != draft { selectedIndex = 0 }
        if token != dismissed { dismissed = nil }
        draft = token
        placement = position
    }

    private func handleKey(_ code: UInt16) -> Bool {
        let choices = matches
        guard !choices.isEmpty else { return false }
        switch code {
        case 125: selectedIndex = (selectedIndex + 1) % choices.count
        case 126: selectedIndex = (selectedIndex + choices.count - 1) % choices.count
        case 36, 48, 76: choose(choices[min(selectedIndex, choices.count - 1)])
        case 53: dismissed = draft
        default: return false
        }
        return true
    }

    private func choose(_ mention: WorkspaceMention) {
        guard let draft else { return }
        if !agent.mentions.contains(mention) {
            guard agent.mentions.count < 8 else { agent.notice = "每轮最多附加 8 个工作区引用。"; return }
            agent.mentions.append(mention)
        }
        agent.input = draft.removing(from: agent.input)
        insertion = .init(caret: draft.range.location)
        self.draft = nil
        dismissed = nil
    }
}
