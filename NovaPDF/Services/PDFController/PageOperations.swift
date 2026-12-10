import AppKit
import PDFKit
import UniformTypeIdentifiers

extension PDFController {
    func organize(_ operation: String, numbers: [Int], destination: Int? = nil) throws {
        try requirePrimaryDocument()
        guard document.allowsDocumentAssembly else { throw WorkspaceError("此文档限制页面编辑。") }
        guard !numbers.isEmpty, Set(numbers).count == numbers.count else { throw WorkspaceError("请选择互不重复的页码。") }
        let selected = try numbers.sorted().map(page)
        switch operation {
        case "rotate_cw", "rotate_ccw":
            let angles = selected.map(\.rotation)
            let step = operation == "rotate_cw" ? 90 : 270
            edit("旋转页面", pages: selected) {
                for (page, angle) in zip(selected, angles) { page.rotation = (angle + step) % 360 }
            } revert: {
                for (page, angle) in zip(selected, angles) { page.rotation = angle }
            }
        case "delete":
            let original = (0..<count).compactMap(document.page(at:))
            guard selected.count < original.count else { throw WorkspaceError("文档至少需要保留一页。") }
            changeOrder(from: original, to: original.filter { !selected.contains($0) }, title: "删除页面")
        case "move":
            let original = (0..<count).compactMap(document.page(at:))
            guard let destination, (1...(original.count - selected.count + 1)).contains(destination)
            else { throw WorkspaceError("目标页码超出可移动范围。") }
            var desired = original.filter { !selected.contains($0) }
            desired.insert(contentsOf: selected, at: destination - 1)
            if original != desired { changeOrder(from: original, to: desired, title: "移动页面") }
        default: throw WorkspaceError("未知的页面操作。")
        }
    }
    func changeOrder(from before: [PDFPage], to after: [PDFPage], title: String,
                     applyOutline: (before: OutlineSnapshot, after: OutlineSnapshot)? = nil) {
        edit(title, delta: .order(before: before, after: after)) { [weak self] in
            self?.installOrder(after)
            if let applyOutline { self?.document.outlineRoot = applyOutline.after.buildOutline() }
        } revert: { [weak self] in
            self?.installOrder(before)
            if let applyOutline { self?.document.outlineRoot = applyOutline.before.buildOutline() }
        }
    }
    func installOrder(_ pages: [PDFPage]) {
        let previous = view.currentPage
        let position = pageNumber
        let keep = Set(pages.map(ObjectIdentifier.init))
        for index in (0..<document.pageCount).reversed() {
            if let page = document.page(at: index), !keep.contains(ObjectIdentifier(page)) { document.removePage(at: index) }
        }
        for (index, page) in pages.enumerated() where index >= document.pageCount || document.page(at: index) !== page {
            if let old = number(of: page) { document.removePage(at: old - 1) }
            document.insert(page, at: index)
        }
        chosen.removeAll()
        view.layoutDocumentView()
        if let previous, number(of: previous) != nil { jump(previous) }
        else if let page = document.page(at: min(max(0, position - 1), pages.count - 1)) { jump(page) }
    }
    func insertBlank() {
        guard isPrimaryDocumentActive else { return }
        attempt {
            guard document.allowsDocumentAssembly else { throw WorkspaceError("此文档限制页面编辑。") }
            let original = (0..<count).compactMap(document.page(at:))
            let blank = PDFPage()
            blank.setBounds(try page(pageNumber).bounds(for: .mediaBox), for: .mediaBox)
            var pages = original
            pages.insert(blank, at: min(selectedNumbers.last ?? pageNumber, count))
            changeOrder(from: original, to: pages, title: "插入空白页")
            jump(blank)
        }
    }
    func insertPDF(append: Bool = false) {
        guard isPrimaryDocumentActive else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.allowsMultipleSelection = append
        panel.title = append ? "选择要合并到末尾的 PDF" : "在所选页面后插入 PDF"
        guard panel.runModal() == .OK else { return }
        attempt {
            guard document.allowsDocumentAssembly else { throw WorkspaceError("此文档限制页面编辑。") }
            let pages = (0..<count).compactMap(document.page(at:))
            var incoming: [PDFPage] = []
            for url in panel.urls {
                guard let source = PDFDocument(url: url), !source.isLocked, source.allowsDocumentAssembly, source.pageCount > 0
                else { throw WorkspaceError("无法插入文件「\(url.lastPathComponent)」。") }
                for index in 0..<source.pageCount {
                    guard let copy = source.page(at: index)?.copy() as? PDFPage else { throw WorkspaceError("无法复制页面。") }
                    incoming.append(copy)
                }
            }
            var result = pages
            result.insert(contentsOf: incoming, at: append ? pages.count : min(selectedNumbers.last ?? pageNumber, pages.count))
            changeOrder(from: pages, to: result, title: append ? "合并文档" : "插入页面")
        }
    }
    func extract() {
        guard isPrimaryDocumentActive else { return }
        attempt {
            guard document.allowsDocumentAssembly else { throw WorkspaceError("此文档限制页面提取。") }
            let result = PDFDocument()
            for number in selectedNumbers {
                guard let copy = try page(number).copy() as? PDFPage else { throw WorkspaceError("无法提取页面。") }
                result.insert(copy, at: result.pageCount)
            }
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.pdf]
            panel.nameFieldStringValue = "提取的页面.pdf"
            if panel.runModal() == .OK, let url = panel.url {
                guard let data = result.dataRepresentation() else { throw WorkspaceError("无法生成 PDF。") }
                try data.write(to: url, options: .atomic)
            }
        }
    }
}

