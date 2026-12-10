import Foundation

/// A deterministic, read-only playbook. Only the protected layout worker's value output enters the
/// calculation. A rolling three-page window compares adjacent prose without retaining the book.
enum FinancialCrosscheck {
    enum Rating: String, Sendable { case matched = "通过", discrepancy = "疑似出入", unknown = "待核验" }
    struct Finding: Equatable, Sendable {
        let rating: Rating
        let message: String
        let pages: [Int]
    }
    struct Report: Sendable {
        let source: String
        var scanned = 0, tables = 0, omittedPreviews = 0
        var findings = [Finding](), previews = [String]()
        var totals: [Rating: Int] = [:]
        mutating func record(_ rating: Rating, _ message: String, _ pages: [Int]) {
            totals[rating, default: 0] += 1
            // Independent caps: a long run of matches must not conceal subsequent discrepancies.
            if totals[rating, default: 0] <= 80 {
                findings.append(.init(rating: rating, message: message, pages: Array(Set(pages)).sorted()))
            }
        }
        var markdown: String {
            var lines = ["## 财报与数据表勾稽", "已读取 \(scanned) 页，识别 \(tables) 张表。通过 \(totals[.matched, default: 0]) 项；疑似出入 \(totals[.discrepancy, default: 0]) 项；待核验 \(totals[.unknown, default: 0]) 项。"]
            for rating in [Rating.discrepancy, .unknown, .matched] where totals[rating, default: 0] > 0 {
                lines.append("### " + rating.rawValue)
                let group = findings.filter { $0.rating == rating }
                lines += group.map { finding in
                    "- " + finding.message + " " + finding.pages.map { "[\(source) · p.\($0)]" }.joined(separator: " ")
                }
                if totals[rating, default: 0] > group.count { lines.append("本类另有 \(totals[rating, default: 0] - group.count) 项未展开。") }
            }
            if !previews.isEmpty {
                lines += ["### 提取的表格（节选）"] + previews
                if omittedPreviews > 0 { lines.append("另有 \(omittedPreviews) 张表已扫描，未展开。") }
            }
            lines.append("只核对明确的合计、同口径数值和相邻正文的增幅；未识别、合并或缺失的单元格不按零计算。疑似出入不是审计结论。")
            return lines.joined(separator: "\n\n")
        }
    }

    @MainActor static func run(pdf: PDFController, pageRange: String?) async throws -> Report {
        let id = pdf.project.activeDocumentID, linked = pdf.project.activeDocument, revision = pdf.revision
        guard let label = WorkspaceSourceLabels(pdf: pdf).label(for: id), label.pageCount > 0 else {
            throw WorkspaceError("当前文档没有可核验页面。")
        }
        func validate() throws {
            try Task.checkCancellation()
            guard !pdf.sessionClosed, pdf.project.activeDocumentID == id, pdf.revision == revision else {
                throw WorkspaceError("核验期间文档已改变，请重新运行。")
            }
            if let id {
                guard let item = pdf.project.document(id), item.fingerprint == linked?.fingerprint,
                      item.allowsCopying else { throw WorkspaceError("关联文档已移除或不允许读取。") }
            } else if pdf.isLocked || !pdf.document.allowsCopying { throw WorkspaceError("当前文档不允许读取。") }
        }
        try validate()
        let scope = (pageRange ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let numbers = scope.isEmpty ? Array(1...label.pageCount) :
            Array(Set(try PageRange.parseGroups(scope, limit: label.pageCount).flatMap { $0 })).sorted()
        let worker = PageWorker(), checker = Worker(source: label.name)
        for number in numbers {
            try validate()
            let ast: PageLayoutAST
            do {
                if let linked {
                    guard let source = linked.source(at: number) else { throw WorkspaceError("关联页面无法读取。") }
                    ast = try await worker.layout(source, on: number)
                } else { ast = try await pdf.pageLayout(number) }
            } catch {
                try validate()
                if error is CancellationError { throw CancellationError() }
                await checker.missing(number)
                continue
            }
            try validate()
            await checker.add(ast)
        }
        let result = await checker.finish()
        try validate()
        return result
    }

    /// Also used by deterministic fixtures; no document, model or network access is needed here.
    actor Worker {
        private var report: Report
        private var prior: Page?, current: Page?
        init(source: String) { report = Report(source: source) }
        func missing(_ page: Int) { report.record(.unknown, "本页无法读取，未参与核验。", [page]) }
        func add(_ ast: PageLayoutAST) {
            report.scanned += 1
            var page = Page(number: ast.pageNumber)
            for block in ast.blocks {
                if let grid = block.table, block.kind == .table {
                    collect(grid, page: &page, report: &report)
                } else if block.kind == .paragraph || block.kind == .listItem {
                    if block.text.count > 8_000 {
                        report.record(.unknown, "超长正文块未作自动勾稽。", [ast.pageNumber]); continue
                    }
                    page.statements += sentences(block.text).filter { $0.rangeOfCharacter(from: .decimalDigits) != nil }
                }
            }
            if ast.blocks.isEmpty { report.record(.unknown, "未取得可核验的文字或表格。", [ast.pageNumber]) }
            if let current { check(current, neighbors: [prior, page].compactMap { $0 }, report: &report) }
            prior = current
            current = page
        }
        func finish() -> Report {
            if let current { check(current, neighbors: [prior].compactMap { $0 }, report: &report) }
            prior = nil; current = nil
            return report
        }
    }

    private struct Page: Sendable {
        let number: Int
        var rows = [Row](), statements = [String]()
    }
    private struct Row: Sendable {
        let label: String, page: Int, columns: [Column]
    }
    private struct Column: Sendable {
        let year: Int?, fiscal: Bool, amount: Amount?
    }
    private struct Amount: Sendable {
        let value: Decimal, unit: String, step: Decimal
        var description: String { "\(NSDecimalNumber(decimal: value).stringValue)\(unit.isEmpty ? "" : " " + unit)" }
    }
    private struct Units: Sendable {
        var kind: String?, scale: Decimal?
    }
    private static let posix = Locale(identifier: "en_US_POSIX")
    private static func regex(_ pattern: String) -> NSRegularExpression {
        // These patterns are constants compiled by the developer, never PDF text.
        do { return try NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) }
        catch { preconditionFailure("Invalid financial review grammar: \(error)") }
    }
    private static func parts(_ regex: NSRegularExpression, _ text: String) -> [String]? {
        let r = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: r) else { return nil }
        return (0..<match.numberOfRanges).map { index in
            Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
        }
    }
    private static let numeric = #"[+-]?(?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d+)?"#
    private static let currency = #"HK\$|US\$|USD|HKD|CNY|RMB|EUR|GBP|JPY|SGD|AUD|CAD|NZD|CHF|INR|KRW|人民币|港元|美元|欧元|英镑|日元|[$£€¥]"#
    private static let scale = #"thousands?|millions?|billions?|bn|mn|[kmb]|百万|亿|万|千"#
    private static let ratio = #"percentage\s+points?|percent(?:age)?|p\.p\.|pp|百分点|[%％]"#
    private static let valuePattern = regex(#"^\s*("# + currency + #")?\s*("# + numeric + #")\s*("# + scale + #")?\s*("# + currency + #")?\s*("# + ratio + #")?\s*$"#)
    private static let unitPattern = regex(#"(?:^|[^a-z])("# + ratio + "|" + currency + "|" + scale + #")(?=$|[^a-z])"#)
    private static let yearPattern = regex(#"(?<![0-9])(?:19|20)\d{2}(?![0-9])"#)
    private static let hasQualifier = regex(#"\b(?:quarter|q[1-4]|h[12]|half|month|quarterly|forecast|adjusted|restated|ytd|annualized|per|ratio|estimate|net of|excluding)\b|季度|预测|预估|经调整|每股|截至"#)
    private static let parenthetical = regex(#"\(([^()]*)\)"#)
    private static let unknownMeasure = regex(#"\b(?:kg|grams?|pounds?|lbs?|tons?|tonnes?|liters?|litres?|barrels?|shares?|hectares?|kilowatt|per|ratio|normalized|non-gaap|adjusted)\b|每股|公吨|公斤|公升|调整后"#)
    private static let preciseYear = regex(#"^\s*(?:FY\s*)?((?:19|20)\d{2})\s*年?\s*$"#)

    private static func unit(_ raw: String) -> String {
        switch raw.lowercased() {
        case "usd","us$","美元": return "USD"
        case "hkd","hk$","港元": return "HKD"
        case "rmb","cny","人民币": return "CNY"
        case "eur","€","欧元": return "EUR"
        case "gbp","£","英镑": return "GBP"
        case "jpy","日元": return "JPY"
        case "sgd","aud","cad","nzd","chf","inr","krw": return raw.uppercased()
        case "%","％","percent","percentage": return "%"
        case "pp","p.p.","percentage point","percentage points","百分点": return "pp"
        default: return raw // "$" and "¥" cannot be silently converted into a named currency.
        }
    }
    private static func factor(_ raw: String) -> Decimal? {
        switch raw.lowercased() {
        case "k","千","thousand","thousands": return 1_000
        case "万": return 10_000
        case "m","mn","百万","million","millions": return 1_000_000
        case "亿": return 100_000_000
        case "b","bn","billion","billions": return 1_000_000_000
        default: return nil
        }
    }
    private static func context(_ header: String) -> Units? {
        guard parts(unknownMeasure, header) == nil else { return nil }
        // A/B (or A/B/C) are frequently literal group labels, not a billion-unit declaration.
        if ["k","m","b"].contains(header.lowercased().trimmingCharacters(in: .whitespaces)) { return Units() }
        // Unknown parenthetical qualifications/units cannot be ignored when comparing values.
        for m in parenthetical.matches(in: header, range: NSRange(header.startIndex..<header.endIndex, in: header)) {
            guard let r = Range(m.range(at: 1), in: header) else { return nil }
            let note = String(header[r])
            let remainder = unitPattern.stringByReplacingMatches(in: note, range: NSRange(note.startIndex..<note.endIndex, in: note), withTemplate: "")
            guard remainder.trimmingCharacters(in: CharacterSet(charactersIn: " ,/")).isEmpty else { return nil }
        }
        var u = Units()
        for m in unitPattern.matches(in: header, range: NSRange(header.startIndex..<header.endIndex, in: header)) {
            guard let r = Range(m.range(at: 1), in: header) else { continue }
            let token = String(header[r])
            if let scale = factor(token) {
                guard u.scale == nil || u.scale == scale else { return nil }; u.scale = scale
            } else {
                let kind = unit(token)
                guard u.kind == nil || u.kind == kind else { return nil }; u.kind = kind
            }
        }
        return u
    }
    private static func merge(_ units: [Units?]) -> Units? {
        var merged = Units()
        for entry in units {
            guard let entry else { return nil }
            if let k = entry.kind {
                guard merged.kind == nil || merged.kind == k else { return nil }; merged.kind = k
            }
            if let s = entry.scale {
                guard merged.scale == nil || merged.scale == s else { return nil }; merged.scale = s
            }
        }
        return merged
    }
    private static func decimalOp(_ a: Decimal, _ b: Decimal,
                                  _ operation: (UnsafeMutablePointer<Decimal>, UnsafePointer<Decimal>, UnsafePointer<Decimal>, Decimal.RoundingMode) -> Decimal.CalculationError,
                                  allowRounding: Bool = false) -> Decimal? {
        var l = a, r = b, result = Decimal()
        let status = operation(&result, &l, &r, .plain)
        return status == .noError || (allowRounding && status == .lossOfPrecision) ? result : nil
    }
    private static func value(_ raw: String, inherited: Units?) -> Amount? {
        guard let inherited, raw.count <= 100 else { return nil }
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "−", with: "-")
        let accounting = text.hasPrefix("(") && text.hasSuffix(")")
        if accounting { text = String(text.dropFirst().dropLast()) }
        guard let a = parts(valuePattern, text),
              !accounting || (!a[2].hasPrefix("-") && !a[2].hasPrefix("+")),
              a[2].filter(\.isNumber).count <= 26,
              let base = Decimal(string: a[2].replacingOccurrences(of: ",", with: ""), locale: posix) else { return nil }
        let kinds = Set([a[1], a[4], a[5]].filter { !$0.isEmpty }.map(unit))
        guard kinds.count <= 1 else { return nil }
        let explicit = kinds.first
        guard explicit == nil || inherited.kind == nil || explicit == inherited.kind else { return nil }
        // A self-denominated "USD 10" in a column scaled to millions may mean ten dollars
        // or ten million dollars. Only an explicit cell scale resolves that ambiguity.
        if explicit != nil, a[3].isEmpty, let inheritedScale = inherited.scale, inheritedScale != 1 { return nil }
        let kind = explicit ?? inherited.kind ?? ""
        let scalar = factor(a[3]) ?? inherited.scale ?? 1
        guard !(["%", "pp"].contains(kind) && scalar != 1),
              let scaled = decimalOp(accounting ? -base : base, scalar, NSDecimalMultiply) else { return nil }
        let precision = a[2].split(separator: ".").dropFirst().first?.count ?? 0
        let step = Decimal(sign: .plus, exponent: -precision, significand: scalar)
        return Amount(value: scaled, unit: kind, step: step)
    }
    private static func year(_ header: String) -> Int? {
        // Remove only recognized unit declarations. Never treat a quarterly or adjusted column as annual.
        var text = header
        let matches = unitPattern.matches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text))
        for m in matches.reversed() {
            if let r = Range(m.range(at: 1), in: text) { text.removeSubrange(r) }
        }
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: " ()[]/\t"))
        guard let groups = parts(preciseYear, text) else { return nil }
        return Int(groups[1])
    }
    private static func safe(_ text: String) -> String {
        String(text.prefix(100)).map { c in
            if c.isNewline || c == "\t" { return " " }
            if "[]()<>|*_`#~!\\".contains(c) { return " " }
            return String(c)
        }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private static func rowHint(_ label: String) -> Units? {
        if parts(unknownMeasure, label) != nil { return nil }
        guard let group = parts(parenthetical, label) else { return Units() }
        guard let hint = context(group[1]), hint.kind != nil || hint.scale != nil else { return nil }
        let residue = unitPattern.stringByReplacingMatches(in: group[1], range: NSRange(group[1].startIndex..<group[1].endIndex, in: group[1]), withTemplate: "")
        guard residue.trimmingCharacters(in: CharacterSet(charactersIn: " ,/")).isEmpty else { return nil }
        return hint
    }
    private static func metricName(_ label: String) -> String {
        guard rowHint(label) != nil, let group = parts(parenthetical, label), label.hasSuffix(group[0]) else { return label }
        return String(label.dropLast(group[0].count)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private static func isTotal(_ label: String) -> Bool {
        ["total","grand total","合计","总计","合計","總計"].contains(label.lowercased().trimmingCharacters(in: .whitespacesAndNewlines))
    }
    private static func subtotal(_ label: String) -> Bool {
        let s = label.lowercased()
        return isTotal(label) || s.contains("subtotal") || s.contains("sub-total") || s.contains("小计") || s.contains("小計")
    }
    private static func additive(_ label: String) -> Bool {
        let lowered = label.lowercased()
        return !["margin", "growth", "ratio", "rate", "per share", "per unit", "average", "增长率", "毛利率", "每股", "平均"].contains { lowered.contains($0) }
    }
    private static func collect(_ grid: TableGrid, page: inout Page, report: inout Report) {
        report.tables += 1
        let n = page.number, count = report.tables
        guard (2...2_000).contains(grid.rowCount), (2...128).contains(grid.colCount),
              grid.rowCount * grid.colCount <= 30_000 else {
            report.record(.unknown, "表 \(count)：尺寸或表头结构不适合自动核验。", [n]); return
        }
        var data = Array(repeating: Array(repeating: "", count: grid.colCount), count: grid.rowCount)
        var seen = Set<Int>()
        for c in grid.cells {
            guard c.rowSpan == 1, c.colSpan == 1, data.indices.contains(c.row), data[c.row].indices.contains(c.col),
                  seen.insert(c.row * grid.colCount + c.col).inserted else {
                report.record(.unknown, "表 \(count)：包含合并、重复或越界单元格，未推断结构。", [n]); return
            }
            data[c.row][c.col] = c.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let header = data[0], rows = Array(data.dropFirst()), cols = Array(1..<grid.colCount)
        if report.previews.count < 8 {
            let sample = data.prefix(6).map { "| " + $0.prefix(6).map(safe).joined(separator: " | ") + " |" }
            let rule = "| " + Array(repeating: "---", count: min(6, grid.colCount)).joined(separator: " | ") + " |"
            report.previews.append("表 \(count)：\(grid.rowCount) 行 × \(grid.colCount) 列 [\(report.source) · p.\(n)]\n\n" +
                ([sample[0], rule] + Array(sample.dropFirst())).joined(separator: "\n"))
        } else { report.omittedPreviews += 1 }
        let common = context(header[0]), hints = header.map(context), years = header.map(year)
        let rowsWithValues = rows.map { row in
            cols.map { value(row[$0], inherited: merge([common, hints[$0], rowHint(row[0])])) }
        }
        for (i, row) in rows.enumerated() where !row[0].isEmpty {
            page.rows.append(Row(label: metricName(row[0]), page: n, columns: cols.map {
                Column(year: years[$0], fiscal: header[$0].lowercased().contains("fy"), amount: rowsWithValues[i][$0 - 1])
            }))
        }
        for (i, row) in rows.enumerated() where isTotal(row[0]) {
            for c in cols {
                let label = "表 \(count) · \(safe(header[c])) 列合计"
                guard i >= 2, additive(header[c]), rows[..<i].allSatisfy({ !$0[0].isEmpty && !subtotal($0[0]) && additive($0[0]) }) else {
                    report.record(.unknown, "\(label)：分项边界或可加性不明确。", [n]); continue
                }
                total(label: label, parts: (0..<i).map { rowsWithValues[$0][c - 1] },
                      stated: rowsWithValues[i][c - 1], page: n, report: &report)
            }
        }
        for c in cols where isTotal(header[c]) {
            for (i, row) in rows.enumerated() where !isTotal(row[0]) {
                let label = "表 \(count) · \(safe(row[0])) 行合计"
                guard c >= 3, !row[0].isEmpty, additive(row[0]),
                      header[1..<c].allSatisfy({ !$0.isEmpty && !subtotal($0) && additive($0) }) else {
                    report.record(.unknown, "\(label)：分项边界或可加性不明确。", [n]); continue
                }
                total(label: label, parts: Array(rowsWithValues[i][0..<(c - 1)]),
                      stated: rowsWithValues[i][c - 1], page: n, report: &report)
            }
        }
    }
    private static func total(label: String, parts: [Amount?], stated: Amount?, page: Int, report: inout Report) {
        guard let stated, !["%", "pp"].contains(stated.unit), !parts.isEmpty,
              parts.allSatisfy({ $0?.unit == stated.unit }) else {
            report.record(.unknown, "\(label)：数据缺失、单位不一致或百分比不可直接相加。", [page]); return
        }
        var sum: Decimal = 0, uncertainty = stated.step
        for part in parts.compactMap({ $0 }) {
            guard let next = decimalOp(sum, part.value, NSDecimalAdd),
                  let band = decimalOp(uncertainty, part.step, NSDecimalAdd) else {
                report.record(.unknown, "\(label)：数值精度超出范围。", [page]); return
            }
            sum = next; uncertainty = band
        }
        let expected = Amount(value: sum, unit: stated.unit, step: stated.step)
        let delta = abs(stated.value - sum)
        let rating: Rating = delta == 0 ? .matched : delta <= uncertainty / 2 ? .unknown : .discrepancy
        report.record(rating, "\(label)：分项求和 \(expected.description)，列示 \(stated.description)。" +
                      (rating == .unknown ? "显示精度或四舍五入可能解释差额。" : ""), [page])
    }

    private static let splitter = regex(#"[。！？;；\n]+|(?<!\d)\.(?=\s|$)|(?<=\d)\.(?=\s|$)"#)
    private static func sentences(_ text: String) -> [String] {
        splitter.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text), withTemplate: "\n")
            .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }
    private static let leadingPeriod = regex(#"^\s*(?:in\s+((?:FY\s*)?(?:19|20)\d{2})\s*,?\s+|((?:19|20)\d{2})\s*年[，,]?\s*)"#)
    private static let trailingPeriod = regex(#"\s+(?:in|for)\s+((?:FY\s*)?(?:19|20)\d{2})\s*$|\s+from\s+((?:FY\s*)?(?:19|20)\d{2})\s+to\s+((?:FY\s*)?(?:19|20)\d{2})\s*$"#)
    private static let valueVerb = regex(#"^(?:was reported at|was|were|is|totaled|totalled|stood at|reached|amounted to)\s+(.+)$|^(?:为|為|达到|達到|为数|共计|共計|是)\s*(.+)$|^\s*[:：=]\s*(.+)$"#)
    private static let growthVerb = regex(#"^(grew|increased|rose|declined|decreased|fell|dropped|changed)\s+(?:by\s+)?(.+)$|^(同比增长|同比增長|同比下降|同比减少|增加|增长|增長|上升|下降|减少|減少)\s*(.+)$"#)
    private static let numericClaimSignal = regex(#"\b(?:was|were|totaled|totalled|increased|decreased|grew|fell|rose|stood\s+at|amounted\s+to)\b|同比|增长|增長|增加|下降|为|為"#)
    private static func check(_ page: Page, neighbors: [Page], report: inout Report) {
        let pool = ([page] + neighbors.filter { abs($0.number - page.number) == 1 }).flatMap(\.rows)
        for raw in page.statements {
            guard raw.count <= 800 else {
                report.record(.unknown, "长正文数值陈述未自动比较。", [page.number]); continue
            }
            var body = raw, years = [Int]()
            var explicitlyFiscal = false
            if let match = parts(leadingPeriod, body) {
                explicitlyFiscal = match[0].lowercased().contains("fy")
                if let y = parts(yearPattern, match[0]).flatMap({ Int($0[0]) }) { years.append(y) }
                body.removeFirst(match[0].count)
            }
            if let match = parts(trailingPeriod, body) {
                explicitlyFiscal = explicitlyFiscal || match[0].lowercased().contains("fy")
                years += yearPattern.matches(in: match[0], range: NSRange(match[0].startIndex..<match[0].endIndex, in: match[0])).compactMap {
                    Range($0.range, in: match[0]).flatMap { Int(match[0][$0]) }
                }
                body.removeLast(match[0].count)
            }
            let text = body.lowercased()
            let candidates = pool.filter { row in
                let label = row.label.lowercased()
                guard text.hasPrefix(label), !label.isEmpty else { return false }
                let tail = text.dropFirst(label.count)
                guard let head = tail.first else { return false }
                if let end = label.last, end.isASCII, end.isLetter || end.isNumber,
                   head.isASCII && (head.isLetter || head.isNumber) { return false }
                return true
            }
            // Duplicate labels, e.g. two consolidated segments, are not resolved by "nearest first".
            // Prefer a complete exact metric label over a lexical prefix ("Revenue" vs "Revenue growth").
            let longest = candidates.map { $0.label.count }.max() ?? 0
            let matches = candidates.filter { $0.label.count == longest }
            guard !matches.isEmpty else {
                if parts(numericClaimSignal, raw) != nil {
                    report.record(.unknown, "正文数值陈述未与同页或相邻页的明确行标签匹配。", [page.number])
                }
                continue
            }
            let pages = [page.number] + matches.map(\.page)
            let metric = safe(matches[0].label)
            func unknown(_ reason: String) -> Finding { Finding(rating: .unknown, message: "\(metric)：\(reason)。", pages: pages) }
            let finding: Finding
            if matches.count != 1 || parts(hasQualifier, raw) != nil {
                finding = unknown("口径、期间或重复指标需人工核对")
            } else {
                let row = matches[0], rest = String(body.dropFirst(row.label.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if let v = parts(growthVerb, rest) {
                    let verb = (v[1].isEmpty ? v[3] : v[1]).lowercased()
                    let decreasing = ["declined","decreased","fell","dropped","同比下降","同比减少","下降","减少","減少"].contains(verb)
                    let claimed = value(v[2].isEmpty ? v[4] : v[2], inherited: Units())
                    if let claimed, ["%", "pp"].contains(claimed.unit), claimed.value >= 0 || verb == "changed",
                       let pair = pair(row.columns, years: years), (!explicitlyFiscal || pair.0.fiscal && pair.1.fiscal), let a = pair.0.amount, let b = pair.1.amount,
                       a.unit == b.unit, a.unit != "pp", let change = decimalOp(b.value, a.value, NSDecimalSubtract) {
                        let expected: Decimal?
                        if claimed.unit == "pp" { expected = a.unit == "%" ? change : nil }
                        else if a.value > 0, let scaled = decimalOp(change, 100, NSDecimalMultiply) {
                            expected = decimalOp(scaled, a.value, NSDecimalDivide, allowRounding: true)
                        } else { expected = nil }
                        if let expected {
                            let signed = Amount(value: decreasing ? -claimed.value : claimed.value, unit: claimed.unit, step: claimed.step)
                            finding = result(metric + " " + String(pair.0.year ?? 0) + "→" + String(pair.1.year ?? 0), expected, signed, pages)
                        } else { finding = unknown("百分比与百分点不可混用，或基期为零/负数") }
                    } else { finding = unknown("无法确定两个可比期间、增幅单位或基期") }
                } else if let v = parts(valueVerb, rest), let claimed = value(String(v.dropFirst().first(where: { !$0.isEmpty }) ?? ""), inherited: Units()) {
                    let columns = years.isEmpty ? row.columns : row.columns.filter { $0.year == years.first }
                    if years.count <= 1, columns.count == 1, (!explicitlyFiscal || columns[0].fiscal), let amount = columns[0].amount, amount.unit == claimed.unit {
                        finding = result(metric, amount.value, claimed, pages)
                    } else { finding = unknown("数值的单位或唯一期间未对齐") }
                } else { finding = unknown("陈述包含未支持的限定或不是直接数值断言") }
            }
            report.record(finding.rating, finding.message, finding.pages)
        }
    }
    private static func pair(_ columns: [Column], years: [Int]) -> (Column, Column)? {
        let sorted = columns.filter { $0.year != nil }.sorted { ($0.year ?? 0) < ($1.year ?? 0) }
        let start: Int, end: Int
        if years.count == 2 { start = years[0]; end = years[1] }
        else if years.count == 1 { end = years[0]; start = end - 1 }
        else {
            guard sorted.count == 2, sorted.count == columns.count, let a = sorted.first?.year,
                  let b = sorted.last?.year, b == a + 1 else { return nil }
            start = a; end = b
        }
        let old = sorted.filter { $0.year == start }, new = sorted.filter { $0.year == end }
        guard start < end, old.count == 1, new.count == 1, old[0].fiscal == new[0].fiscal else { return nil }
        return (old[0], new[0])
    }
    private static func result(_ label: String, _ expected: Decimal, _ claimed: Amount, _ pages: [Int]) -> Finding {
        // A rounded narrative display, e.g. 6.7% for 1/15, is consistent at its stated precision.
        // An exact half-unit tie can depend on rounding policy; do not flag it as a discrepancy.
        let d = abs(expected - claimed.value), tolerance = claimed.step / 2
        let rating: Rating = d < tolerance || d == 0 ? .matched : d == tolerance ? .unknown : .discrepancy
        let measured = Amount(value: expected, unit: claimed.unit, step: claimed.step)
        return Finding(rating: rating, message: "\(label)：表值/计算值 \(measured.description)，正文 \(claimed.description)。", pages: pages)
    }
}
