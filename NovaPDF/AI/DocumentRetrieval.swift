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
        let lease = session.lease
        let generation = await store.generation()
        let fingerprint = await session.persistentDocument()

        func checkDocument() throws {
            try Task.checkCancellation()
            guard !sessionClosed, revision == self.revision, session.lease === lease else {
                throw WorkspaceError("文档已改变，请重新检索。")
            }
        }

        try checkDocument()
        if let fingerprint {
            try? await store.register(fingerprint, name: name, pageCount: count, generation: generation)
        }

        let batchSize = 32
        var pending = [(page: Int, revision: Int, chunks: [WorkspaceChunk])]()
        pending.reserveCapacity(batchSize)
        func flush(_ fingerprint: DocumentFingerprint) async throws {
            guard !pending.isEmpty else { return }
            try checkDocument()
            do {
                try await store.storePages(pending, document: fingerprint, generation: generation)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // A disk-cache failure must not break live retrieval.
            }
            pending.removeAll(keepingCapacity: true)
        }

        var stamps = [Int: DocumentKnowledgeIndex.Stamp]()
        for number in numbers {
            try checkDocument()
            guard stamps[number] == nil else { continue }
            let stamp = session.knowledgeStamp(at: number - 1)
            stamps[number] = stamp
            // No writes from unsaved pages; PDFKit may later assign a different page coordinate or revision.
            let reusableDocument = session.persistentPage(at: number - 1) ? fingerprint : nil
            if await index.needsPage(number, stamp: stamp) {
                if let reusableDocument {
                    if let chunks = try? await store.page(number, document: reusableDocument, revision: 0) {
                        try await index.restore(chunks, on: number, stamp: stamp)
                        continue
                    }
                    if let (previous, oldPage) = await session.cachedPredecessor(at: number - 1),
                       let chunks = try? await store.page(oldPage, document: previous, revision: 0) {
                        try await index.restore(chunks, on: number, stamp: stamp)
                        pending.append((number, 0, chunks))
                        if pending.count == batchSize { try await flush(reusableDocument) }
                        continue
                    }
                }
                try checkDocument()
                guard let source = session.searchSource(at: number - 1) else {
                    throw WorkspaceError("文档已改变或页面无法读取。")
                }
                let ast = try await worker.layout(source, on: number)
                try checkDocument()
                try await index.store(ast, stamp: stamp)
                if let reusableDocument, let chunks = await index.persistentChunks(on: number, stamp: stamp) {
                    pending.append((number, 0, chunks))
                    if pending.count == batchSize { try await flush(reusableDocument) }
                }
            } else if let reusableDocument,
                      (try? await store.page(number, document: reusableDocument, revision: 0)) == nil,
                      let chunks = await index.persistentChunks(on: number, stamp: stamp) {
                // Clearing the disk cache need not discard the live index.
                pending.append((number, 0, chunks))
                if pending.count == batchSize { try await flush(reusableDocument) }
            }
        }
        if let fingerprint { try await flush(fingerprint) }
        let results = try await index.search(query, top: top, stamps: stamps)
        try checkDocument()
        return results
    }
}
