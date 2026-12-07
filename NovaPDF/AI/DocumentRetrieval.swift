import Foundation

extension PDFController {
    func retrieve(_ query: String, pages numbers: [Int], top: Int) async throws -> [RetrievalHit] {
        let revision = self.revision
        guard !sessionClosed, numbers.allSatisfy({ $0 > 0 && $0 <= count }) else { throw WorkspaceError("检索页码无效。") }
        let worker = PageWorker()
        let index = session.knowledge
        var stamps = [Int: DocumentKnowledgeIndex.Stamp]()
        for (offset, number) in numbers.enumerated() {
            if offset % 16 == 0 { try Task.checkCancellation() }
            guard !sessionClosed, revision == self.revision else { throw WorkspaceError("文档已改变，请重新检索。") }
            let stamp = session.knowledgeStamp(at: number - 1)
            stamps[number] = stamp
            if await index.needsPage(number, stamp: stamp) {
                guard !sessionClosed, revision == self.revision, let source = session.searchSource(at: number - 1) else {
                    throw WorkspaceError("文档已改变或页面无法读取。")
                }
                let text = try await worker.knowledgeText(source)
                guard !sessionClosed, revision == self.revision else { throw WorkspaceError("文档已改变，请重新检索。") }
                try await index.store(text, on: number, stamp: stamp)
            }
        }
        let results = try await index.search(query, top: top, stamps: stamps)
        guard !sessionClosed, revision == self.revision else { throw WorkspaceError("文档已改变，请重新检索。") }
        return results
    }
}
