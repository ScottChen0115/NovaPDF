import Foundation

extension PDFController {
    func pageLayout(_ pageNumber: Int) async throws -> PageLayoutAST {
        let before = revision
        guard !sessionClosed, !isLocked, document.allowsCopying, pageNumber > 0, pageNumber <= count,
              let source = session.searchSource(at: pageNumber - 1) else {
            throw WorkspaceError("当前页面无法用于版面分析。")
        }
        let result = try await session.searchWorker.layout(source, on: pageNumber)
        guard before == revision, !sessionClosed else { throw WorkspaceError("文档已改变，请重新读取版面。") }
        return result
    }

    func retrieve(_ query: String, pages numbers: [Int], top: Int) async throws -> [RetrievalHit] {
        let revision = self.revision
        guard !sessionClosed, !isLocked, document.allowsCopying, numbers.allSatisfy({ $0 > 0 && $0 <= count }) else { throw WorkspaceError("检索页码无效。") }
        let worker = PageWorker()
        let index = session.knowledge
        let store = session.workspaceStore
        let fingerprint = await session.persistentDocument()
        let generation = await store.generation()
        if let fingerprint {
            try? await store.register(fingerprint, name: name, pageCount: count, generation: generation)
        }
        var stamps = [Int: DocumentKnowledgeIndex.Stamp]()
        for (offset, number) in numbers.enumerated() {
            if offset % 16 == 0 { try Task.checkCancellation() }
            guard !sessionClosed, revision == self.revision else { throw WorkspaceError("文档已改变，请重新检索。") }
            let stamp = session.knowledgeStamp(at: number - 1)
            stamps[number] = stamp
            let reusable = session.persistentPage(at: number - 1)
            if await index.needsPage(number, stamp: stamp) {
                if let fingerprint, reusable {
                    if let chunks = try? await store.page(number, document: fingerprint, revision: 0) {
                        try await index.restore(chunks, on: number, stamp: stamp)
                        continue
                    }
                    if let (previous, oldPage) = await session.cachedPredecessor(at: number - 1),
                       let chunks = try? await store.page(oldPage, document: previous, revision: 0) {
                        try await index.restore(chunks, on: number, stamp: stamp)
                        try? await store.storePage(chunks, document: fingerprint, page: number, revision: 0, generation: generation)
                        continue
                    }
                }
                guard !sessionClosed, revision == self.revision, let source = session.searchSource(at: number - 1) else {
                    throw WorkspaceError("文档已改变或页面无法读取。")
                }
                let ast = try await worker.layout(source, on: number)
                guard !sessionClosed, revision == self.revision else { throw WorkspaceError("文档已改变，请重新检索。") }
                try await index.store(ast, stamp: stamp)
            }
            // No writes from unsaved pages; PDFKit may later assign a different page coordinate or revision.
            if let fingerprint, reusable, !sessionClosed, revision == self.revision,
               let chunks = await index.persistentChunks(on: number, stamp: stamp),
               (try? await store.page(number, document: fingerprint, revision: 0)) == nil {
                try? await store.storePage(chunks, document: fingerprint, page: number, revision: 0, generation: generation)
            }
        }
        let results = try await index.search(query, top: top, stamps: stamps)
        guard !sessionClosed, revision == self.revision else { throw WorkspaceError("文档已改变，请重新检索。") }
        return results
    }
}
