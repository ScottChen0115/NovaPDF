import Foundation

struct WorkspaceSourceLabel: Hashable, Sendable {
    let id: UUID?
    let name: String
    let pageCount: Int
}

@MainActor struct WorkspaceSourceLabels {
    let items: [WorkspaceSourceLabel]

    init(pdf: PDFController) {
        let primary = WorkspaceSourceLabel(id: nil, name: ProjectSourceLabel.clean(pdf.name), pageCount: pdf.count)
        items = [primary] + pdf.project.documents.map {
            .init(id: $0.id, name: $0.displayName, pageCount: $0.pageCount)
        }
    }

    func label(for id: UUID?) -> WorkspaceSourceLabel? { items.first { $0.id == id } }

    func resolve(_ name: String) -> WorkspaceSourceLabel? {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        let matches = items.filter { $0.name.compare(cleaned, options: [.caseInsensitive, .widthInsensitive]) == .orderedSame }
        return matches.count == 1 ? matches.first : nil
    }
}

struct WorkspaceMention: Hashable, Identifiable, Sendable {
    enum Scope: Hashable, Sendable {
        case document
        case pages(ClosedRange<Int>)
        case section(String, ClosedRange<Int>)
        case table(page: Int, number: Int)
        case tables
        case annotations
    }

    let documentID: UUID?
    let scope: Scope
    let title: String
    var id: Self { self }
}

@MainActor struct ContextGraph {
    struct Item: Codable, Equatable, Sendable {
        let document: String
        let page: Int?
        let throughPage: Int?
        let source: String
        let text: String?
    }

    struct Payload: Codable, Equatable, Sendable {
        let activeDocument: String
        let activeIsReadOnly: Bool
        let items: [Item]
        let omitted: Int
    }

    static let byteBudget = 11_500
    static let perReferencePageLimit = 16

    let pdf: PDFController

    func message(mentions: [WorkspaceMention], activeID: UUID?) async throws -> String? {
        guard !mentions.isEmpty || activeID != nil else { return nil }
        let labels = WorkspaceSourceLabels(pdf: pdf)
        let linked = pdf.project.documents
        let revision = pdf.revision
        let root = labels.items[0]
        guard let active = labels.label(for: activeID) else { throw WorkspaceError("活动文档已从工作区移除。") }
        let worker = PageWorker()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        func validate() throws {
            try Task.checkCancellation()
            guard !pdf.sessionClosed, pdf.revision == revision, pdf.project.activeDocumentID == activeID,
                  pdf.project.documents.map(\.id) == linked.map(\.id) else {
                throw WorkspaceError("工作区在准备引用时已改变，请重新发送。")
            }
        }
        func source(_ item: WorkspaceSourceLabel, _ page: Int) -> PageSource? {
            if let id = item.id {
                return linked.first(where: { $0.id == id && $0.allowsCopying })?.source(at: page)
            }
            guard !pdf.isLocked, pdf.document.allowsCopying else { return nil }
            return pdf.session.searchSource(at: page - 1)
        }
        func layout(_ item: WorkspaceSourceLabel, _ page: Int) async throws -> PageLayoutAST? {
            guard let documentSource = source(item, page) else { return nil }
            if item.id == nil { return try await pdf.pageLayout(page) }
            return try await worker.layout(documentSource, on: page)
        }

        var materials = [Item]()
        var bytes = 0
        var omitted = max(0, mentions.count - 8)
        func add(_ material: Item) throws {
            let size = try encoder.encode(material).count
            if materials.count >= 64 || bytes + size > Self.byteBudget { omitted += 1; return }
            bytes += size
            materials.append(material)
        }
        for mention in mentions.prefix(8) {
            try validate()
            guard let item = labels.label(for: mention.documentID), item.pageCount > 0 else { omitted += 1; continue }
            let document = item.name
            var remaining = 3_600
            func excerpt(_ raw: String) -> String? {
                guard remaining > 0 else { return nil }
                let snippet = Self.prefix(raw, utf8Bytes: min(remaining, 2_200))
                remaining -= snippet.utf8.count
                return snippet.isEmpty ? nil : snippet
            }
            switch mention.scope {
            case .document:
                try add(.init(document: document, page: nil, throughPage: item.pageCount,
                              source: "document (reference only; use workspace search for evidence)", text: nil))
            case .pages(let range), .section(_, let range):
                let start = max(1, range.lowerBound)
                let end = min(item.pageCount, range.upperBound)
                guard start <= end else { omitted += 1; continue }
                let sourceLabel: String
                if case .section(let heading, _) = mention.scope { sourceLabel = "section: " + Self.prefix(heading, utf8Bytes: 180) }
                else { sourceLabel = "page range" }
                try add(.init(document: document, page: start, throughPage: end, source: sourceLabel, text: nil))
                var page = start
                while page <= end, page - start < Self.perReferencePageLimit, remaining > 0, bytes < Self.byteBudget {
                    try validate()
                    if let ast = try await layout(item, page) {
                        let body = ast.blocks.filter { $0.kind != .headerFooter }.map(\.text).joined(separator: "\n")
                        if let text = excerpt(body) {
                            try add(.init(document: document, page: page, throughPage: nil, source: "sanitized excerpt", text: text))
                        }
                    }
                    page += 1
                }
                if page <= end { omitted += end - page + 1 }
            case .table(let page, let number):
                guard page > 0, page <= item.pageCount, number > 0,
                      let ast = try await layout(item, page) else { omitted += 1; continue }
                let tables = ast.blocks.compactMap(\.table)
                guard tables.indices.contains(number - 1) else { omitted += 1; continue }
                try add(.init(document: document, page: page, throughPage: nil, source: "table \(number)",
                              text: excerpt(tables[number - 1].toMarkdown())))
            case .tables:
                try add(.init(document: document, page: 1, throughPage: item.pageCount,
                              source: "all tables (first local sample; use bounded extraction to continue)", text: nil))
                let scanLimit = min(item.pageCount, Self.perReferencePageLimit)
                var page = 1
                while page <= scanLimit, remaining > 0, bytes < Self.byteBudget {
                    try validate()
                    if let ast = try await layout(item, page) {
                        for (number, table) in ast.blocks.compactMap(\.table).enumerated() {
                            guard let text = excerpt(table.toMarkdown()) else { break }
                            try add(.init(document: document, page: page, throughPage: nil,
                                          source: "table \(number + 1)", text: text))
                        }
                    }
                    page += 1
                }
                if page <= item.pageCount { omitted += item.pageCount - page + 1 }
            case .annotations:
                try add(.init(document: document, page: 1, throughPage: item.pageCount, source: "annotation collection", text: nil))
                var page = 1
                while page <= item.pageCount, remaining > 0, bytes < Self.byteBudget {
                    try validate()
                    if let documentSource = source(item, page),
                       let text = excerpt(try await worker.contextAnnotations(documentSource)) {
                        try add(.init(document: document, page: page, throughPage: nil, source: "sanitized annotations", text: text))
                    }
                    page += 1
                }
                if page <= item.pageCount { omitted += item.pageCount - page + 1 }
            }
        }
        try validate()
        let result = Payload(activeDocument: active.id == nil ? root.name : active.name,
                             activeIsReadOnly: active.id != nil, items: materials, omitted: omitted)
        return String(decoding: try encoder.encode(result), as: UTF8.self)
    }

    nonisolated static func prefix(_ value: String, utf8Bytes limit: Int) -> String {
        guard limit > 0 else { return "" }
        if value.utf8.count <= limit { return value }
        var n = 0, end = value.startIndex
        while end < value.endIndex {
            let next = value.index(after: end)
            n += value[end..<next].utf8.count
            guard n <= limit else { break }
            end = next
        }
        return String(value[..<end])
    }
}
