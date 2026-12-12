import Foundation
import PDFKit

@MainActor struct OutlineSnapshot {
    struct Node {
        let title: String
        let page: PDFPage?
        let point: CGPoint
        let children: [Node]
    }
    let roots: [Node]

    static func capture(_ root: PDFOutline?) -> OutlineSnapshot {
        guard let root else { return OutlineSnapshot(roots: []) }
        func read(_ node: PDFOutline) -> Node {
            let dest = node.destination ?? (node.action as? PDFActionGoTo)?.destination
            let kids = (0..<node.numberOfChildren).compactMap { node.child(at: $0) }.map(read)
            return Node(title: node.label ?? "未命名章节", page: dest?.page, point: dest?.point ?? .zero, children: kids)
        }
        let items = (0..<root.numberOfChildren).compactMap { root.child(at: $0) }.map(read)
        return OutlineSnapshot(roots: items)
    }

    func buildOutline() -> PDFOutline? {
        guard !roots.isEmpty else { return nil }
        func make(_ node: Node) -> PDFOutline {
            let item = PDFOutline()
            item.label = node.title
            if let page = node.page {
                item.destination = PDFDestination(page: page, at: node.point)
            }
            for (i, child) in node.children.enumerated() {
                item.insertChild(make(child), at: i)
            }
            return item
        }
        let root = PDFOutline()
        for (i, node) in roots.enumerated() { root.insertChild(make(node), at: i) }
        return root
    }

    /// Returns a filtered outline tree retaining only bookmarks whose destination pages exist in `pageMap`
    /// (remapped to the destination document's copied `PDFPage` instances) or that group matching descendants.
    func filtered(for pageMap: [ObjectIdentifier: PDFPage]) -> OutlineSnapshot {
        func filterNodes(_ nodes: [Node]) -> [Node] {
            var kept = [Node]()
            for node in nodes {
                let kids = filterNodes(node.children)
                let mappedPage = node.page.flatMap { pageMap[ObjectIdentifier($0)] }
                if let mappedPage {
                    kept.append(Node(title: node.title, page: mappedPage, point: node.point, children: kids))
                } else if !kids.isEmpty {
                    let fallbackPage = kids.first?.page
                    kept.append(Node(title: node.title, page: fallbackPage, point: kids.first?.point ?? .zero, children: kids))
                }
            }
            return kept
        }
        return OutlineSnapshot(roots: filterNodes(roots))
    }
}

extension PDFController {
    func addBookmark(title: String, page targetPage: PDFPage? = nil, parentPath: [Int]? = nil) throws {
        try requirePrimaryDocument()
        guard document.allowsDocumentAssembly else { throw WorkspaceError("此文档限制目录编辑。") }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw WorkspaceError("请输入书签标题。") }
        let page = try targetPage ?? self.page(pageNumber)
        let box = page.bounds(for: .cropBox)
        let newNode = OutlineSnapshot.Node(title: trimmed, page: page, point: CGPoint(x: box.minX, y: box.maxY), children: [])
        let before = OutlineSnapshot.capture(document.outlineRoot)
        var roots = before.roots
        if let parentPath, !parentPath.isEmpty {
            roots = insertNode(newNode, into: roots, at: parentPath)
        } else {
            roots.append(newNode)
        }
        let after = OutlineSnapshot(roots: roots)
        commitOutline(before: before, after: after, title: "添加书签")
    }

    func renameBookmark(path: [Int], to newTitle: String) throws {
        try requirePrimaryDocument()
        guard document.allowsDocumentAssembly else { throw WorkspaceError("此文档限制目录编辑。") }
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw WorkspaceError("书签标题不能为空。") }
        let before = OutlineSnapshot.capture(document.outlineRoot)
        let after = OutlineSnapshot(roots: updateNode(in: before.roots, path: path) { node in
            OutlineSnapshot.Node(title: trimmed, page: node.page, point: node.point, children: node.children)
        })
        commitOutline(before: before, after: after, title: "重命名书签")
    }

    func removeBookmark(path: [Int]) throws {
        try requirePrimaryDocument()
        guard document.allowsDocumentAssembly else { throw WorkspaceError("此文档限制目录编辑。") }
        let before = OutlineSnapshot.capture(document.outlineRoot)
        let after = OutlineSnapshot(roots: deleteNode(in: before.roots, path: path))
        commitOutline(before: before, after: after, title: "删除书签")
    }

    private func commitOutline(before: OutlineSnapshot, after: OutlineSnapshot, title: String) {
        edit(title, pages: []) { [weak self] in
            self?.document.outlineRoot = after.buildOutline()
            self?.refreshOutline()
        } revert: { [weak self] in
            self?.document.outlineRoot = before.buildOutline()
            self?.refreshOutline()
        }
    }

    private func insertNode(_ item: OutlineSnapshot.Node, into nodes: [OutlineSnapshot.Node], at path: [Int]) -> [OutlineSnapshot.Node] {
        guard let head = path.first, nodes.indices.contains(head) else { return nodes }
        var copy = nodes
        let current = copy[head]
        if path.count == 1 {
            copy[head] = .init(title: current.title, page: current.page, point: current.point, children: current.children + [item])
        } else {
            let kids = insertNode(item, into: current.children, at: Array(path.dropFirst()))
            copy[head] = .init(title: current.title, page: current.page, point: current.point, children: kids)
        }
        return copy
    }

    private func updateNode(in nodes: [OutlineSnapshot.Node], path: [Int],
                            transform: (OutlineSnapshot.Node) -> OutlineSnapshot.Node) -> [OutlineSnapshot.Node] {
        guard let head = path.first, nodes.indices.contains(head) else { return nodes }
        var copy = nodes
        if path.count == 1 {
            copy[head] = transform(copy[head])
        } else {
            let current = copy[head]
            let kids = updateNode(in: current.children, path: Array(path.dropFirst()), transform: transform)
            copy[head] = .init(title: current.title, page: current.page, point: current.point, children: kids)
        }
        return copy
    }

    private func deleteNode(in nodes: [OutlineSnapshot.Node], path: [Int]) -> [OutlineSnapshot.Node] {
        guard let head = path.first, nodes.indices.contains(head) else { return nodes }
        var copy = nodes
        if path.count == 1 {
            copy.remove(at: head)
        } else {
            let current = copy[head]
            let kids = deleteNode(in: current.children, path: Array(path.dropFirst()))
            copy[head] = .init(title: current.title, page: current.page, point: current.point, children: kids)
        }
        return copy
    }
}
