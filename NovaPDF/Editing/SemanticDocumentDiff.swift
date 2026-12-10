import Foundation

struct SemanticAnchor: Equatable, Codable, Sendable {
    let page: Int
    let bounds: CGRect
}

struct SemanticParagraph: Equatable, Sendable {
    let text: String
    let anchors: [SemanticAnchor]
    let kind: LayoutBlockKind
    var anchor: SemanticAnchor? { anchors.first }
}

enum SemanticChangeKind: String, CaseIterable, Identifiable, Sendable {
    case added, removed, modified
    var id: Self { self }
    var title: String {
        switch self {
        case .added: "新增"
        case .removed: "删除"
        case .modified: "修改"
        }
    }
    var sign: String {
        switch self {
        case .added: "+"
        case .removed: "−"
        case .modified: "~"
        }
    }
}

struct SemanticWordChange: Equatable, Sendable {
    let removed: [String]
    let added: [String]
}

struct SemanticChange: Identifiable, Equatable, Sendable {
    let id: Int
    let kind: SemanticChangeKind
    let left: SemanticParagraph?
    let right: SemanticParagraph?
    let leftContext: SemanticAnchor?
    let rightContext: SemanticAnchor?
    let words: [SemanticWordChange]
}

struct SemanticDiffResult: Equatable, Sendable {
    let changes: [SemanticChange]
    let unchanged: Int
    func count(_ kind: SemanticChangeKind) -> Int { changes.filter { $0.kind == kind }.count }

    func markdown(left: String, right: String, maximumChanges: Int? = nil) -> String {
        func quote(_ value: String) -> String {
            value.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
                .components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n")
        }
        func cite(_ paragraph: SemanticParagraph, _ filename: String) -> String {
            let pages = paragraph.anchors.map(\.page).uniqued()
            return pages.map { "[\(filename) · p.\($0)]" }.joined(separator: " ")
        }
        let selected = Array(changes.prefix(max(0, maximumChanges ?? changes.count)))
        var lines = ["# NovaPDF 文档差异", "基准：\(left)\n\n修订：\(right)",
                     "新增 \(count(.added)) · 删除 \(count(.removed)) · 修改 \(count(.modified)) · 未改段落 \(unchanged)"]
        if selected.count < changes.count {
            lines.append("仅提供前 \(selected.count) 处差异；下列内容不覆盖其余差异。")
        }
        for change in selected {
            lines.append("## \(change.id + 1). \(change.kind.title)")
            if let paragraph = change.left { lines.append("基准 \(cite(paragraph, left))\n\n\(quote(paragraph.text))") }
            if let paragraph = change.right { lines.append("修订 \(cite(paragraph, right))\n\n\(quote(paragraph.text))") }
            for word in change.words {
                if !word.removed.isEmpty { lines.append("删除词：\(word.removed.joined(separator: " "))") }
                if !word.added.isEmpty { lines.append("新词：\(word.added.joined(separator: " "))") }
            }
        }
        return lines.joined(separator: "\n\n") + "\n"
    }
}

private extension Array where Element == Int {
    func uniqued() -> [Int] {
        var seen = Set<Int>()
        return filter { seen.insert($0).inserted }
    }
}

enum SemanticDocumentDiff {
    private struct Match {
        let left: Int
        let right: Int
    }
    static let similarityThreshold = 0.45
    private static let maximumEditDistance = 448
    private static let maximumBlocks = 100_000
    private static let maximumTokens = 3_000_000
    private static let minimumAnchorCharacters = 16

    /// Windows release their trace matrices before the next window starts. A
    /// shared work budget also caps the total cost across all windows and word diffs.
    private struct WorkBudget {
        private var remaining = 32_000_000

        mutating func spend(_ cost: Int = 1) throws {
            guard cost <= remaining else { throw Failure.tooDifferent }
            remaining -= cost
        }
    }

    enum Failure: LocalizedError {
        case tooDifferent
        case inputTooLarge
        var errorDescription: String? {
            switch self {
            case .tooDifferent: "相差的段落过多，已停止以免生成不完整的报告。请分章节比较。"
            case .inputTooLarge: "文档内容超出单次比对范围，请分章节比较。"
            }
        }
    }

    static func append(_ page: PageLayoutAST, to paragraphs: inout [SemanticParagraph]) {
        for block in page.blocks where block.kind != .headerFooter {
            let text = block.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let anchor = SemanticAnchor(page: block.pageNumber, bounds: block.bounds)
            let current = SemanticParagraph(text: text, anchors: [anchor], kind: block.kind)
            if let tail = paragraphs.last, shouldJoin(tail, current) {
                let joiner = tail.text.hasSuffix("-") ? "" : " "
                let left = tail.text.hasSuffix("-") ? String(tail.text.dropLast()) : tail.text
                paragraphs[paragraphs.count - 1] = .init(text: left + joiner + text,
                                                         anchors: tail.anchors + [anchor], kind: tail.kind)
            } else { paragraphs.append(current) }
        }
    }

    static func paragraphs(in pages: [PageLayoutAST]) -> [SemanticParagraph] {
        var all = [SemanticParagraph]()
        for page in pages { append(page, to: &all) }
        return all
    }

    private static func shouldJoin(_ left: SemanticParagraph, _ right: SemanticParagraph) -> Bool {
        guard left.kind == .paragraph, right.kind == .paragraph, let old = left.anchors.last, let new = right.anchor,
              old.page + 1 == new.page, old.bounds.maxY >= 0.84, new.bounds.minY <= 0.22,
              let last = left.text.last, !".。！？!?;；:：)]】".contains(last),
              let first = right.text.first else { return false }
        return first.isLowercase || (isHan(first) && isHan(last))
    }

    static func compare(_ left: [SemanticParagraph], _ right: [SemanticParagraph]) throws -> SemanticDiffResult {
        guard left.count + right.count <= maximumBlocks else { throw Failure.inputTooLarge }
        let a = try pack(left), b = try pack(right)
        var keyIDs = [String: Int]()
        func IDs(for blocks: [Packed]) throws -> [Int] {
            try blocks.enumerated().map { index, block in
                if index.isMultiple(of: 256) { try Task.checkCancellation() }
                if let id = keyIDs[block.key] { return id }
                let id = keyIDs.count
                keyIDs[block.key] = id
                return id
            }
        }
        let leftKeys = try IDs(for: a), rightKeys = try IDs(for: b)
        keyIDs.removeAll()
        var budget = WorkBudget()
        let matches: [Match]
        do {
            matches = try myers(leftKeys[...], rightKeys[...], budget: &budget)
        } catch Failure.tooDifferent {
            try Task.checkCancellation()
            // A failed global attempt cannot exhaust the fallback's independent
            // budget; at most one complete attempt of each strategy is allowed.
            budget = WorkBudget()
            matches = try partitionedMatches(leftKeys, rightKeys, left: left, right: right, budget: &budget)
        }
        var changes = [SemanticChange]()
        var i = 0, j = 0

        func add(kind: SemanticChangeKind, leftAt: Int?, rightAt: Int?, leftNear: Int, rightNear: Int) throws {
            if changes.count.isMultiple(of: 256) { try Task.checkCancellation() }
            let old = leftAt.map { left[$0] }
            let new = rightAt.map { right[$0] }
            let words: [SemanticWordChange]
            if let leftAt, let rightAt {
                words = try wordEdits(a[leftAt].tokens, b[rightAt].tokens, budget: &budget)
            } else { words = [] }
            changes.append(.init(id: changes.count, kind: kind, left: old, right: new,
                                 leftContext: old?.anchor ?? nearest(left, at: leftNear),
                                 rightContext: new?.anchor ?? nearest(right, at: rightNear), words: words))
        }

        for match in matches + [Match(left: a.count, right: b.count)] {
            try Task.checkCancellation()
            let oldGap = i..<match.left, newGap = j..<match.right
            let paired = try pair(a, b, old: oldGap, new: newGap, budget: &budget)
            var ai = i, bj = j
            for pick in paired + [match] {
                while ai < pick.left { try add(kind: .removed, leftAt: ai, rightAt: nil, leftNear: ai, rightNear: bj); ai += 1 }
                while bj < pick.right { try add(kind: .added, leftAt: nil, rightAt: bj, leftNear: ai, rightNear: bj); bj += 1 }
                if pick.left < match.left, pick.right < match.right {
                    try add(kind: .modified, leftAt: pick.left, rightAt: pick.right, leftNear: ai, rightNear: bj)
                    ai += 1; bj += 1
                }
            }
            i = match.left + 1; j = match.right + 1
        }
        try Task.checkCancellation()
        return SemanticDiffResult(changes: changes, unchanged: matches.count)
    }

    private static func nearest(_ sequence: [SemanticParagraph], at offset: Int) -> SemanticAnchor? {
        guard !sequence.isEmpty else { return nil }
        return sequence[min(max(0, offset), sequence.count - 1)].anchor
    }

    private struct Packed {
        let tokens: [String]
        let key: String
        let terms: [String: Int]
    }

    private static func pack(_ content: [SemanticParagraph]) throws -> [Packed] {
        var total = 0
        return try content.map { paragraph in
            try Task.checkCancellation()
            let pieces = try tokens(for: paragraph.text)
            total += pieces.count
            guard total <= maximumTokens else { throw Failure.inputTooLarge }
            var terms = [String: Int]()
            for (index, piece) in pieces.enumerated() {
                if index.isMultiple(of: 256) { try Task.checkCancellation() }
                terms[piece.lowercased(), default: 0] += 1
            }
            // Preserve text case and punctuation; normalize page-driven whitespace.
            return Packed(tokens: pieces, key: pieces.joined(separator: "\u{001F}"), terms: terms)
        }
    }

    private static func isHan(_ char: Character) -> Bool {
        char.unicodeScalars.contains {
            (0x3400...0x9FFF).contains($0.value) || (0xF900...0xFAFF).contains($0.value) ||
            (0x20000...0x323AF).contains($0.value)
        }
    }

    private static func tokens(for text: String) throws -> [String] {
        var result = [String]()
        var word = ""
        func finishWord() {
            if !word.isEmpty { result.append(word); word.removeAll(keepingCapacity: true) }
        }
        for (index, letter) in text.precomposedStringWithCanonicalMapping.enumerated() {
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            if letter.isWhitespace { finishWord() }
            else if isHan(letter) { finishWord(); result.append(String(letter)) }
            else if letter.isLetter || letter.isNumber { word.append(letter) }
            else { finishWord(); result.append(String(letter)) }
        }
        finishWord()
        return result
    }

    /// Count every normalized key globally, including repeats whose original
    /// whitespace differs. The first occurrence is an anchor only if no repeat exists.
    private static func uniqueOffsets(_ keys: [Int]) throws -> [Int: Int] {
        var offsets = [Int: Int]()
        for (index, key) in keys.enumerated() {
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            offsets[key] = offsets[key] == nil ? index : -1
        }
        return offsets
    }

    private static func longEnoughForAnchor(_ text: String) throws -> Bool {
        // Count grapheme clusters after collapsing runs of whitespace, rather
        // than counting token-key delimiters (e.g. between Chinese characters).
        var length = 0, pendingSpace = false
        for (index, char) in text.enumerated() {
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            if char.isWhitespace {
                pendingSpace = length > 0
            } else {
                length += pendingSpace ? 2 : 1
                if length >= minimumAnchorCharacters { return true }
                pendingSpace = false
            }
        }
        return false
    }

    private static func anchors(_ a: [Int], _ b: [Int],
                                left: [SemanticParagraph], right: [SemanticParagraph]) throws -> [Match] {
        let oldOffsets = try uniqueOffsets(a), newOffsets = try uniqueOffsets(b)
        var candidates = [Match]()
        var predecessors = [Int]()
        // Patience-sorting LIS: visit candidates in left order and retain the
        // smallest right-hand tail at each length for deterministic tie breaks.
        var tails = [Int]()
        for (i, key) in a.enumerated() {
            if i.isMultiple(of: 256) { try Task.checkCancellation() }
            guard oldOffsets[key] == i, let j = newOffsets[key], j >= 0,
                  try longEnoughForAnchor(left[i].text), try longEnoughForAnchor(right[j].text) else { continue }
            var low = 0, high = tails.count
            while low < high {
                let mid = low + (high - low) / 2
                if candidates[tails[mid]].right < j { low = mid + 1 } else { high = mid }
            }
            let index = candidates.count
            predecessors.append(low == 0 ? -1 : tails[low - 1])
            candidates.append(Match(left: i, right: j))
            if low == tails.count { tails.append(index) } else { tails[low] = index }
        }
        var result = [Match]()
        var current = tails.last ?? -1
        while current >= 0 {
            if result.count.isMultiple(of: 256) { try Task.checkCancellation() }
            result.append(candidates[current])
            current = predecessors[current]
        }
        return result.reversed()
    }

    private static func partitionedMatches(_ a: [Int], _ b: [Int],
                                           left: [SemanticParagraph], right: [SemanticParagraph],
                                           budget: inout WorkBudget) throws -> [Match] {
        let anchors = try anchors(a, b, left: left, right: right)
        guard !anchors.isEmpty else { throw Failure.tooDifferent }
        var result = [Match]()
        var i = 0, j = 0
        for anchor in anchors {
            try Task.checkCancellation()
            result += try myers(a[i..<anchor.left], b[j..<anchor.right], budget: &budget)
            result.append(anchor)
            i = anchor.left + 1; j = anchor.right + 1
        }
        result += try myers(a[i...], b[j...], budget: &budget)
        return result
    }

    /// Myers shortest edit path, anchored by the common prefix/suffix. The
    /// edit frontier is explicitly bounded: exceeding it is not an empty diff.
    private static func myers<Element: Equatable>(_ a: ArraySlice<Element>, _ b: ArraySlice<Element>,
                              budget: inout WorkBudget) throws -> [Match] {
        let leftStart = a.startIndex, rightStart = b.startIndex
        var prefix = 0
        while prefix < min(a.count, b.count), a[leftStart + prefix] == b[rightStart + prefix] {
            if prefix.isMultiple(of: 256) { try Task.checkCancellation() }
            prefix += 1
        }
        var suffix = 0
        while suffix < min(a.count, b.count) - prefix, a[a.endIndex - suffix - 1] == b[b.endIndex - suffix - 1] {
            if suffix.isMultiple(of: 256) { try Task.checkCancellation() }
            suffix += 1
        }
        let leading = (0..<prefix).map { Match(left: leftStart + $0, right: rightStart + $0) }
        let trailing = (0..<suffix).map { Match(left: a.endIndex - suffix + $0, right: b.endIndex - suffix + $0) }
        try budget.spend(prefix + suffix)
        let n = a.count - prefix - suffix, m = b.count - prefix - suffix
        if n == 0 || m == 0 {
            guard max(n, m) <= maximumEditDistance else { throw Failure.tooDifferent }
            return leading + trailing
        }
        guard abs(n - m) <= maximumEditDistance else { throw Failure.tooDifferent }
        var trace = [[Int: Int]]()
        var frontier = [1: 0]
        for distance in 0...min(maximumEditDistance, n + m) {
            try Task.checkCancellation()
            trace.append(frontier)
            for k in stride(from: -distance, through: distance, by: 2) {
                try budget.spend()
                let down = k == -distance || (k != distance && frontier[k - 1, default: -1] < frontier[k + 1, default: -1])
                var x = down ? frontier[k + 1, default: 0] : frontier[k - 1, default: 0] + 1
                var y = x - k
                while x < n, y < m, a[leftStart + prefix + x] == b[rightStart + prefix + y] {
                    if x.isMultiple(of: 512) { try Task.checkCancellation() }
                    try budget.spend()
                    x += 1; y += 1
                }
                frontier[k] = x
                guard x >= n, y >= m else { continue }
                var matched = [Match]()
                for d in stride(from: distance, through: 0, by: -1) {
                    let v = trace[d], diagonal = x - y
                    let previous = diagonal == -d || (diagonal != d && v[diagonal - 1, default: -1] < v[diagonal + 1, default: -1])
                        ? diagonal + 1 : diagonal - 1
                    let px = v[previous, default: 0], py = px - previous
                    while x > px, y > py {
                        if matched.count.isMultiple(of: 256) { try Task.checkCancellation() }
                        x -= 1; y -= 1
                        matched.append(.init(left: leftStart + prefix + x, right: rightStart + prefix + y))
                    }
                    x = px; y = py
                }
                return leading + matched.reversed() + trailing
            }
        }
        throw Failure.tooDifferent
    }

    private static func similarity(_ a: Packed, _ b: Packed) throws -> Double {
        guard !a.tokens.isEmpty, !b.tokens.isEmpty else { return 0 }
        var total = 0
        for (index, (term, count)) in a.terms.enumerated() {
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            total += min(count, b.terms[term, default: 0])
        }
        return 2 * Double(total) / Double(a.tokens.count + b.tokens.count)
    }

    /// Match nearby replaced blocks in order, maximizing shared token evidence;
    /// do not promote weakly related deletions/insertions into modifications.
    private static func pair(_ a: [Packed], _ b: [Packed], old: Range<Int>, new: Range<Int>,
                             budget: inout WorkBudget) throws -> [Match] {
        guard !old.isEmpty, !new.isEmpty else { return [] }
        let width = new.count + 1, height = old.count + 1
        guard width <= 449, height <= 449, width * height <= 65_536 else { throw Failure.tooDifferent }
        var scores = Array(repeating: 0.0, count: width * height)
        var paths = Array(repeating: UInt8(0), count: width * height)
        for i in 1..<height {
            try Task.checkCancellation()
            for j in 1..<width {
                let offset = i * width + j
                let top = scores[offset - width], left = scores[offset - 1]
                let oldBlock = a[old.lowerBound + i - 1], newBlock = b[new.lowerBound + j - 1]
                try budget.spend(1 + min(oldBlock.terms.count, newBlock.terms.count))
                let retention = oldBlock.terms.count <= newBlock.terms.count
                    ? try similarity(oldBlock, newBlock) : try similarity(newBlock, oldBlock)
                let paired = retention >= similarityThreshold ? scores[offset - width - 1] + retention : -1
                if paired > top && paired > left {
                    scores[offset] = paired; paths[offset] = 3
                } else if top >= left {
                    scores[offset] = top; paths[offset] = 1
                } else {
                    scores[offset] = left; paths[offset] = 2
                }
            }
        }
        var i = old.count, j = new.count, result = [Match]()
        while i > 0, j > 0 {
            switch paths[i * width + j] {
            case 3:
                i -= 1; j -= 1; result.append(Match(left: old.lowerBound + i, right: new.lowerBound + j))
            case 1: i -= 1
            default: j -= 1
            }
        }
        return result.reversed()
    }

    private static func wordEdits(_ a: [String], _ b: [String],
                                  budget: inout WorkBudget) throws -> [SemanticWordChange] {
        let matches = try myers(a[...], b[...], budget: &budget)
        var i = 0, j = 0, result = [SemanticWordChange]()
        for (index, match) in (matches + [Match(left: a.count, right: b.count)]).enumerated() {
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            if i < match.left || j < match.right {
                result.append(.init(removed: Array(a[i..<match.left]), added: Array(b[j..<match.right])))
            }
            i = match.left + 1; j = match.right + 1
        }
        return result
    }
}
