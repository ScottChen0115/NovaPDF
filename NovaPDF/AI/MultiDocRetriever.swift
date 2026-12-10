import Foundation

struct WorkspaceRankHit: Encodable, Equatable, Sendable {
    let documentID: UUID?
    let documentName: String
    let pageNumber: Int
    let chunkIndex: Int
    let snippet: String
    let citation: String
    let score: Double
}

enum MultiDocRetriever {
    static func fuse(_ lists: [[WorkspaceRankHit]], top: Int) -> [WorkspaceRankHit] {
        struct Key: Hashable { let document: UUID?; let page: Int; let chunk: Int }
        var found = [Key: WorkspaceRankHit]()
        var scores = [Key: Double]()
        let calibrated = lists.flatMap { $0 }.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            return tie($0, $1)
        }
        // First rank each document's own hybrid BM25+semantic ranking; then
        // apply a second reciprocal vote from a global strongest-candidate list.
        // This lets cross-document evidence compete without drowning small docs.
        for list in lists + [calibrated] {
            var seen = Set<Key>()
            for (rank, hit) in list.enumerated() {
                let key = Key(document: hit.documentID, page: hit.pageNumber, chunk: hit.chunkIndex)
                guard seen.insert(key).inserted else { continue }
                found[key] = hit
                scores[key, default: 0] += 1 / Double(61 + rank)
            }
        }
        return found.map { key, hit in
            WorkspaceRankHit(documentID: hit.documentID, documentName: hit.documentName,
                             pageNumber: hit.pageNumber, chunkIndex: hit.chunkIndex, snippet: hit.snippet,
                             citation: hit.citation, score: scores[key, default: 0])
        }.sorted { $0.score == $1.score ? tie($0, $1) : $0.score > $1.score }.prefix(top).map { $0 }
    }

    private static func tie(_ a: WorkspaceRankHit, _ b: WorkspaceRankHit) -> Bool {
        if a.documentName != b.documentName { return a.documentName < b.documentName }
        if a.documentID != b.documentID { return (a.documentID?.uuidString ?? "") < (b.documentID?.uuidString ?? "") }
        if a.pageNumber != b.pageNumber { return a.pageNumber < b.pageNumber }
        return a.chunkIndex < b.chunkIndex
    }

    static func linked(_ item: ProjectDocument, query: String, top: Int, store: WorkspaceStore) async throws -> [RetrievalHit] {
        guard item.allowsCopying, item.pageCount > 0 else { return [] }
        let worker = PageWorker()
        let generation = await store.generation()
        try? await store.register(item.fingerprint, name: item.displayName, pageCount: item.pageCount, generation: generation)
        let stamp = DocumentKnowledgeIndex.Stamp(order: 0, page: 0)
        var hits = [RetrievalHit]()
        // Maintain a bounded in-memory working set for every linked PDF.
        // SQLite retains page chunks and vectors between searches/openings.
        for start in stride(from: 1, through: item.pageCount, by: 96) {
            try Task.checkCancellation()
            let index = DocumentKnowledgeIndex()
            var stamps = [Int: DocumentKnowledgeIndex.Stamp]()
            for number in start...min(item.pageCount, start + 95) {
                try Task.checkCancellation()
                if let stored = try? await store.page(number, document: item.fingerprint, revision: 0) {
                    try await index.restore(stored, on: number, stamp: stamp)
                } else if let source = item.source(at: number) {
                    let ast = try await worker.layout(source, on: number)
                    try await index.store(ast, stamp: stamp)
                    if let chunks = await index.persistentChunks(on: number, stamp: stamp) {
                        try? await store.storePage(chunks, document: item.fingerprint, page: number, revision: 0, generation: generation)
                    }
                } else { continue }
                stamps[number] = stamp
            }
            hits += try await index.search(query, top: top, stamps: stamps)
            await index.close()
            hits = Array(hits.sorted {
                if $0.score != $1.score { return $0.score > $1.score }
                if $0.chunk.pageNumber != $1.chunk.pageNumber { return $0.chunk.pageNumber < $1.chunk.pageNumber }
                return $0.chunk.chunkIndex < $1.chunk.chunkIndex
            }.prefix(top))
        }
        return hits
    }

    @MainActor static func search(_ pdf: PDFController, query: String, names: [String]?, top: Int,
                                  scope: Set<UUID?>? = nil) async throws -> [WorkspaceRankHit] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, query.count <= 2_000, (1...12).contains(top) else { throw WorkspaceError("查询须为 1–2,000 字，结果数为 1–12。") }
        let labels = WorkspaceSourceLabels(pdf: pdf)
        let linkedDocuments = pdf.project.documents
        let selected: [WorkspaceSourceLabel]
        if let names {
            guard !names.isEmpty, names.count <= 21 else { throw WorkspaceError("请选择 1–21 份工作区文档。") }
            var seen = Set<WorkspaceSourceLabel>()
            selected = try names.compactMap { name in
                guard let item = labels.resolve(name) else { throw WorkspaceError("未能唯一定位工作区文档「\(ProjectSourceLabel.clean(name))」。") }
                if let scope, !scope.contains(item.id) { throw WorkspaceError("该文档未包含在本轮选定的引用中。") }
                return seen.insert(item).inserted ? item : nil
            }
        } else if let scope {
            selected = labels.items.filter { scope.contains($0.id) }
        } else if let active = pdf.project.activeDocumentID, let label = labels.label(for: active) {
            // A standalone assistant turn on a linked tab must not silently
            // query the hidden editable root. Explicit model/document names
            // are permitted only when they were selected by the user turn.
            selected = [label]
        } else { selected = labels.items }
        let revision = pdf.revision
        let ids = linkedDocuments.map(\.id)
        func validate() throws {
            try Task.checkCancellation()
            guard !pdf.sessionClosed, pdf.revision == revision, pdf.project.documents.map(\.id) == ids else {
                throw WorkspaceError("文档或工作区已更改，请重新检索。")
            }
        }

        var lists = [[WorkspaceRankHit]]()
        var denied = 0
        for item in selected {
            try validate()
            let hits: [RetrievalHit]
            if let id = item.id, let document = linkedDocuments.first(where: { $0.id == id }), document.allowsCopying {
                hits = try await linked(document, query: query, top: top, store: pdf.session.workspaceStore)
            } else if item.id == nil, !pdf.isLocked, pdf.document.allowsCopying, pdf.count > 0 {
                hits = try await pdf.retrieve(query, pages: Array(1...pdf.count), top: top)
            } else { denied += 1; continue }
            try validate()
            lists.append(hits.map { hit in
                .init(documentID: item.id, documentName: item.name, pageNumber: hit.chunk.pageNumber,
                      chunkIndex: hit.chunk.chunkIndex, snippet: ContextGraph.prefix(hit.chunk.text, utf8Bytes: 560),
                      citation: "[\(item.name) · p.\(hit.chunk.pageNumber)]", score: hit.score)
            })
        }
        guard denied < selected.count else { throw WorkspaceError("所选文档不允许提取内容。") }
        return fuse(lists, top: top)
    }
}

extension ToolSchema {
    static let workspaceSearch = Self(
        "search_workspace_documents",
        "Find supporting passages across explicitly named workspace PDFs using local lexical + semantic retrieval. Each hit names the document and page; cite the returned citation verbatim.",
        [
            "query": .init("string", "Nonempty question or text."),
            "document_names": .init("array", "Exact workspace display names. If omitted on a linked tab, search is limited to that active PDF.",
                                    items: .init(type: "string")),
            "top_k": .init("integer", "1–12, default 6.")
        ], optional: ["document_names", "top_k"])
}

extension PDFToolExecutor {
    func searchWorkspaceDocuments(_ args: ToolArguments) async throws -> ToolResult {
        let matches = try await MultiDocRetriever.search(pdf, query: args.query ?? "", names: args.document_names, top: args.top_k ?? 6,
                                                         scope: workspaceScope ?? pdf.project.activeDocumentID.map { Set<UUID?>([$0]) })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return .init(content: String(decoding: try encoder.encode(matches), as: UTF8.self),
                     pill: .init(title: "工作区检索 · \(matches.count) 条证据", page: nil))
    }
}
