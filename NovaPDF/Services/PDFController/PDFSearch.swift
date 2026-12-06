import PDFKit

extension PDFController {
    func search() {
        searchTask?.cancel()
        matches = []
        matchIndex = 0
        view.highlightedSelections = []
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        searchMessage = nil
        guard !needle.isEmpty else { return }
        let expression: NSRegularExpression
        do { expression = try searchOptions.expression(needle) }
        catch { searchMessage = "正则表达式无效"; return }
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self, !Task.isCancelled else { return }
            var results: [PDFSelection] = []
            for index in 0..<document.pageCount {
                guard !Task.isCancelled else { return }
                if let source = session.searchSource(at: index) {
                    let ranges = await session.searchWorker.search(expression, in: source)
                    guard !Task.isCancelled else { return }
                    for range in ranges {
                        if let selection = document.page(at: index)?.selection(for: range) {
                            selection.color = NSColor.systemYellow.withAlphaComponent(0.55)
                            results.append(selection)
                        }
                    }
                }
                await Task.yield()
            }
            guard !Task.isCancelled else { return }
            matches = results
            view.highlightedSelections = results
            if let first = results.first { view.go(to: first) }
        }
    }
    nonisolated static func ranges(of query: String, in text: String) -> [NSRange] {
        let string = text as NSString
        guard !query.isEmpty else { return [] }
        var cursor = 0
        var result: [NSRange] = []
        while cursor < string.length {
            let found = string.range(of: query, options: .caseInsensitive, range: NSRange(location: cursor, length: string.length - cursor))
            guard found.location != NSNotFound, found.length > 0 else { break }
            result.append(found)
            cursor = NSMaxRange(found)
        }
        return result
    }
    func nextMatch(_ direction: Int) {
        guard !matches.isEmpty else { return }
        matchIndex = (matchIndex + direction + matches.count) % matches.count
        revealMatch(matchIndex)
    }
    func revealMatch(_ index: Int) {
        guard matches.indices.contains(index) else { return }
        matchIndex = index
        view.go(to: matches[index])
    }
    func context(of match: PDFSelection, on page: PDFPage) -> String {
        guard match.numberOfTextRanges(on: page) > 0, let text = page.string as NSString? else { return match.string ?? "" }
        let range = match.range(at: 0, on: page)
        guard range.location != NSNotFound else { return match.string ?? "" }
        let start = max(0, range.location - 20), end = min(text.length, NSMaxRange(range) + 30)
        return text.substring(with: NSRange(location: start, length: end-start)).replacingOccurrences(of: "\n", with: " ")
    }
    func refreshSearch() { if !query.isEmpty { search() } }
}
