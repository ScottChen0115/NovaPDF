import Foundation
import PDFKit

extension ToolSchema {
    static let tableExtraction = Self(
        "extract_tables_from_pages",
        "Read only sanitized structured tables, with page and table citations. Specify up to 16 pages per call; narrow the range or continue the indicated table when a response is paginated.",
        [
            "page_range": .init("string", "One-based pages such as 2, 4-8. Defaults to the current page."),
            "format": .init("string", "Structured table rendering format, defaults to markdown.", values: ["markdown", "csv"]),
            "table_number": .init("integer", "Optional one-based table on one specific page."),
            "row_offset": .init("integer", "Optional count of leading rows to skip when fetching one table.")
        ], optional: ["page_range", "format", "table_number", "row_offset"])
}

enum TableExtractionFormat: String, Sendable {
    case markdown, csv

    func render(_ grid: TableGrid) -> String {
        switch self {
        case .markdown: grid.toMarkdown()
        case .csv: grid.toCSV()
        }
    }
}

struct TableExtractionEntry: Codable {
    let pageNumber: Int
    let tableNumber: Int
    let citation: String
    let bounds: CGRect
    let totalRows: Int
    let rowOffset: Int
    let columnCount: Int
    let nextRowOffset: Int?
    let data: String
}

struct TableExtractionResponse: Codable {
    let format: String
    let scannedPages: [Int]
    let tables: [TableExtractionEntry]
    let incomplete: String?
}

extension PDFToolExecutor {
    func extractTables(_ args: ToolArguments) async throws -> ToolResult {
        let revision = pdf.revision
        func checkDocument() throws {
            try Task.checkCancellation()
            guard !pdf.sessionClosed, !pdf.isLocked, pdf.document.allowsCopying, revision == pdf.revision else {
                throw WorkspaceError("文档限制提取或已更改，请重新发起表格提取。")
            }
        }
        try checkDocument()
        let pages = try args.page_range.map { expression in
            Array(Set(try PageRange.parseGroups(expression, limit: pdf.count).flatMap { $0 })).sorted()
        } ?? [pdf.pageNumber]
        guard !pages.isEmpty, pages.count <= 16 else { throw WorkspaceError("每次提取最多 16 页，请分批指定页码范围。") }
        let onlyTable = args.table_number
        let offset = args.row_offset ?? 0
        guard offset >= 0, offset == 0 || onlyTable != nil,
              onlyTable.map({ $0 > 0 && pages.count == 1 }) ?? true else {
            throw WorkspaceError("指定表格编号时必须同时指定唯一一页；行偏移仅适用于单表。")
        }
        let format = args.format.flatMap(TableExtractionFormat.init(rawValue:)) ?? .markdown
        var results = [TableExtractionEntry]()
        var scanned = [Int]()
        var incomplete: String?
        var projectedBytes = 0
        let limit = 12_400
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        scan: for pageNumber in pages {
            try checkDocument()
            let layout = try await pdf.pageLayout(pageNumber)
            try checkDocument()
            scanned.append(pageNumber)
            let tables = layout.blocks.filter { $0.table != nil }
            if let onlyTable, onlyTable > tables.count { throw WorkspaceError("第 \(pageNumber) 页未找到表格 \(onlyTable)。") }
            for (index, block) in tables.enumerated() {
                let tableNumber = index + 1
                guard onlyTable == nil || tableNumber == onlyTable, let grid = block.table else { continue }
                let start = onlyTable != nil ? offset : 0
                guard start < grid.rowCount else { throw WorkspaceError("表格行偏移超出范围。") }
                func entry(_ rows: Int) -> TableExtractionEntry {
                    let end = start + rows
                    let slice = grid.extractionSlice(from: start, through: end)
                    return .init(pageNumber: pageNumber, tableNumber: tableNumber, citation: "[p.\(pageNumber)]",
                                 bounds: block.bounds, totalRows: grid.rowCount, rowOffset: start, columnCount: grid.colCount,
                                 nextRowOffset: end < grid.rowCount ? end : nil, data: format.render(slice))
                }
                // Find the largest whole-row slice under the context budget;
                // never truncate CSV cells at arbitrary bytes or break escaping.
                var low = 1
                var high = grid.rowCount - start
                var best: (entry: TableExtractionEntry, size: Int)?
                while low <= high {
                    let count = low + (high - low) / 2
                    let record = entry(count)
                    let size = try encoder.encode(record).count
                    if projectedBytes + size <= limit {
                        best = (record, size)
                        low = count + 1
                    } else { high = count - 1 }
                }
                guard let best else {
                    incomplete = projectedBytes == 0
                        ? "第 \(pageNumber) 页表格 \(tableNumber) 的单行超过工具上下文上限；请在页面悬浮工具栏导出完整 CSV。"
                        : "结果达到长度上限。继续时使用 page_range=\(pageNumber)、table_number=\(tableNumber)、row_offset=\(start)。"
                    break scan
                }
                results.append(best.entry)
                projectedBytes += best.size
                if let next = best.entry.nextRowOffset {
                    incomplete = "第 \(pageNumber) 页表格 \(tableNumber) 尚有行未读取。继续时使用 page_range=\(pageNumber)、table_number=\(tableNumber)、row_offset=\(next)。"
                    break scan
                }
            }
        }
        try checkDocument()
        let first = try results.first.map { result -> (PDFPage, CGRect) in
            let page = try pdf.page(result.pageNumber)
            let geometry = try PageGeometryEngine(page)
            return (page, result.bounds.applying(geometry.visualToPage).standardized)
        }
        let response = TableExtractionResponse(format: format.rawValue, scannedPages: scanned, tables: results, incomplete: incomplete)
        let title = results.isEmpty ? "未提取到表格" : "已提取 \(results.count) 个表格片段"
        return .init(content: String(decoding: try encoder.encode(response), as: UTF8.self),
                     pill: .init(title: title, page: first?.0 ?? pdf.view.currentPage, rect: first?.1))
    }
}

extension TableGrid {
    /// Rebase rows for a transport page, preserving the canonical column
    /// count and the original cell values. Continuation chunks may repeat
    /// Markdown's unavoidable local header, so offset is explicit metadata.
    func extractionSlice(from start: Int, through end: Int) -> Self {
        if start == 0, end == rowCount { return self }
        return .init(rowCount: end - start, colCount: colCount, cells: cells.compactMap { cell in
            guard cell.row >= start, cell.row < end else { return nil }
            return .init(row: cell.row - start, col: cell.col, rowSpan: min(cell.rowSpan, end - cell.row),
                         colSpan: cell.colSpan, bounds: cell.bounds, text: cell.text)
        })
    }
}
