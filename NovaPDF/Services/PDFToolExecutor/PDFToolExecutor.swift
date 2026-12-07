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

    init(pdf: PDFController, confirm: @escaping ([Int]) async -> Bool) {
        self.init(pdf: pdf, configuration: nil) { approval in
            if case .deletePages(let pages) = approval { return await confirm(pages) }
            return false
        }
    }
    init(pdf: PDFController, configuration: APIConfiguration? = nil, approval: @escaping (PendingApproval) async -> Bool) {
        self.pdf = pdf
        self.configuration = configuration
        self.approval = approval
    }
    private func result(_ content: String, _ title: String, _ page: PDFPage?, annotation: PDFAnnotation? = nil, rect: CGRect? = nil) -> ToolResult {
        ToolResult(content: content, pill: .init(title: title, page: page, annotation: annotation, rect: rect))
    }
    private func outlineData(_ entries: [OutlineEntry]) -> [[String: Any]] {
        entries.map { entry in
            var item: [String: Any] = ["title": entry.title, "children": outlineData(entry.children ?? [])]
            item["page"] = entry.page.flatMap(pdf.number(of:))
            return item
        }
    }
    private func json(_ object: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }
    func execute(_ call: ToolCall) async throws -> ToolResult {
        try Task.checkCancellation()
        let name = call.function.name
        guard let schema = (ToolSchema.catalog + ToolSchema.knowledgeTools + [.vision]).first(where: { $0.function.name == name }) else { throw WorkspaceError("未知工具：\(name)。") }
        let args = try schema.decode(call.function.arguments)
        let visible = pdf.view.currentPage ?? pdf.document.page(at: 0)
        if ["read_page_text", "search_in_pdf", "highlight_passage", "run_ocr_on_pages", "replace_pdf_text"].contains(name), !pdf.document.allowsCopying {
            throw WorkspaceError("此文档限制文字提取。")
        }
        switch name {
        case "semantic_search_pdf", "inspect_page_visual", "mark_redactions", "edit_outline", "crop_pages":
            return try await executeIntegratedTool(name, args: args)

        case "remove_annotations":
            guard let n = args.page_number, let filter = args.filter_type_or_text else { throw WorkspaceError("缺少批注筛选条件。") }
            let changed = try pdf.clearAnnotations(pageNumber:n,filter:filter)
            let title = "已移除 \(changed) 个批注片段"
            return result(title,title,n == 0 ? visible : try pdf.page(n))
        case "replace_pdf_text":
            guard let n=args.page_number, let target=args.target_text, let text=args.new_text, let all=args.apply_all_pages else { throw WorkspaceError("缺少替换参数。") }
            let changed = try pdf.replacePDFText(pageNumber:n,target:target,replacement:text,all:all)
            let title = "已替换 \(changed) 处文字"
            return result(title,title,all ? visible : try pdf.page(n))
        case "apply_watermark","set_header_footer":
            var style = Decoration()
            let isWatermark = name == "apply_watermark"
            if isWatermark {
                guard let text=args.text, let rotation=args.rotation, let opacity=args.opacity else { throw WorkspaceError("缺少水印参数。") }
                style.text=text; style.rotation=rotation; style.opacity=opacity
            } else { style.header=args.header ?? ""; style.footer=args.footer ?? "" }
            try pdf.applyDecoration(style,role:isWatermark ? "watermark" : "folio",range:1...pdf.count,remove:args.remove == true)
            let title = (args.remove == true ? "已移除" : "已设置") + (isWatermark ? "水印" : "页眉页脚")
            return result(title,title,visible)
        case "get_pdf_overview":
            var overview: [String: Any] = [
                "file": pdf.name,
                "page_count": pdf.count,
                "current_page": pdf.pageNumber,
                "has_text_layer": pdf.hasTextLayer,
                "outline": outlineData(pdf.outline)
            ]
            if pdf.document.allowsCopying, !pdf.selectedText.isEmpty {
                overview["selected_text"] = String(pdf.selectedText.prefix(1200))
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
            let annotation: PDFAnnotation
            let title: String
            if name == "highlight_passage" {
                let selection = try pdf.exactSelection(args.exact_quote ?? "", on: page)
                guard let color = Ink(rawValue: args.color ?? ""),
                      let first = try pdf.mark(selection, type: .highlight, color: color, comment: args.comment ?? "").first else {
                    throw WorkspaceError("无法为该段文字添加高亮。")
                }
                annotation = first
                title = "已高亮第 \(n) 页引文"
            } else {
                guard let x = args.x_ratio, let y = args.y_ratio else { throw WorkspaceError("缺少便签坐标。") }
                let point = args.coordinate_space == "visual_crop"
                    ? try PageGeometryEngine(page).point(x: x, y: y)
                    : try PageGeometry.point(x: x, y: y, in: page.bounds(for: .mediaBox))
                annotation = try pdf.note(on: page, at: point, text: args.note_text ?? "", type: .text,
                                          box: args.coordinate_space == "visual_crop" ? .cropBox : .mediaBox)
                title = "已批注第 \(n) 页"
            }
            pdf.jump(page, rect: annotation.bounds)
            return result(title, title, page, annotation: annotation)
        case "organize_pages":
            guard let op = args.operation, let numbers = args.page_numbers, let first = numbers.sorted().first else { throw WorkspaceError("请选择页面。") }
            let targets = try numbers.map(pdf.page)
            if op == "delete" {
                guard Set(numbers).count < pdf.count else { throw WorkspaceError("请至少保留一页。") }
                let revision = pdf.revision
                guard await approval(.deletePages(numbers)) else { try Task.checkCancellation(); return result("User declined deletion.", "已取消删除", visible) }
                try Task.checkCancellation()
                guard pdf.revision == revision else { throw WorkspaceError("确认期间文档已更改，请重新选择要删除的页面。") }
            }
            try pdf.organize(op, numbers: numbers, destination: args.destination_page)
            let anchor = op == "delete" ? pdf.document.page(at: min(first - 1, pdf.count - 1)) : targets.first
            if let anchor { pdf.jump(anchor) }
            let action = ["rotate_cw":"右旋","rotate_ccw":"左旋","move":"移动","delete":"删除"][op] ?? "整理"
            let title = "已" + action + "第 " + numbers.map(String.init).joined(separator: "、") + " 页"
            return result(title, title, anchor)
        default: throw WorkspaceError("无法识别此工具。")
        }
    }
}

