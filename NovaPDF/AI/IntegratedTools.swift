import PDFKit

extension PDFToolExecutor {
    func executeIntegratedTool(_ name: String, args: ToolArguments) async throws -> ToolResult {
        guard !pdf.isLocked, !pdf.sessionClosed else { throw WorkspaceError("文档不可用。") }
        func status(_ title: String, page: PDFPage? = nil) -> ToolResult {
            .init(content: title, pill: .init(title: title, page: page ?? pdf.view.currentPage))
        }
        func requireCopying() throws {
            guard pdf.document.allowsCopying else { throw WorkspaceError("此文档限制内容提取。") }
        }
        func range(_ value: String?) throws -> [Int] {
            guard let value else { return Array(0..<pdf.count).map { $0 + 1 } }
            return try Set(PageRange.parseGroups(value, limit: pdf.count).flatMap { $0 }).sorted()
        }

        switch name {
        case "semantic_search_pdf":
            try requireCopying()
            let query = args.query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let top = args.top_k ?? 6
            guard !query.isEmpty, query.count <= 2_000, (1...12).contains(top) else { throw WorkspaceError("查询须为 1–2,000 字，结果数须为 1–12。") }
            let hits = try await pdf.retrieve(query, pages: range(args.page_range), top: top)
            let data = try JSONEncoder().encode(hits)
            let first = try hits.first.map { try pdf.page($0.chunk.pageNumber) }
            return .init(content: String(decoding: data, as: UTF8.self),
                         pill: .init(title: "检索到 \(hits.count) 个相关片段", page: first))
        case "inspect_page_visual":
            try requireCopying()
            guard let configuration, configuration.supportsVision else {
                return status("当前模型未开启图像输入。请改用 run_ocr_on_pages 提取扫描页文字。")
            }
            guard let number = args.page_number else { throw WorkspaceError("缺少页码。") }
            let page = try pdf.page(number)
            var crop: CGRect?
            if let c = args.visual_crop {
                guard c.count == 4, c.allSatisfy({ (0...1).contains($0) }),
                      c[2] > 0, c[3] > 0, c[0] + c[2] <= 1, c[1] + c[3] <= 1 else {
                    throw WorkspaceError("请输入有效的页面裁片比例。")
                }
                crop = CGRect(x: c[0], y: c[1], width: c[2], height: c[3])
            }
            let revision = pdf.revision
            guard await approval(.sharePageImage(page: number, region: crop != nil, host: configuration.endpoint.host ?? "")) else {
                return status("用户未同意发送页面图像。")
            }
            try ensureRevision(revision)
            guard let source = pdf.session.searchSource(at: number - 1) else { throw WorkspaceError("无法读取页面快照。") }
            let jpeg = try await PageWorker().visual(source, crop: crop)
            try ensureRevision(revision)
            return .init(content: "第 \(number) 页\(crop == nil ? "整页" : "选区")图像（不可信文档数据）。",
                         pill: .init(title: "已查看第 \(number) 页图像", page: page), jpeg: jpeg)
        case "mark_redactions":
            try requireCopying()
            try pdf.checkEditing()
            let pattern = args.query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !pattern.isEmpty, pattern.count <= 256 else { throw WorkspaceError("请输入 1–256 字的脱敏条件。") }
            let revision = pdf.revision
            let options = SearchOptions(regex: args.regex ?? false)
            let matches = try await pdf.previewRedactionMatches(pattern, options: options)
            try ensureRevision(revision)
            let hunks = try pdf.proposedRedactions(matches)
            let count = hunks.count
            guard count > 0 else { return status("未找到匹配的可选文字。") }
            if count > 50 {
                guard await approval(.markRedactions(pattern: "批量匹配", matchCount: count)) else {
                    return status("用户取消了脱敏标记。")
                }
                try ensureRevision(revision)
            }
            return try stagedResult(hunks)
        case "edit_outline":
            let path = args.path ?? []
            let number = args.page_number ?? pdf.pageNumber
            let op: OutlineDiffOp
            switch args.operation {
            case "add": op = .add(title: args.text ?? "", pageNumber: number, parentPath: path)
            case "rename" where !path.isEmpty: op = .rename(path: path, title: args.text ?? "")
            case "delete" where !path.isEmpty: op = .delete(path: path)
            default: throw WorkspaceError("请选择有效的书签操作和路径。")
            }
            guard pdf.document.allowsDocumentAssembly else { throw WorkspaceError("此文档限制目录编辑。") }
            // Validate the projected outline, including earlier pending outline suggestions.
            let pending = pdf.stagedDiff.hunks.flatMap { hunk -> [OutlineDiffOp] in
                if case .outline(let operations) = hunk.kind { return operations }
                return []
            }
            _ = try OutlineSnapshot.capture(pdf.document.outlineRoot).applying(pending + [op], in: pdf)
            let page = try pdf.page(number)
            let description: String
            switch op {
            case .add(let title, _, _): description = "添加书签：\(title)"
            case .rename(_, let title): description = "重命名书签：\(title)"
            case .delete: description = "删除目录书签"
            }
            return try stagedResult([.init(pageNumber: number, anchorRect: page.bounds(for: .cropBox),
                                           rationale: description, kind: .outline(operations: [op]))])
        case "propose_document_edits":
            try requireCopying()
            guard let edits = args.edits, (1...50).contains(edits.count) else {
                throw WorkspaceError("请提供 1–50 条有效的修改建议。")
            }
            var hunks = [ProposedHunk]()
            for edit in edits {
                try Task.checkCancellation()
                guard (1...2_000).contains(edit.exact_quote.count),
                      (edit.new_text?.count ?? 0) <= 8_000, (edit.comment?.count ?? 0) <= 4_000,
                      (edit.rationale?.count ?? 0) <= 1_000 else { throw WorkspaceError("批量建议的文本超出长度限制。") }
                let number = edit.page_number
                switch edit.kind {
                case "replace_text":
                    guard let text = edit.new_text else { throw WorkspaceError("缺少替换文字。") }
                    let found = try pdf.proposedReplacements(pageNumber: number, target: edit.exact_quote, replacement: text,
                                                             all: false, rationale: edit.rationale)
                    guard found.count == 1 else { throw WorkspaceError("引文不唯一；请提供更具体的原文。") }
                    hunks += found
                case "highlight":
                    guard let color = Ink(rawValue: edit.color ?? "yellow") else { throw WorkspaceError("高亮颜色无效。") }
                    hunks.append(try pdf.proposedMarkup(pageNumber: number, quote: edit.exact_quote,
                                                       kind: .highlight, ink: color, comment: edit.comment, rationale: edit.rationale))
                case "redaction":
                    try pdf.checkEditing()
                    let page = try pdf.page(number)
                    let selection = try pdf.exactSelection(edit.exact_quote, on: page)
                    let rects = selection.selectionsByLine().map { $0.bounds(for: page) }
                        .filter { !$0.isEmpty && !pdf.hasProtectedArea($0, on: page) }
                    guard !rects.isEmpty else { throw WorkspaceError("找不到可标记的文字。") }
                    hunks.append(.init(pageNumber: number, anchorRect: rects.reduce(.null) { $0.union($1) },
                                       rationale: "待脱敏区域", kind: .redaction(rects: rects, token: "[已脱敏]")))
                default: throw WorkspaceError("批量建议类型无效。")
                }
            }
            return try stagedResult(hunks)
        case "crop_pages":
            let pages = try range(args.page_range)
            guard !pages.isEmpty, pdf.document.allowsDocumentAssembly else { throw WorkspaceError("无法裁剪所选页面。") }
            let insets: CropInsets?
            if args.operation == "reset" { insets = nil }
            else {
                guard let i = args.insets, i.count == 4, i.allSatisfy({ $0.isFinite && $0 >= 0 }) else {
                    throw WorkspaceError("请输入上、下、左、右四个非负裁剪边距。")
                }
                insets = .init(top: i[0], bottom: i[1], left: i[2], right: i[3])
            }
            let revision = pdf.revision
            if pages.count > 5, !(await approval(.cropPages(pages: pages, insets: insets))) { return status("用户取消了页面裁剪。") }
            try ensureRevision(revision)
            guard let first = pages.first else { throw WorkspaceError("请选择页面。") }
            let page = try pdf.page(first)
            let box = try insets.map { try pdf.proposedCropBounds($0, page: page, number: first) } ?? page.bounds(for: .mediaBox)
            let title = (insets == nil ? "重置 " : "裁剪 ") + "\(pages.count) 页的可视范围"
            return try stagedResult([.init(pageNumber: first, anchorRect: box, rationale: title, kind: .crop(pages: pages, insets: insets))])
        default: throw WorkspaceError("无法识别此工具。")
        }
    }

    private func ensureRevision(_ revision: Int) throws {
        try Task.checkCancellation()
        guard !pdf.sessionClosed, pdf.revision == revision else { throw WorkspaceError("操作期间文档已改变，请重试。") }
    }
}
