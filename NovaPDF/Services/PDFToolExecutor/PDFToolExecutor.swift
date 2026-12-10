import AppKit
import Foundation
import PDFKit

struct ActionPill: Identifiable {
    let id = UUID()
    let title: String
    let page: PDFPage?
    var annotation: PDFAnnotation?
    var rect: CGRect?
    @MainActor func reveal(in pdf: PDFController) {
        if let page { pdf.jump(page, rect: annotation?.bounds ?? rect) }
    }
}
struct ToolResult {
    let content: String
    let pill: ActionPill
    var jpeg: Data?
}
@MainActor struct PDFToolExecutor {
    let pdf: PDFController
    let approval: (PendingApproval) async -> Bool
    let configuration: APIConfiguration?
    let workspaceScope: Set<UUID?>?

    init(pdf: PDFController, confirm: @escaping ([Int]) async -> Bool) {
        self.init(pdf: pdf, configuration: nil) { approval in
            if case .deletePages(let pages) = approval { return await confirm(pages) }
            return false
        }
    }
    init(pdf: PDFController, configuration: APIConfiguration? = nil, workspaceScope: Set<UUID?>? = nil,
         approval: @escaping (PendingApproval) async -> Bool) {
        self.pdf = pdf
        self.configuration = configuration
        self.workspaceScope = workspaceScope
        self.approval = approval
    }
    private func result(_ content: String, _ title: String, _ page: PDFPage?, annotation: PDFAnnotation? = nil, rect: CGRect? = nil) -> ToolResult {
        ToolResult(content: content, pill: .init(title: title, page: page, annotation: annotation, rect: rect))
    }
    func stagedResult(_ hunks: [ProposedHunk]) throws -> ToolResult {
        guard let first = hunks.first else { throw WorkspaceError("没有找到可暂存的变更。") }
        let page = try pdf.page(first.pageNumber)
        pdf.stagedDiff.stage(hunks)
        return result("已在画布暂存 \(hunks.count) 处变更供用户审阅确认；尚未写入 PDF。",
                      "待审阅 · \(hunks.count) 处建议", page, rect: first.anchorRect)
    }
    private func outlineData(_ entries: [OutlineEntry]) -> [[String: Any]] {
        entries.map { entry in
            var item: [String: Any] = ["title": entry.title, "children": outlineData(entry.children ?? [])]
            item["page"] = entry.page.flatMap(pdf.number(of:))
            return item
        }
    }
    func proposedNote(number: Int, x: Double, y: Double, text: String, visual: Bool,
                      rationale: String? = nil) throws -> ProposedHunk {
        try pdf.checkEditing()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw WorkspaceError("请输入便签内容。") }
        let page = try pdf.page(number)
        let box = page.bounds(for: visual ? .cropBox : .mediaBox)
        let point = visual ? try PageGeometryEngine(page).point(x: x, y: y) : try PageGeometry.point(x: x, y: y, in: box)
        let width = min(box.width, 22), height = min(box.height, 22)
        let rect = CGRect(x: max(box.minX, min(point.x, box.maxX - width)),
                          y: max(box.minY, min(point.y, box.maxY - height)), width: width, height: height)
        return .init(pageNumber: number, anchorRect: rect, rationale: rationale, kind: .note(point: rect.origin, text: text))
    }
    private func json(_ object: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }
    func execute(_ call: ToolCall) async throws -> ToolResult {
        try Task.checkCancellation()
        let name = call.function.name
        if (!pdf.canPerformPrimaryActions || workspaceScope != nil) && name != "search_workspace_documents" {
            throw WorkspaceError("当前预览的是只读关联 PDF；使用 search_workspace_documents 阅读关联文档，或切回主文档。")
        }
        guard let schema = (ToolSchema.catalog + ToolSchema.knowledgeTools + [.vision, .tableExtraction, .workspaceSearch]).first(where: { $0.function.name == name }) else { throw WorkspaceError("未知工具：\(name)。") }
        let args = try schema.decode(call.function.arguments)
        let visible = pdf.view.currentPage ?? pdf.document.page(at: 0)
        if ["read_page_text", "search_in_pdf", "highlight_passage", "run_ocr_on_pages", "replace_pdf_text", "propose_document_edits"].contains(name), !pdf.document.allowsCopying {
            throw WorkspaceError("此文档限制文字提取。")
        }
        switch name {
        case "search_workspace_documents":
            return try await searchWorkspaceDocuments(args)
        case "extract_tables_from_pages":
            return try await extractTables(args)
        case "semantic_search_pdf", "inspect_page_visual", "mark_redactions", "edit_outline", "crop_pages", "propose_document_edits":
            return try await executeIntegratedTool(name, args: args)

        case "remove_annotations":
            guard let n = args.page_number, let filter = args.filter_type_or_text else { throw WorkspaceError("缺少批注筛选条件。") }
            let matches = try pdf.annotationsMatching(pageNumber: n, filter: filter)
            guard !matches.isEmpty else { return result("未匹配到可移除的普通批注。", "没有匹配批注", visible) }
            let number = n == 0 ? (matches.first.flatMap { $0.page }.flatMap(pdf.number(of:)) ?? pdf.pageNumber) : n
            let rect = matches.first(where: { $0.page.flatMap(pdf.number(of:)) == number })?.bounds ?? .zero
            return try stagedResult([.init(pageNumber: number, anchorRect: rect, rationale: "移除 \(matches.count) 个批注",
                                           kind: .removeAnnotations(pageNumber: n, filter: filter))])
        case "replace_pdf_text":
            guard let n=args.page_number, let target=args.target_text, let text=args.new_text, let all=args.apply_all_pages else { throw WorkspaceError("缺少替换参数。") }
            return try stagedResult(pdf.proposedReplacements(pageNumber: n, target: target, replacement: text, all: all))
        case "apply_watermark","set_header_footer":
            var style = Decoration()
            let isWatermark = name == "apply_watermark"
            if isWatermark {
                guard let text=args.text, let rotation=args.rotation, let opacity=args.opacity else { throw WorkspaceError("缺少水印参数。") }
                style.text=text; style.rotation=rotation; style.opacity=opacity
            } else { style.header=args.header ?? ""; style.footer=args.footer ?? "" }
            let title = (args.remove == true ? "移除" : "设置") + (isWatermark ? "水印" : "页眉页脚")
            let page = try pdf.page(pdf.pageNumber)
            return try stagedResult([.init(pageNumber: pdf.pageNumber, anchorRect: page.bounds(for: .cropBox), rationale: title,
                                           kind: .decoration(style: style, role: isWatermark ? "watermark" : "folio", remove: args.remove == true))])
        case "get_pdf_overview":
            var overview: [String: Any] = [
                "file": pdf.name,
                "page_count": pdf.count,
                "current_page": pdf.pageNumber,
                "has_text_layer": pdf.hasTextLayer,
                "outline": outlineData(pdf.outline)
            ]
            if let selected = pdf.safeSelectionText(pdf.view.currentSelection), !selected.isEmpty {
                overview["selected_text"] = String(selected.prefix(1200))
            }
            return try result(json(overview), "已查看文档 · \(pdf.count) 页", visible)
        case "read_page_text", "run_ocr_on_pages":
            guard let first = args.start_page, let end = args.end_page, first > 0, end >= first, end <= pdf.count, end - first < 5 else {
                throw WorkspaceError("请选择一至五个连续的有效页码。")
            }
            var parts: [String] = []
            let worker = PageWorker()
            let revision = pdf.revision
            for n in first...end {
                try Task.checkCancellation()
                guard pdf.revision == revision, let source = pdf.session.searchSource(at: n - 1) else {
                    throw WorkspaceError("读取期间文档已更改。")
                }
                var text = name == "run_ocr_on_pages" ? "" : try await worker.knowledgeText(source)
                if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    text = try await worker.recognize(source).map(\.text).joined(separator: "\n")
                }
                try Task.checkCancellation()
                parts.append("Page \(n)\n\(text.isEmpty ? "[No text layer]" : text)")
            }
            guard pdf.revision == revision else { throw WorkspaceError("读取期间文档已更改。") }
            return try result(parts.joined(separator: "\n\n"), "已读取第 \(first)–\(end) 页", pdf.page(first))
        case "search_in_pdf":
            guard let query = args.query, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw WorkspaceError("请输入搜索文字。") }
            let worker = PageWorker()
            let revision = pdf.revision
            var found: [[String: Any]] = []
            var firstPage: PDFPage?
            var firstRect: CGRect?
            for index in 0..<pdf.count {
                try Task.checkCancellation()
                guard pdf.revision == revision else { throw WorkspaceError("查询期间文档已更改。") }
                guard let source = pdf.session.searchSource(at: index) else { continue }
                let text = try await worker.knowledgeText(source)
                let string = text as NSString
                let ranges = PDFController.ranges(of: query, in: text)
                if let hit = ranges.first {
                    let start = max(0, hit.location - 48)
                    let end = min(string.length, NSMaxRange(hit) + 64)
                    found.append(["page": index + 1, "matches": ranges.count, "snippet": string.substring(with: NSRange(location: start, length: end - start))])
                    if firstPage == nil {
                        let page = try pdf.page(index + 1)
                        firstPage = page
                        firstRect = page.selection(for: hit)?.bounds(for: page)
                    }
                }
                if found.count == 60 { break }
            }
            guard pdf.revision == revision else { throw WorkspaceError("查询期间文档已更改。") }
            if found.isEmpty && !pdf.hasTextLayer {
                return try result(
                    json(["matches": [] as [Any], "has_text_layer": false,
                          "hint": "This PDF has no searchable text layer. Use run_ocr_on_pages or read_page_text to read scanned pages."]),
                    "文档无文字层（可 OCR 识别）", visible)
            }
            return try result(json(found), "已搜索 · \(found.count) 页匹配", firstPage ?? visible, rect: firstRect)
        case "jump_to_page", "highlight_passage", "add_page_note":
            guard let n = args.page_number else { throw WorkspaceError("缺少页码。") }
            let page = try pdf.page(n)
            if name == "jump_to_page" {
                pdf.jump(page)
                return result("Showing page \(n).", "已跳转至第 \(n) 页", page)
            }
            if name == "highlight_passage" {
                guard let color = Ink(rawValue: args.color ?? "") else { throw WorkspaceError("高亮颜色无效。") }
                return try stagedResult([pdf.proposedMarkup(pageNumber: n, quote: args.exact_quote ?? "",
                                                            kind: .highlight, ink: color, comment: args.comment)])
            }
            guard let x = args.x_ratio, let y = args.y_ratio else { throw WorkspaceError("缺少便签坐标。") }
            return try stagedResult([proposedNote(number: n, x: x, y: y, text: args.note_text ?? "",
                                                 visual: args.coordinate_space == "visual_crop")])
        case "organize_pages":
            guard let op = args.operation, let numbers = args.page_numbers, let first = numbers.sorted().first else { throw WorkspaceError("请选择页面。") }
            guard Set(numbers).count == numbers.count, pdf.document.allowsDocumentAssembly else {
                throw WorkspaceError("请选择可编辑且互不重复的页面。")
            }
            let firstPage = try pdf.page(first)
            _ = try numbers.map(pdf.page)
            if op == "move" {
                guard let destination = args.destination_page, (1...(pdf.count - numbers.count + 1)).contains(destination)
                else { throw WorkspaceError("目标页码超出可移动范围。") }
            }
            if op == "delete" {
                guard Set(numbers).count < pdf.count else { throw WorkspaceError("请至少保留一页。") }
                let revision = pdf.revision
                guard await approval(.deletePages(numbers)) else { try Task.checkCancellation(); return result("User declined deletion.", "已取消删除", visible) }
                try Task.checkCancellation()
                guard pdf.revision == revision else { throw WorkspaceError("确认期间文档已更改，请重新选择要删除的页面。") }
            }
            let action = ["rotate_cw": "右旋", "rotate_ccw": "左旋", "move": "移动", "delete": "删除"][op] ?? "整理"
            let title = action + "第 " + numbers.sorted().prefix(18).map(String.init).joined(separator: "、") + (numbers.count > 18 ? " 等页" : " 页")
            return try stagedResult([.init(pageNumber: first, anchorRect: firstPage.bounds(for: .cropBox), rationale: title,
                                           kind: .organize(operation: op, pages: numbers, destination: args.destination_page))])
        default: throw WorkspaceError("无法识别此工具。")
        }
    }
}

