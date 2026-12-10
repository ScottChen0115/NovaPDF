import AppKit
import PDFKit

enum LayoutBlockKind: String, Codable, Sendable {
    case heading, paragraph, listItem, table, figure, formula, headerFooter
}

/// All boxes use the normalized, rotated, top-left visible crop space.
struct TableCell: Codable, Equatable, Sendable {
    let row: Int
    let col: Int
    let rowSpan: Int
    let colSpan: Int
    let bounds: CGRect
    let text: String
}

struct TableGrid: Codable, Equatable, Sendable {
    let rowCount: Int
    let colCount: Int
    let cells: [TableCell]

    private var matrix: [[String]] {
        guard rowCount > 0, colCount > 0 else { return [] }
        var result = Array(repeating: Array(repeating: "", count: colCount), count: rowCount)
        for cell in cells where result.indices.contains(cell.row) && (0..<colCount).contains(cell.col) {
            result[cell.row][cell.col] = cell.text
        }
        return result
    }

    func toMarkdown() -> String {
        func escaped(_ value: String) -> String {
            value.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "|", with: "\\|")
                .replacingOccurrences(of: "\r\n", with: "<br>")
                .replacingOccurrences(of: "\r", with: "<br>")
                .replacingOccurrences(of: "\n", with: "<br>")
        }
        let rows = matrix.map { "| " + $0.map(escaped).joined(separator: " | ") + " |" }
        guard let first = rows.first else { return "" }
        let separator = "| " + Array(repeating: "---", count: colCount).joined(separator: " | ") + " |"
        return ([first, separator] + rows.dropFirst()).joined(separator: "\n")
    }

    func toCSV() -> String {
        matrix.map { row in
            row.map { value in
                value.contains(where: { $0 == "," || $0 == "\"" || $0.isNewline })
                    ? "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : value
            }.joined(separator: ",")
        }.joined(separator: "\r\n")
    }
}

struct LayoutBlock: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let pageNumber: Int
    let readingOrder: Int
    let kind: LayoutBlockKind
    let bounds: CGRect
    let lineRects: [CGRect]
    let text: String
    let table: TableGrid?
}

struct PageLayoutAST: Codable, Equatable, Sendable {
    let pageNumber: Int
    let blocks: [LayoutBlock]
}

struct LayoutLine: Equatable, Sendable {
    let text: String
    let bounds: CGRect
    let fontSize: CGFloat?
    let bold: Bool

    init(text: String, bounds: CGRect, fontSize: CGFloat? = nil, bold: Bool = false) {
        self.text = text
        self.bounds = bounds
        self.fontSize = fontSize
        self.bold = bold
    }
}

enum PageLayoutAnalyzer {
    private static let unitCrop = CGRect(x: 0, y: 0, width: 1, height: 1)
    private struct Draft {
        let kind: LayoutBlockKind
        let lines: [LayoutLine]
        let table: TableGrid?
        var bounds: CGRect { lines.reduce(CGRect.null) { $0.union($1.bounds) } }
    }

    /// Synchronous single-page routine for actions already isolated to the main actor.
    /// Only the value-type AST can leave the actor that owns the PDFKit page.
    static func vectorPage(_ page: PDFPage, pageNumber: Int, marginSignatures: Set<String> = []) throws -> PageLayoutAST {
        analyze(pageNumber: pageNumber, lines: try vectorLines(page), marginSignatures: marginSignatures)
    }

    static func vectorLines(_ page: PDFPage, marginsOnly: Bool = false) throws -> [LayoutLine] {
        let geometry = try PageGeometryEngine(page)
        let covers = protection(on: page)
        var glyphBoxes: [CGRect]?
        func glyphs() throws -> [CGRect] {
            if let glyphBoxes { return glyphBoxes }
            let result = try physicalGlyphBoxes(page, geometry: geometry)
            glyphBoxes = result
            return result
        }
        let regions = marginsOnly
            ? [CGRect(x: 0, y: 0, width: 1, height: 0.07), CGRect(x: 0, y: 0.93, width: 1, height: 0.07)]
                .map { $0.applying(geometry.visualToPage).standardized.intersection(geometry.crop) }
            : [geometry.crop]
        let selections = regions.flatMap { page.selection(for: $0)?.selectionsByLine() ?? [] }
        var lines = [LayoutLine]()
        for selection in selections {
            try Task.checkCancellation()
            let native = selection.bounds(for: page).standardized
            guard let box = visible(native, geometry: geometry), !marginsOnly || isMargin(box) else { continue }
            let overlaps = covers.filter { $0.rect.intersects(native) }
            if !overlaps.isEmpty {
                if overlaps.contains(where: { $0.redaction }) { lines.append(.init(text: "[已脱敏]", bounds: box)) }
                continue
            }
            // PDFKit can return the full string for a clipped selection. Do not
            // emit words whose geometry includes anything outside the crop.
            guard geometry.crop.contains(native) else { continue }
            let attributes = selection.attributedString.flatMap { $0.length > 0 ? $0.attributes(at: 0, effectiveRange: nil) : nil }
            let font = attributes?[.font] as? NSFont
            let bold = font?.fontDescriptor.symbolicTraits.contains(.bold) ?? false
            let fallback = (selection.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !fallback.isEmpty else { continue }
            if marginsOnly {
                lines.append(.init(text: fallback, bounds: box, fontSize: font?.pointSize, bold: bold))
            } else {
                let fragments: [LayoutLine]
                if box.width > 0.16 {
                    let row = try glyphs().filter { item in
                        abs(item.midY - box.midY) <= max(0.007, box.height * 0.55) &&
                        item.midX >= box.minX - 0.001 && item.midX <= box.maxX + 0.001
                    }
                    fragments = geometricFragments(row, page: page, geometry: geometry,
                                                   typicalHeight: box.height, covers: covers)
                } else { fragments = [] }
                if fragments.count > 1 {
                    lines += fragments.map { .init(text: $0.text, bounds: $0.bounds, fontSize: font?.pointSize, bold: bold) }
                } else {
                    lines.append(.init(text: fallback, bounds: box, fontSize: font?.pointSize, bold: bold))
                }
            }
        }
        if !marginsOnly {
            for annotation in page.annotations where annotation.type == "FreeText"
                && !["redaction", "mask", "watermark", "folio"].contains(annotation.novaRole ?? "")
            {
                let rect = annotation.bounds.standardized
                guard geometry.crop.contains(rect), !covers.contains(where: { $0.redaction && $0.rect.intersects(rect) }),
                      let box = visible(rect, geometry: geometry),
                      let text = annotation.contents?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { continue }
                lines.append(.init(text: text, bounds: box, fontSize: annotation.font?.pointSize))
            }
            // Text-free or unresolvable protected geometry still has an explicit placeholder.
            for cover in covers where cover.redaction {
                guard let box = visible(cover.rect, geometry: geometry),
                      !lines.contains(where: { $0.text == "[已脱敏]" && $0.bounds.intersects(box) }) else { continue }
                lines.append(.init(text: "[已脱敏]", bounds: box))
            }
        }
        // PDFKit may collapse several text runs into a single visual line or
        // return fragment ranges in extraction order. A geometry-only second
        // pass recovers the missing cell tracks without changing ordinary text.
        if !marginsOnly, covers.isEmpty, lines.count >= 2 {
            let height = median(lines.map { $0.bounds.height }, fallback: 0.018)
            let recognized = tables(in: lines, typicalHeight: height).map(\.bounds)
            if recognized.isEmpty, lines.contains(where: { $0.bounds.width > 0.22 }) {
                let recovered = geometricRows(try glyphs(), typicalHeight: height).flatMap {
                    geometricFragments($0, page: page, geometry: geometry, typicalHeight: height, covers: covers)
                }
                let candidates = tables(in: recovered, typicalHeight: height)
                for table in candidates {
                    let footprint = table.bounds.insetBy(dx: -0.005, dy: -0.004)
                    lines.removeAll { footprint.contains(CGPoint(x: $0.bounds.midX, y: $0.bounds.midY)) }
                    lines += table.lines
                }
            }
        }
        return Array(Set(lines.map(LineValue.init)).map(\.line)).sorted(by: lineOrder)
    }

    // Include geometry in deduplication: repeated words in different columns are meaningful.
    private struct LineValue: Hashable {
        let line: LayoutLine
        init(_ line: LayoutLine) { self.line = line }
        static func == (a: Self, b: Self) -> Bool { a.line == b.line }
        func hash(into hasher: inout Hasher) {
            hasher.combine(line.text)
            hasher.combine(line.bounds.minX); hasher.combine(line.bounds.minY)
            hasher.combine(line.bounds.width); hasher.combine(line.bounds.height)
            hasher.combine(line.fontSize); hasher.combine(line.bold)
        }
    }

    private static func protection(on page: PDFPage) -> [(rect: CGRect, redaction: Bool)] {
        page.annotations.filter { $0.isRedaction || $0.novaRole == "mask" }
            .map { ($0.bounds.standardized.insetBy(dx: -1.5, dy: -1.5), $0.isRedaction) }
    }

    static func recognizedLines(_ lines: [OCRLine], on page: PDFPage) throws -> [LayoutLine] {
        let geometry = try PageGeometryEngine(page)
        let covers = protection(on: page)
        return lines.compactMap { line in
            guard geometry.crop.insetBy(dx: -0.01, dy: -0.01).contains(line.bounds.standardized),
                  let box = visible(line.bounds, geometry: geometry) else { return nil }
            let matches = covers.filter { $0.rect.intersects(line.bounds) }
            if matches.contains(where: { $0.redaction }) { return .init(text: "[已脱敏]", bounds: box) }
            guard matches.isEmpty else { return nil }
            return .init(text: line.text, bounds: box)
        }
    }

    static func marginSignature(_ line: LayoutLine) -> String? {
        guard isMargin(line.bounds), line.text.count <= 120, !line.text.contains("[已脱敏]") else { return nil }
        let edge = line.bounds.midY < 0.5 ? "top:" : "bottom:"
        let text = line.text.lowercased().replacingOccurrences(of: #"\d+"#, with: "#", options: .regularExpression)
        return edge + text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func analyze(pageNumber: Int, lines: [LayoutLine], marginSignatures: Set<String> = []) -> PageLayoutAST {
        let lines = lines.filter { !$0.text.isEmpty && !$0.bounds.isEmpty && !$0.bounds.isInfinite }.sorted(by: lineOrder)
        let margins = lines.filter { line in
            guard let signature = marginSignature(line) else { return false }
            let sharesRow = lines.contains {
                $0 != line && abs($0.bounds.midY - line.bounds.midY) < max(0.006, min($0.bounds.height, line.bounds.height) / 2)
            }
            return !sharesRow && (marginSignatures.contains(signature) || isPageNumber(line.text))
        }
        let body = lines.filter { !margins.contains($0) }
        let typicalSize = median(body.compactMap(\.fontSize), fallback: 11)
        let typicalHeight = median(body.map { $0.bounds.height }, fallback: 0.018)
        let tableDrafts = tables(in: body, typicalHeight: typicalHeight)
        let skip = tableDrafts.flatMap(\.lines)
        let remaining = body.filter { !skip.contains($0) }
        let special = tableDrafts + remaining.filter {
            classify($0, typicalSize: typicalSize, typicalHeight: typicalHeight) == .heading && $0.bounds.width > 0.43
        }.map { Draft(kind: .heading, lines: [$0], table: nil) }
        let columns = remaining.filter { line in !special.contains { $0.lines.contains(line) } }
        var result = [Draft]()
        var pending = columns
        for separator in special.sorted(by: { $0.bounds.midY < $1.bounds.midY }) {
            // A narrow table is not a full-width heading; still retain its row sequence
            // as one block. Neighboring lines are ordered by the same local separator.
            let preceding = pending.filter { $0.bounds.midY < separator.bounds.midY }
            result += columnDrafts(preceding, typicalSize: typicalSize, typicalHeight: typicalHeight)
            result.append(separator)
            pending.removeAll { $0.bounds.midY < separator.bounds.midY }
        }
        result += columnDrafts(pending, typicalSize: typicalSize, typicalHeight: typicalHeight)
        let top = margins.filter { $0.bounds.midY < 0.5 }.map { Draft(kind: .headerFooter, lines: [$0], table: nil) }
        let bottom = margins.filter { $0.bounds.midY >= 0.5 }.map { Draft(kind: .headerFooter, lines: [$0], table: nil) }
        let blocks = (top + result + bottom).enumerated().map { index, draft in
            LayoutBlock(id: UUID(), pageNumber: pageNumber, readingOrder: index, kind: draft.kind,
                        bounds: draft.bounds, lineRects: draft.lines.map(\.bounds),
                        text: draft.table?.toMarkdown() ?? draft.lines.map(\.text).joined(separator: " "), table: draft.table)
        }
        return PageLayoutAST(pageNumber: pageNumber, blocks: blocks)
    }

    private static func isMargin(_ box: CGRect) -> Bool { box.midY < 0.07 || box.midY > 0.93 }

    private static func isPageNumber(_ text: String) -> Bool {
        text.range(of: #"(?i)^\s*(?:(?:page|p\.?)\s*)?(?:[0-9]{1,5}|[ivxlcdm]{1,7})(?:\s*/\s*[0-9]{1,5})?\s*$"#,
                   options: .regularExpression) != nil
    }

    private static func visible(_ rect: CGRect, geometry: PageGeometryEngine) -> CGRect? {
        guard !rect.isNull, !rect.isEmpty, !rect.isInfinite else { return nil }
        let box = rect.applying(geometry.pageToVisual).standardized.intersection(unitCrop)
        return box.isEmpty || box.isInfinite ? nil : box
    }

    private static func lineOrder(_ a: LayoutLine, _ b: LayoutLine) -> Bool {
        if a.bounds.midY != b.bounds.midY { return a.bounds.midY < b.bounds.midY }
        if a.bounds.minX != b.bounds.minX { return a.bounds.minX < b.bounds.minX }
        return a.text < b.text
    }

    /// PDFKit indexes glyph geometry differently from its synthesized string,
    /// notably around line breaks and synthetic spaces. Never slice a PDF
    /// page's string using a character bounds index. Use geometry first, then
    /// ask PDFKit for text only in the recovered, safe physical band.
    private static func physicalGlyphBoxes(_ page: PDFPage, geometry: PageGeometryEngine) throws -> [CGRect] {
        let count = page.numberOfCharacters
        guard count > 0, count <= 32_000 else { return [] }
        var boxes = [CGRect]()
        for index in 0..<count {
            if index.isMultiple(of: 64) { try Task.checkCancellation() }
            let native = page.characterBounds(at: index).standardized
            guard geometry.crop.contains(native), let box = visible(native, geometry: geometry) else { continue }
            let width = box.width * geometry.displayedSize.width
            let height = box.height * geometry.displayedSize.height
            // PDFKit also exposes long synthetic blank rectangles between
            // separate columns. Treat them as gaps, not as glyphs to bridge.
            guard width <= max(24, height * 2.55) else { continue }
            boxes.append(box)
        }
        return boxes
    }

    private static func geometricRows(_ boxes: [CGRect], typicalHeight: CGFloat) -> [[CGRect]] {
        let sorted = boxes.sorted { a, b in a.midY == b.midY ? a.minX < b.minX : a.midY < b.midY }
        let tolerance = max(0.0035, typicalHeight * 0.50)
        var rows = [[CGRect]]()
        for box in sorted {
            if let last = rows.last, let first = last.first, abs(box.midY - first.midY) <= tolerance {
                rows[rows.count - 1].append(box)
            } else { rows.append([box]) }
        }
        return rows
    }

    private static func geometricFragments(_ glyphs: [CGRect], page: PDFPage, geometry: PageGeometryEngine,
                                           typicalHeight: CGFloat, covers: [(rect: CGRect, redaction: Bool)]) -> [LayoutLine] {
        let glyphs = glyphs.sorted { $0.minX == $1.minX ? $0.midY < $1.midY : $0.minX < $1.minX }
        let cellGap = max(0.021, typicalHeight * 1.22)
        var groups = [CGRect]()
        var current = CGRect.null
        for box in glyphs {
            if !current.isNull && box.minX - current.maxX > cellGap {
                groups.append(current)
                current = .null
            }
            current = current.union(box)
        }
        if !current.isNull { groups.append(current) }
        return groups.enumerated().compactMap { index, box in
            let native = box.applying(geometry.visualToPage).standardized
            let query = native.insetBy(dx: -1, dy: -1).intersection(geometry.crop)
            guard !query.isEmpty, !covers.contains(where: { $0.rect.intersects(query) }),
                  let selection = page.selection(for: query) else { return nil }
            let selectionBounds = selection.bounds(for: page).standardized
            guard geometry.crop.contains(selectionBounds), let selectedBox = visible(selectionBounds, geometry: geometry),
                  !covers.contains(where: { $0.rect.intersects(selectionBounds) }) else { return nil }
            let size = geometry.displayedSize
            let lineHeight = box.height * size.height
            let leftGap = index > 0 ? box.minX - groups[index - 1].maxX : CGFloat.infinity
            let rightGap = index + 1 < groups.count ? groups[index + 1].minX - box.maxX : CGFloat.infinity
            let xPadding = min(max(2.3, lineHeight * 0.20) / size.width, min(leftGap, rightGap) / 2)
            let yPadding = max(3, lineHeight * 0.28) / size.height
            // A selection reports full font metrics, not the ink box. Tolerate
            // ascenders/descenders but never let horizontal tolerance reach
            // an adjacent cell. Exact crop and protected bounds remain guards.
            guard box.insetBy(dx: -xPadding, dy: -yPadding).contains(selectedBox),
                  let text = selection.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty, !text.contains("\n"), !text.contains("\r") else { return nil }
            return LayoutLine(text: text, bounds: box)
        }
    }

    private static func classify(_ line: LayoutLine, typicalSize: CGFloat, typicalHeight: CGFloat) -> LayoutBlockKind {
        if line.text == "[已脱敏]" { return .paragraph }
        if line.text.range(of: #"(?i)^\s*(figure\s*\d+|fig\.\s*\d+|图\s*\d+)[.:：\s]"#, options: .regularExpression) != nil { return .figure }
        if line.text.range(of: #"^\s*(?:[•●▪◦]|[-–]\s|\(?\d{1,3}[.)、]\s+)"#, options: .regularExpression) != nil { return .listItem }
        let symbols = line.text.filter { "∑∫√≤≥±∂∇=∞≈∏∈∀∃".contains($0) }.count
        if symbols >= 2 || (symbols == 1 && line.text.count < 48 && !line.text.contains("。")) { return .formula }
        let ratio = (line.fontSize ?? typicalSize) / max(1, typicalSize)
        if line.text.count < 135 && (ratio >= 1.23 || (line.bold && ratio >= 1.07) || line.bounds.height > typicalHeight * 1.55) {
            return .heading
        }
        return .paragraph
    }

    private static func median(_ series: [CGFloat], fallback: CGFloat) -> CGFloat {
        guard !series.isEmpty else { return fallback }
        return series.sorted()[series.count / 2]
    }

    /// Occupancy valleys robust to centered headers and wide isolates. Require
    /// both lanes, a stable width and meaningful vertical coexistence.
    private static func gutter(in lines: [LayoutLine], typicalHeight: CGFloat) -> CGFloat? {
        guard lines.count >= 4 else { return nil }
        let bounds = lines.reduce(CGRect.null) { $0.union($1.bounds) }
        guard bounds.width > 0.23 else { return nil }
        let candidates = lines.flatMap { [$0.bounds.minX, $0.bounds.maxX] }.sorted()
        var best: (position: CGFloat, score: CGFloat)?
        for pair in zip(candidates, candidates.dropFirst()) {
            let width = pair.1 - pair.0
            guard width > max(0.024, typicalHeight * 1.50) else { continue }
            let cut = (pair.0 + pair.1) / 2
            guard cut > bounds.minX + bounds.width * 0.22, cut < bounds.maxX - bounds.width * 0.18 else { continue }
            let left = lines.filter { $0.bounds.maxX <= cut }
            let right = lines.filter { $0.bounds.minX >= cut }
            guard left.count >= 2, right.count >= 2, left.count + right.count >= lines.count * 3 / 4 else { continue }
            let l = left.reduce(CGRect.null) { $0.union($1.bounds) }
            let r = right.reduce(CGRect.null) { $0.union($1.bounds) }
            let coexist = min(l.maxY, r.maxY) - max(l.minY, r.minY)
            guard coexist > typicalHeight else { continue }
            let score = width * CGFloat(min(left.count, right.count)) * coexist / CGFloat(lines.count)
            if score > (best?.score ?? 0) { best = (cut, score) }
        }
        return best?.position
    }

    private static func columnDrafts(_ lines: [LayoutLine], typicalSize: CGFloat, typicalHeight: CGFloat, depth: Int = 0) -> [Draft] {
        let sorted = lines.sorted(by: lineOrder)
        if depth < 4, let cut = gutter(in: sorted, typicalHeight: typicalHeight) {
            let spanning = sorted.filter { $0.bounds.minX < cut && $0.bounds.maxX > cut }
            if !spanning.isEmpty {
                var pending = sorted.filter { !spanning.contains($0) }
                var drafts = [Draft]()
                for line in spanning {
                    let before = pending.filter { $0.bounds.midY < line.bounds.midY }
                    drafts += columnDrafts(before, typicalSize: typicalSize, typicalHeight: typicalHeight, depth: depth + 1)
                    drafts.append(.init(kind: classify(line, typicalSize: typicalSize, typicalHeight: typicalHeight), lines: [line], table: nil))
                    pending.removeAll { $0.bounds.midY < line.bounds.midY }
                }
                return drafts + columnDrafts(pending, typicalSize: typicalSize, typicalHeight: typicalHeight, depth: depth + 1)
            }
            return columnDrafts(sorted.filter { $0.bounds.maxX <= cut }, typicalSize: typicalSize, typicalHeight: typicalHeight, depth: depth + 1)
                 + columnDrafts(sorted.filter { $0.bounds.minX >= cut }, typicalSize: typicalSize, typicalHeight: typicalHeight, depth: depth + 1)
        }
        let distances = zip(sorted, sorted.dropFirst()).map { $1.bounds.midY - $0.bounds.midY }
            .filter { $0 > typicalHeight * 0.5 && $0 < typicalHeight * 3.5 }
        let leading = median(distances, fallback: typicalHeight * 1.3)
        var groups = [Draft]()
        for line in sorted {
            let kind = classify(line, typicalSize: typicalSize, typicalHeight: typicalHeight)
            if kind == .paragraph, let tail = groups.last, tail.kind == .paragraph, let previous = tail.lines.last,
               line.bounds.midY - previous.bounds.midY > typicalHeight * 0.45,
               line.bounds.midY - previous.bounds.midY < leading * 1.45,
               abs(line.bounds.minX - tail.lines[0].bounds.minX) < max(0.018, typicalHeight * 0.90),
               !previous.text.hasSuffix("[已脱敏]"), line.text != "[已脱敏]" {
                groups[groups.count - 1] = .init(kind: kind, lines: tail.lines + [line], table: nil)
            } else { groups.append(.init(kind: kind, lines: [line], table: nil)) }
        }
        return groups
    }

    private static func tables(in lines: [LayoutLine], typicalHeight: CGFloat) -> [Draft] {
        var rows = [[LayoutLine]]()
        for line in lines where line.text != "[已脱敏]" {
            if let row = rows.last, let first = row.first,
               abs(line.bounds.midY - first.bounds.midY) <= max(0.005, typicalHeight * 0.48) {
                rows[rows.count - 1].append(line)
            } else { rows.append([line]) }
        }
        rows = rows.map { $0.sorted { $0.bounds.minX < $1.bounds.minX } }
        var group = [[LayoutLine]]()
        var drafts = [Draft]()
        func eligible(_ row: [LayoutLine]) -> Bool {
            row.count >= 2 && row.count <= 24 && zip(row, row.dropFirst()).allSatisfy {
                $1.bounds.minX - $0.bounds.maxX > 0.012
            }
        }
        func flush() {
            defer { group.removeAll(keepingCapacity: true) }
            guard let header = group.first, group.count >= 2 else { return }
            let all = group.flatMap { $0 }
            let numeric = all.filter {
                $0.text.range(of: #"^\s*[+$€£¥-]?\s*\d[\d,.% ]*\s*$"#, options: .regularExpression) != nil
            }.count
            let proportion = Double(numeric) / Double(all.count)
            guard proportion >= 0.18 || all.allSatisfy({ $0.text.count <= 18 && $0.bounds.width <= 0.20 }) else { return }
            let cells = group.enumerated().flatMap { row, fragments in
                fragments.enumerated().map { column, fragment in
                    TableCell(row: row, col: column, rowSpan: 1, colSpan: 1, bounds: fragment.bounds, text: fragment.text)
                }
            }
            drafts.append(.init(kind: .table, lines: all,
                                table: .init(rowCount: group.count, colCount: header.count, cells: cells)))
        }
        for row in rows {
            guard eligible(row) else { flush(); continue }
            if let first = group.first, let previous = group.last,
               first.count != row.count || row[0].bounds.midY - previous[0].bounds.midY > max(0.043, typicalHeight * 3.2)
                 || !zip(first, row).allSatisfy({ head, next in
                    abs(head.bounds.minX - next.bounds.minX) < 0.025 || abs(head.bounds.maxX - next.bounds.maxX) < 0.025
                 }) { flush() }
            group.append(row)
        }
        flush()
        return drafts
    }
}
