import Foundation
import NaturalLanguage

struct DocumentChunk: Codable, Equatable, Sendable {
    let pageNumber: Int
    let chunkIndex: Int
    let text: String
    let blockKind: LayoutBlockKind?
    let bounds: CGRect?
    init(pageNumber: Int, chunkIndex: Int, text: String, blockKind: LayoutBlockKind? = nil, bounds: CGRect? = nil) {
        self.pageNumber = pageNumber; self.chunkIndex = chunkIndex; self.text = text
        self.blockKind = blockKind; self.bounds = bounds
    }
    var snippet: String { String(text.prefix(180)) }
}

struct RetrievalHit: Encodable, Sendable {
    let chunk: DocumentChunk
    let score: Double

    enum CodingKeys: String, CodingKey { case page, chunkIndex, text, snippet, score, blockKind, bounds }
    func encode(to encoder: Encoder) throws {
        var result = encoder.container(keyedBy: CodingKeys.self)
        try result.encode(chunk.pageNumber, forKey: .page)
        try result.encode(chunk.chunkIndex, forKey: .chunkIndex)
        try result.encode(chunk.text, forKey: .text)
        try result.encode(chunk.snippet, forKey: .snippet)
        try result.encode(score, forKey: .score)
        try result.encodeIfPresent(chunk.blockKind, forKey: .blockKind)
        try result.encodeIfPresent(chunk.bounds, forKey: .bounds)
    }
}

actor DocumentKnowledgeIndex {
    private struct Entry {
        let chunk: DocumentChunk
        let terms: [String: Int]
        let length: Int
        let vector: [Float]?
        let language: NLLanguage
    }
    struct Stamp: Equatable, Sendable {
        let order: Int
        let page: Int
    }
    private struct Page {
        let stamp: Stamp
        let entries: [Entry]
    }
    private(set) var parsedPageCount = 0
    private(set) var restoredPageCount = 0
    private var pages = [Int: Page]()
    private var closed = false
    private var sentences = [NLLanguage: NLEmbedding]()
    private var words = [NLLanguage: NLEmbedding]()
    private var examined = Set<NLLanguage>()
    private let tokenizer = NLTokenizer(unit: .word)
    private let tagger = NLTagger(tagSchemes: [.lemma])
    private let semantic: Bool

    init(semantic: Bool = true) { self.semantic = semantic }

    func close() { closed = true; pages.removeAll(); sentences.removeAll(); words.removeAll() }
    func needsPage(_ number: Int, stamp: Stamp) -> Bool { !closed && pages[number]?.stamp != stamp }
    func store(_ text: String, on page: Int, stamp: Stamp) throws {
        try index(Self.chunks(text, on: page), on: page, stamp: stamp)
    }

    func store(_ layout: PageLayoutAST, stamp: Stamp) throws {
        var chunks = [DocumentChunk]()
        for block in layout.blocks where block.kind != .headerFooter {
            if block.kind == .table {
                chunks.append(.init(pageNumber: layout.pageNumber, chunkIndex: chunks.count, text: block.text,
                                    blockKind: block.kind, bounds: block.bounds))
            } else {
                for item in Self.chunks(block.text, on: layout.pageNumber) {
                    chunks.append(.init(pageNumber: layout.pageNumber, chunkIndex: chunks.count, text: item.text,
                                        blockKind: block.kind, bounds: block.bounds))
                }
            }
        }
        try index(chunks, on: layout.pageNumber, stamp: stamp)
    }

    private func index(_ chunks: [DocumentChunk], on page: Int, stamp: Stamp) throws {
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        var entries = [Entry]()
        for chunk in chunks {
            try Task.checkCancellation()
            let language = Self.language(chunk.text)
            let tokens = tokenize(chunk.text, language: language)
            entries.append(Entry(chunk: chunk, terms: Self.frequencies(tokens), length: tokens.count,
                                 vector: vector(chunk.text, tokens: tokens, language: language), language: language))
        }
        pages[page] = Page(stamp: stamp, entries: entries)
        parsedPageCount += 1
    }

    func persistentChunks(on page: Int, stamp: Stamp) -> [WorkspaceChunk]? {
        guard !closed, let stored = pages[page], stored.stamp == stamp else { return nil }
        return stored.entries.map {
            WorkspaceChunk(index: $0.chunk.chunkIndex, kind: $0.chunk.blockKind?.rawValue ?? "paragraph", bounds: $0.chunk.bounds, text: $0.chunk.text,
                           terms: $0.terms, vector: $0.vector, language: $0.language.rawValue)
        }
    }

    func restore(_ chunks: [WorkspaceChunk], on page: Int, stamp: Stamp) throws {
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        pages[page] = Page(stamp: stamp, entries: chunks.map {
            Entry(chunk: DocumentChunk(pageNumber: page, chunkIndex: $0.index, text: $0.text,
                                       blockKind: $0.bounds == nil ? nil : LayoutBlockKind(rawValue: $0.kind), bounds: $0.bounds),
                  terms: $0.terms, length: $0.terms.values.reduce(0, +),
                  vector: semantic ? $0.vector : nil, language: NLLanguage(rawValue: $0.language))
        })
        restoredPageCount += 1
    }

    func search(_ query: String, top: Int = 6, stamps: [Int: Stamp]) throws -> [RetrievalHit] {
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        let language = Self.language(query)
        let tokens = tokenize(query, language: language)
        let terms = Set(tokens)
        guard !terms.isEmpty else { return [] }
        let entries = stamps.keys.sorted().flatMap { page -> [Entry] in
            guard let item = pages[page], item.stamp == stamps[page] else { return [] }
            return item.entries
        }
        guard !entries.isEmpty else { return [] }
        var frequency = [String: Int]()
        var total = 0
        for entry in entries {
            try Task.checkCancellation()
            total += entry.length
            for term in terms where entry.terms[term] != nil { frequency[term, default: 0] += 1 }
        }
        let average = max(1, Double(total) / Double(entries.count))
        let queryVector = vector(query, tokens: tokens, language: language)
        var lexical = [(Int, Double)](), similarity = [(Int, Double)]()
        for (i, entry) in entries.enumerated() {
            try Task.checkCancellation()
            var score = 0.0
            for term in terms {
                guard let count = entry.terms[term], let df = frequency[term] else { continue }
                let idf = log(1 + (Double(entries.count - df) + 0.5) / (Double(df) + 0.5))
                let tf = Double(count)
                score += idf * tf * 2.2 / (tf + 1.2 * (0.25 + 0.75 * Double(entry.length) / average))
            }
            if score > 0 { lexical.append((i, score)) }
            if let queryVector, let stored = entry.vector, entry.language == language, stored.count == queryVector.count {
                let dot = zip(stored, queryVector).reduce(Float(0)) { $0 + $1.0 * $1.1 }
                if dot > 0.25 { similarity.append((i, Double(dot))) }
            }
        }
        var fused = [Int: Double]()
        for ranking in [lexical, similarity] {
            for (offset, item) in ranking.sorted(by: Self.higher).prefix(60).enumerated() {
                fused[item.0, default: 0] += 1 / Double(61 + offset)
            }
        }
        return fused.sorted(by: Self.higher).prefix(max(1, min(top, 12))).map {
            RetrievalHit(chunk: entries[$0.key].chunk, score: $0.value)
        }
    }

    static func chunks(_ text: String, on page: Int) -> [DocumentChunk] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let characters = Array(normalized.trimmingCharacters(in: .whitespacesAndNewlines))
        var start = 0, result = [DocumentChunk]()
        while start < characters.count {
            let limit = min(start + 540, characters.count)
            let end = limit < characters.count && limit > start + 350
                ? ((start + 350)..<limit).reversed().first(where: { characters[$0] == "\n" || "。！？.!?".contains(characters[$0]) }).map { $0 + 1 } ?? limit
                : limit
            let text = String(characters[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { result.append(.init(pageNumber: page, chunkIndex: result.count, text: text)) }
            if end == characters.count { break }
            start = end - 60
        }
        return result
    }

    private static func higher(_ a: (Int, Double), _ b: (Int, Double)) -> Bool {
        a.1 == b.1 ? a.0 < b.0 : a.1 > b.1
    }

    private static func frequencies(_ tokens: [String]) -> [String: Int] {
        tokens.reduce(into: [:]) { $0[$1, default: 0] += 1 }
    }

    private static func language(_ text: String) -> NLLanguage {
        let detected = NLLanguageRecognizer.dominantLanguage(for: String(text.prefix(1_500)))
        return detected == .simplifiedChinese || detected == .traditionalChinese ? .simplifiedChinese : .english
    }

    private func tokenize(_ text: String, language: NLLanguage) -> [String] {
        let lower = text.lowercased()
        tokenizer.string = lower
        tokenizer.setLanguage(language)
        tagger.string = lower
        var result = [String]()
        tokenizer.enumerateTokens(in: lower.startIndex..<lower.endIndex) { range, _ in
            let word = String(lower[range])
            guard word.contains(where: { $0.isLetter || $0.isNumber }) else { return true }
            let latin = word.unicodeScalars.allSatisfy { $0.isASCII }
            let lemma = latin ? tagger.tag(at: range.lowerBound, unit: .word, scheme: .lemma).0?.rawValue : nil
            result.append(lemma ?? word)
            let han = word.filter { $0.unicodeScalars.contains { (0x3400...0x9FFF).contains($0.value) } }
            if han.count > 1 { result.append(contentsOf: han.map(String.init)) }
            return true
        }
        return result
    }

    private func vector(_ text: String, tokens: [String], language: NLLanguage) -> [Float]? {
        guard semantic, !tokens.isEmpty else { return nil }
        if examined.insert(language).inserted {
            sentences[language] = NLEmbedding.sentenceEmbedding(for: language)
            if sentences[language] == nil { words[language] = NLEmbedding.wordEmbedding(for: language) }
        }
        var values = sentences[language]?.vector(for: text)
        if values == nil, let embedding = words[language] {
            let vectors = Set(tokens).prefix(32).compactMap { embedding.vector(for: $0) }
            if let first = vectors.first {
                values = vectors.dropFirst().reduce(first) { zip($0, $1).map(+) }
            }
        }
        guard let values else { return nil }
        let norm = sqrt(values.reduce(0) { $0 + $1 * $1 })
        return norm > 0 ? values.map { Float($0 / norm) } : nil
    }
}
