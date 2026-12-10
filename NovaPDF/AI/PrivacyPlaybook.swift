import Foundation
import PDFKit

enum PrivacyFindingKind: String, Codable, CaseIterable, Sendable {
    case email, hkPhone, mainlandMobile, hkID, mainlandID, cardNumber, iban, caseReference, financialAmount

    var title: String {
        switch self {
        case .email: "邮箱"
        case .hkPhone: "香港电话号码"
        case .mainlandMobile: "中国内地手机号码"
        case .hkID: "香港身份证号码"
        case .mainlandID: "中国内地身份证号码"
        case .cardNumber: "支付卡号码"
        case .iban: "IBAN"
        case .caseReference: "机密编号"
        case .financialAmount: "带币种的金额"
        }
    }
}

enum PrivacyContext: String, Codable, Sendable {
    case contactField, identityField, paymentField, caseField, unlabelled
}

enum PrivacyReviewVerdict: String, Codable, Sendable { case likely, uncertain }

/// Deliberately cannot carry a source path, page number, neighboring text,
/// OCR payload, literal identifier, fingerprint, or geometry to a provider.
struct PrivacyReviewHint: Codable, Equatable, Sendable {
    let id: UUID
    let kind: PrivacyFindingKind
    let context: PrivacyContext
}

struct PrivacyLocalMatch: Equatable, Sendable {
    let kind: PrivacyFindingKind
    let range: NSRange
    let context: PrivacyContext
}

struct PrivacyPageFinding: Sendable {
    let hint: PrivacyReviewHint
    // Normalized visual crop coordinates; converting an unsaved one-page
    // PDFKit snapshot can change its native origin, so do not transmit native boxes.
    let bounds: [CGRect]
    let isOCRLine: Bool
    let isProtectedFragment: Bool
}

struct PrivacyPageScan: Sendable {
    let findings: [PrivacyPageFinding]
    let limitReached: Bool
    let unreadable: Bool
}

struct LocalPrivacyDetector {
    private struct Rule {
        let kind: PrivacyFindingKind
        let expression: NSRegularExpression
        let capture: Int
    }

    private let rules: [Rule]
    private static let ibanLengths: [String: Int] = [
        "AD": 24, "AE": 23, "AL": 28, "AT": 20, "AZ": 28, "BA": 20, "BE": 16, "BG": 22,
        "BH": 22, "BR": 29, "BY": 28, "CH": 21, "CR": 22, "CY": 28, "CZ": 24, "DE": 22,
        "DK": 18, "DO": 28, "EE": 20, "EG": 29, "ES": 24, "FI": 18, "FO": 18, "FR": 27,
        "GB": 22, "GE": 22, "GI": 23, "GL": 18, "GR": 27, "GT": 28, "HR": 21, "HU": 28,
        "IE": 22, "IL": 23, "IQ": 23, "IS": 26, "IT": 27, "JO": 30, "KW": 30, "KZ": 20,
        "LB": 28, "LC": 32, "LI": 21, "LT": 20, "LU": 20, "LV": 21, "MC": 27, "MD": 24,
        "ME": 22, "MK": 19, "MR": 27, "MT": 31, "MU": 30, "NL": 18, "NO": 15, "OM": 23,
        "PK": 24, "PL": 28, "PS": 29, "PT": 25, "QA": 29, "RO": 24, "RS": 22, "SA": 24,
        "SC": 31, "SD": 18, "SE": 24, "SI": 19, "SK": 24, "SM": 27, "ST": 25, "SV": 28,
        "TL": 23, "TN": 24, "TR": 26, "UA": 29, "VA": 22, "VG": 24, "XK": 20,
    ]

    init() throws {
        let iban = Self.ibanLengths.sorted(by: { $0.key < $1.key })
            .map { entry in entry.key + "[0-9]{2}(?:[ \\t]?[A-Z0-9]){\(entry.value - 4)}" }.joined(separator: "|")
        let patterns: [(PrivacyFindingKind, String, Int)] = [
            (.email, #"(?<![A-Z0-9._%+-])[A-Z0-9._%+-]{1,64}@[A-Z0-9](?:[A-Z0-9-]{0,61}[A-Z0-9])?(?:\.[A-Z0-9](?:[A-Z0-9-]{0,61}[A-Z0-9])?)*\.[A-Z]{2,24}(?![A-Z0-9-])"#, 0),
            (.iban, "(?<![A-Z0-9])(?:" + iban + ")(?![A-Z0-9])", 0),
            (.mainlandID, #"(?<![A-Z0-9])[1-8][0-9]{16}[0-9X](?![A-Z0-9])"#, 0),
            (.hkID, #"(?<![A-Z0-9])[A-Z]{1,2}[ \t]?[0-9]{6}[ \t]?[（(]?[0-9A][）)]?(?![A-Z0-9])"#, 0),
            (.cardNumber, #"(?<![0-9])(?:[0-9][ -]?){12,18}[0-9](?![ -]?[0-9])"#, 0),
            (.mainlandMobile, #"(?<![0-9])(?:(?:\+?86|0086)[ -]?)?1[3-9][0-9][ -]?[0-9]{4}[ -]?[0-9]{4}(?![0-9])"#, 0),
            (.hkPhone, #"(?<![0-9])(?:(?:\+?852|00852)[ -]?)?[2-9][0-9]{3}[ -]?[0-9]{4}(?![0-9])"#, 0),
            (.caseReference, #"(?:机密(?:编号|标识)|機密(?:編號|標識)|案号|案號|案件编号|案件編號|卷宗号|卷宗號|confidential\s*(?:id|ref(?:erence)?|no\.?)|case\s*(?:id|ref(?:erence)?|no\.?))\s*[:：#]?\s*([A-Z0-9][A-Z0-9/_-]{3,31})(?![A-Z0-9/_-])"#, 1),
            (.financialAmount, #"(?<![A-Z0-9])(?:(?:HK\$|US\$|HKD|USD|CNY|RMB|EUR|GBP|[¥￥£€\$])[ \t]*[0-9]{1,9}(?:,[0-9]{3})*(?:\.[0-9]{1,2})?|[0-9]{1,9}(?:,[0-9]{3})*(?:\.[0-9]{1,2})?[ \t]*(?:港元|人民币|人民幣|元|美元|欧元|歐元))(?![A-Z0-9]|[.,][0-9])"#, 0),
        ]
        rules = try patterns.map { kind, pattern, capture in
            Rule(kind: kind, expression: try NSRegularExpression(pattern: pattern, options: [.caseInsensitive]), capture: capture)
        }
    }

    func candidates(in text: String, limit: Int = 501) -> [PrivacyLocalMatch] {
        guard !text.isEmpty, limit > 0 else { return [] }
        let joined = text as NSString
        let full = NSRange(location: 0, length: joined.length)
        var found = [PrivacyLocalMatch]()
        var ibanFields = [NSRange]()
        for rule in rules {
            if Task.isCancelled { return [] }
            rule.expression.enumerateMatches(in: text, range: full) { result, _, stop in
                guard let result else { return }
                if found.count >= limit || Task.isCancelled { stop.pointee = true; return }
                let span = result.range(at: rule.capture)
                guard span.location != NSNotFound, span.length > 0 else { return }
                // Country + exact country-specific length identifies an IBAN
                // field even before checksum validation. A wrong check digit
                // must not turn its grouped numeric substrings into unrelated
                // telephone numbers or payment cards.
                if rule.kind == .iban { ibanFields.append(span) }
                if [.hkPhone, .mainlandMobile, .cardNumber].contains(rule.kind),
                   ibanFields.contains(where: { NSIntersectionRange($0, span).length > 0 }) { return }
                guard !found.contains(where: { NSIntersectionRange($0.range, span).length > 0 }) else { return }
                let value = joined.substring(with: span)
                let prefixStart = max(0, span.location - 32)
                let prefix = joined.substring(with: NSRange(location: prefixStart, length: span.location - prefixStart))
                let context = Self.context(prefix)
                guard Self.valid(value, for: rule.kind, context: context) else { return }
                found.append(.init(kind: rule.kind, range: span, context: context))
            }
            if found.count >= limit { break }
        }
        return found.sorted { $0.range.location < $1.range.location }
    }

    private static func context(_ preceding: String) -> PrivacyContext {
        let value = String(preceding.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).last ?? "")
            .suffix(32).lowercased()
        // Only a fixed category travels with a candidate. Never retain the matched prefix.
        if ["電話", "电话", "聯絡", "联络", "手机", "手機", "contact", "mobile", "tel", "phone", "邮箱", "郵箱", "e-mail", "email"]
            .contains(where: { value.contains($0) }) { return .contactField }
        if ["身份", "hkid", "identity", "national id"].contains(where: { value.contains($0) }) { return .identityField }
        if ["iban", "account", "card", "银行卡", "銀行卡", "payment", "付款"].contains(where: { value.contains($0) }) { return .paymentField }
        if ["case", "confidential", "案件", "机密", "機密", "案号", "案號"].contains(where: { value.contains($0) }) { return .caseField }
        return .unlabelled
    }

    private static func valid(_ raw: String, for kind: PrivacyFindingKind, context: PrivacyContext) -> Bool {
        let compact = raw.uppercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        switch kind {
        case .email: return !raw.contains("..")
        case .hkPhone:
            let explicitCountry = raw.hasPrefix("+") || compact.count > 8
            if context == .paymentField && !explicitCountry { return false }
            return explicitCountry || raw.contains(" ") || raw.contains("-") || context == .contactField
        case .mainlandMobile:
            // The conventional mainland 11-digit mobile shape is distinct
            // enough to present for review, but never automatically accept.
            return [11, 13, 15].contains(compact.count)
        case .hkID:
            return validHKID(compact)
        case .mainlandID:
            return validMainlandID(compact)
        case .cardNumber:
            let digits = compact.compactMap(\.wholeNumberValue)
            guard (13...19).contains(digits.count), Set(digits).count >= 2, digits.first != 0 else { return false }
            let sum = digits.reversed().enumerated().reduce(0) { result, item in
                let doubled = item.element * (item.offset.isMultiple(of: 2) ? 1 : 2)
                return result + (doubled > 9 ? doubled - 9 : doubled)
            }
            return sum.isMultiple(of: 10)
        case .iban:
            guard let length = ibanLengths[String(compact.prefix(2))], compact.count == length else { return false }
            let rotated = String(compact.dropFirst(4)) + String(compact.prefix(4))
            var remainder = 0
            for character in rotated {
                if let number = character.wholeNumberValue { remainder = (remainder * 10 + number) % 97 }
                else if let ascii = character.asciiValue, (65...90).contains(ascii) {
                    remainder = (remainder * 100 + Int(ascii) - 55) % 97
                } else { return false }
            }
            return remainder == 1
        case .caseReference:
            return compact.count >= 4 && compact.contains(where: \.isNumber)
        case .financialAmount:
            return true // Currency-marked amounts are included only for explicitly scoped scans.
        }
    }

    private static func validHKID(_ value: String) -> Bool {
        let values = Array(value)
        let letterCount = values.count - 7
        guard (1...2).contains(letterCount), values.prefix(letterCount).allSatisfy(\.isLetter),
              values.dropFirst(letterCount).dropLast().allSatisfy(\.isNumber) else { return false }
        let normalized = (letterCount == 1 ? [Character(" ")] : []) + values
        var sum = 0
        for (index, character) in normalized.enumerated() {
            let digit: Int
            if let number = character.wholeNumberValue { digit = number }
            else if character == " " { digit = 36 }
            else if let ascii = character.asciiValue, (65...90).contains(ascii) { digit = Int(ascii) - 55 }
            else { return false }
            sum += digit * (9 - index)
        }
        return sum.isMultiple(of: 11)
    }

    private static func validMainlandID(_ value: String) -> Bool {
        let characters = Array(value)
        guard characters.count == 18, let checksum = characters.last, !value.hasPrefix("00"),
              let year = Int(String(characters[6..<10])), let month = Int(String(characters[10..<12])),
              let day = Int(String(characters[12..<14])), (1800...2099).contains(year), (1...12).contains(month) else { return false }
        let leap = year.isMultiple(of: 4) && (!year.isMultiple(of: 100) || year.isMultiple(of: 400))
        let days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard (1...days[month - 1]).contains(day) else { return false }
        let weights = [7, 9, 10, 5, 8, 4, 2, 1, 6, 3, 7, 9, 10, 5, 8, 4, 2]
        let numbers = characters.dropLast().compactMap(\.wholeNumberValue)
        guard numbers.count == 17 else { return false }
        let sum = zip(numbers, weights).reduce(0) { $0 + $1.0 * $1.1 }
        return Array("10X98765432")[sum % 11] == checksum
    }
}

enum PrivacyPageScanner {
    struct SafeFragment {
        let text: String
        let bounds: CGRect
    }

    /// Partition the visible crop around existing marks before requesting
    /// text. PDFKit may expand a selection; validate its real line bounds
    /// before touching even the line string. No whole-page string is read.
    static func eligibleVectorFragments(on page: PDFPage, crop: CGRect,
                                        covered: [CGRect]) throws -> [SafeFragment] {
        var regions = [crop]
        for mark in covered {
            try Task.checkCancellation()
            regions = regions.flatMap { rect -> [CGRect] in
                let clip = rect.intersection(mark)
                guard !clip.isNull, !clip.isEmpty else { return [rect] }
                let strips = [
                    CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: clip.minY - rect.minY),
                    CGRect(x: rect.minX, y: clip.maxY, width: rect.width, height: rect.maxY - clip.maxY),
                    CGRect(x: rect.minX, y: clip.minY, width: clip.minX - rect.minX, height: clip.height),
                    CGRect(x: clip.maxX, y: clip.minY, width: rect.maxX - clip.maxX, height: clip.height),
                ]
                return strips.filter { $0.width >= 0.5 && $0.height >= 0.5 }
            }
            // Too much fragmentation for reliable line selection. The caller
            // falls back to a raster with every protection zone burned in.
            if regions.count > 128 { return [] }
        }
        var result = [SafeFragment]()
        for region in regions {
            try Task.checkCancellation()
            for line in page.selection(for: region)?.selectionsByLine() ?? [] {
                try Task.checkCancellation()
                let rect = line.bounds(for: page).standardized
                guard !rect.isNull, !rect.isEmpty, crop.contains(rect),
                      region.insetBy(dx: -0.01, dy: -0.01).contains(rect),
                      !covered.contains(where: { $0.intersects(rect) }),
                      let text = line.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { continue }
                guard !result.contains(where: { $0.bounds == rect && $0.text == text }) else { continue }
                result.append(.init(text: text, bounds: rect))
            }
        }
        return result
    }

    /// Existing sanitized rendering burns redaction overlays in black; a
    /// separate pass for this scanner also makes editor masks opaque for OCR.
    private static func protectedBitmap(_ page: PDFPage, geometry: PageGeometryEngine, covered: [CGRect]) throws -> CGImage {
        let sanitized = try PageRendering.sanitizedImage(page, scale: 3)
        guard !covered.isEmpty else { return sanitized }
        let ctx = try PageRendering.context(width: sanitized.width, height: sanitized.height)
        ctx.draw(sanitized, in: CGRect(x: 0, y: 0, width: CGFloat(sanitized.width), height: CGFloat(sanitized.height)))
        ctx.scaleBy(x: CGFloat(sanitized.width) / geometry.displayedSize.width,
                    y: CGFloat(sanitized.height) / geometry.displayedSize.height)
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        for rect in covered { ctx.fill(rect.applying(geometry.toDisplay).standardized) }
        guard let image = ctx.makeImage() else { throw WorkspaceError("无法读取遮蔽后的 OCR 页面。") }
        return image
    }

    static func scan(_ page: PDFPage, detector: LocalPrivacyDetector, maximum: Int) throws -> PrivacyPageScan {
        try Task.checkCancellation()
        let geometry = try PageGeometryEngine(page)
        let covered = page.annotations.filter { $0.isRedaction || $0.novaRole == "mask" }
            .map { $0.bounds.standardized.insetBy(dx: -1.5, dy: -1.5) }
        var result = [PrivacyPageFinding]()
        var more = false
        var unreadable = false

        func isVisible(_ rect: CGRect) -> Bool {
            !rect.isEmpty && !rect.isNull && geometry.crop.contains(rect) && !covered.contains { $0.intersects(rect) }
        }

        func record(_ candidate: PrivacyLocalMatch, boxes: [CGRect], isOCR: Bool, protectedFragment: Bool = false) {
            guard !boxes.isEmpty, boxes.allSatisfy(isVisible) else { return }
            let rects = boxes.map { $0.applying(geometry.pageToVisual).standardized }
            if result.count >= maximum { more = true; return }
            result.append(.init(hint: .init(id: UUID(), kind: candidate.kind, context: candidate.context),
                                bounds: rects, isOCRLine: isOCR, isProtectedFragment: protectedFragment))
        }

        func scanOCR() throws {
            do {
                // All marks are opaque pixels before Vision sees the page.
                // Recognized text remains in this scanner.
                let image = try protectedBitmap(page, geometry: geometry, covered: covered)
                let (box, transform) = try PageRendering.geometry(page)
                let lines = try PageRendering.recognizeBitmap(image, box: box, transform: transform)
                if lines.isEmpty { unreadable = true }
                for line in lines {
                    try Task.checkCancellation()
                    let rect = line.bounds.standardized
                    guard isVisible(rect) else { continue }
                    for match in detector.candidates(in: line.text, limit: maximum + 1) {
                        record(match, boxes: [rect], isOCR: true)
                    }
                }
            } catch is CancellationError { throw CancellationError() }
            catch { unreadable = true }
        }

        if !covered.isEmpty {
            if !covered.contains(where: { $0.contains(geometry.crop) }) {
                let fragments = try eligibleVectorFragments(on: page, crop: geometry.crop, covered: covered)
                if fragments.isEmpty { try scanOCR() }
                for fragment in fragments {
                    // A fragment has known safe line geometry but not an
                    // exact page-string offset. Keep scan and proposal in the
                    // authorized fragment instead of reconstructing page text.
                    for match in detector.candidates(in: fragment.text, limit: maximum + 1) {
                        record(match, boxes: [fragment.bounds], isOCR: false, protectedFragment: true)
                    }
                }
            }
        } else {
            let text = page.string ?? ""
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try scanOCR()
            } else {
                let raw = text as NSString
                let limit = max(64, maximum * 3 + 1)
                let matches = detector.candidates(in: text, limit: limit)
                if matches.count >= limit { more = true }
                for match in matches {
                    try Task.checkCancellation()
                    guard let selection = page.selection(for: match.range),
                          let selected = selection.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                          selected.range(of: raw.substring(with: match.range), options: [.caseInsensitive]) != nil else {
                        unreadable = true; continue
                    }
                    let boxes = selection.selectionsByLine().map { $0.bounds(for: page).standardized }
                    if boxes.isEmpty { unreadable = true }
                    record(match, boxes: boxes, isOCR: false)
                }
            }
        }

        for annotation in page.annotations where annotation.type == "FreeText" && !annotation.isPageDecoration
                                                && !annotation.isRedaction && annotation.novaRole != "mask" {
            try Task.checkCancellation()
            let rect = annotation.bounds.standardized
            // Geometry check intentionally comes before reading contents.
            guard isVisible(rect), let text = annotation.contents, !text.isEmpty else { continue }
            for match in detector.candidates(in: text, limit: maximum + 1) {
                record(match, boxes: [rect], isOCR: false)
            }
        }
        return PrivacyPageScan(findings: result, limitReached: more, unreadable: unreadable)
    }
}

struct PrivacyScanReport: Sendable {
    struct Marker: Sendable {
        let proposalID: UUID
        let pageNumber: Int
        let pageID: UUID
        let rectangles: [CGRect]
    }

    let id = UUID()
    let documentID: UUID
    let scannedPages: Int
    let failedPages: [Int]
    let coveredPages: [Int]
    let reviewedByModel: Bool
    let limitReached: Bool
    let markers: [Marker]

    var proposedCount: Int { markers.count }
    var targetPages: [Int] { Array(Set(markers.map(\.pageNumber))).sorted() }

    var summary: String {
        var text = "本机隐私扫描：已检查 \(scannedPages) 页，暂存 \(proposedCount) 处待审阅；尚未修改 PDF。"
        if !failedPages.isEmpty { text += " 第 \(Self.pageBag(failedPages)) 页没能完整读取，不能视作已排查。" }
        if limitReached { text += " 已达到单次建议上限，请缩小页码范围复查。" }
        if reviewedByModel { text += " 模型仅复核了匿名类型信息，没有收到原始内容。" }
        if proposedCount > 0 { text += " 逐条采纳或拒绝后，再另外导出真脱敏副本。" }
        else if failedPages.isEmpty && !limitReached { text += " 未找到新的规则匹配项；这不证明没有敏感信息。" }
        return text
    }

    @MainActor func hasAcceptedMarkers(in pdf: PDFController) -> Bool {
        guard documentID == pdf.session.id, !pdf.sessionClosed, pdf.canPerformPrimaryActions, !pdf.isLocked else { return false }
        return markers.contains { marker in
            guard let page = try? pdf.page(marker.pageNumber), pdf.session.record(for: page).id == marker.pageID else { return false }
            return marker.rectangles.allSatisfy { rect in
                page.annotations.contains { $0.isRedaction && $0.bounds.insetBy(dx: -0.05, dy: -0.05).contains(rect) }
            }
        }
    }

    @MainActor func canExport(in pdf: PDFController) -> Bool {
        let queued = Set(pdf.stagedDiff.hunks.map(\.id))
        return !markers.contains { queued.contains($0.proposalID) } && hasAcceptedMarkers(in: pdf)
    }

    @MainActor func exportAcceptedCopy(in pdf: PDFController, validating: @escaping @MainActor () -> Bool = { true }) {
        guard canExport(in: pdf) else {
            pdf.error = "请先完成这批脱敏建议的审阅，并至少采纳一处标记。"
            return
        }
        pdf.exportRedactedCopy(validating: { validating() && canExport(in: pdf) })
    }

    private static func pageBag(_ pages: [Int]) -> String {
        let listed = pages.prefix(10).map(String.init).joined(separator: "、")
        return listed + (pages.count > 10 ? "等 \(pages.count)" : "")
    }
}

enum PrivacyPlaybook {
    typealias Reviewer = @Sendable ([PrivacyReviewHint]) async throws -> [UUID: PrivacyReviewVerdict]
    static let maximumProposals = 200
    private static let maximumReviewerHints = 80

    @MainActor static func scanAndStage(in pdf: PDFController, pages: ClosedRange<Int>? = nil,
                                       only kinds: Set<PrivacyFindingKind>? = nil,
                                       reviewer: Reviewer? = nil) async throws -> PrivacyScanReport {
        try pdf.checkEditing()
        guard !pdf.sessionClosed, !pdf.isLocked, pdf.document.allowsCopying, pdf.count > 0 else {
            throw WorkspaceError("当前 PDF 不允许扫描文字。")
        }
        let numbers = pages ?? 1...pdf.count
        guard numbers.lowerBound > 0, numbers.upperBound <= pdf.count, numbers.count <= 6_000 else {
            throw WorkspaceError("隐私排查的页码范围无效或过大，请分段排查。")
        }
        let prior = pdf.revision
        let included = kinds ?? Set(PrivacyFindingKind.allCases.filter { $0 != .financialAmount })
        var failure = [Int](), covered = [Int]()
        var found = [(number: Int, finding: PrivacyPageFinding)]()
        var foundLimit = false
        let worker = PageWorker()
        for page in numbers {
            try Task.checkCancellation()
            guard !pdf.sessionClosed, !pdf.isLocked, pdf.canPerformPrimaryActions, pdf.document.allowsCopying, pdf.revision == prior else {
                throw WorkspaceError("文档或活动页面已变化，请重新运行隐私排查。")
            }
            guard let source = pdf.session.searchSource(at: page - 1) else { failure.append(page); continue }
            do {
                let results = try await worker.privacyFindings(source, maximum: maximumProposals + 1)
                if results.unreadable { failure.append(page) } else { covered.append(page) }
                if results.limitReached { foundLimit = true }
                for finding in results.findings where included.contains(finding.hint.kind) {
                    if found.count < maximumProposals { found.append((page, finding)) }
                    else { foundLimit = true }
                }
            } catch is CancellationError { throw CancellationError() }
            catch { failure.append(page) }
        }
        // Refit immutable visual boxes to live page geometry, then validate
        // overlaps against live annotations and other already staged proposals.
        try Task.checkCancellation()
        guard !pdf.sessionClosed, !pdf.isLocked, pdf.canPerformPrimaryActions, pdf.document.allowsCopying, pdf.revision == prior else {
            throw WorkspaceError("文档或活动页面已变化，请重新运行隐私排查。")
        }
        let hints = found.prefix(maximumReviewerHints).map { $0.finding.hint }
        var verdicts = [UUID: PrivacyReviewVerdict]()
        if let reviewer, !hints.isEmpty {
            do {
                let authorized = Set(hints.map(\.id))
                verdicts = try await reviewer(hints).filter { authorized.contains($0.key) }
            } catch is CancellationError { throw CancellationError() }
            catch { /* This optional step never prevents local review. */ }
        }
        try Task.checkCancellation()
        guard !pdf.sessionClosed, !pdf.isLocked, pdf.canPerformPrimaryActions, pdf.document.allowsCopying, pdf.revision == prior else {
            throw WorkspaceError("文档或活动页面已变化，请重新运行隐私排查。")
        }

        var geometryUsed = [Int: [CGRect]]()
        for hunk in pdf.stagedDiff.hunks {
            if case let .redaction(rects, _) = hunk.kind { geometryUsed[hunk.pageNumber, default: []].append(contentsOf: rects) }
        }
        var hunks = [ProposedHunk](), markers = [PrivacyScanReport.Marker]()
        for item in found {
            let page = try pdf.page(item.number)
            let geometry = try PageGeometryEngine(page)
            let existing = page.annotations.filter { $0.isRedaction || $0.novaRole == "mask" }
                .map { $0.bounds.insetBy(dx: -1.5, dy: -1.5) }
            let rects = item.finding.bounds.map { $0.applying(geometry.visualToPage).standardized }
            let alreadyRehearsed = geometryUsed[item.number, default: []]
            guard !rects.isEmpty, rects.allSatisfy({ rect in
                !rect.isEmpty && !rect.isNull && geometry.crop.insetBy(dx: -0.01, dy: -0.01).contains(rect)
                    && !existing.contains { $0.intersects(rect) }
                    && !alreadyRehearsed.contains { $0.intersects(rect) }
            }) else { continue }
            let hint = item.finding.hint
            var rationale = "本机检测：\(hint.kind.title)"
            if item.finding.isOCRLine { rationale += "（OCR，建议框覆盖整行）" }
            if item.finding.isProtectedFragment { rationale += "（建议框覆盖未遮蔽的行片段）" }
            if verdicts[hint.id] == .uncertain { rationale += " · 需人工重点核对" }
            let hunk = ProposedHunk(id: hint.id, pageNumber: item.number,
                                    anchorRect: rects.reduce(.null) { $0.union($1) }, rationale: rationale,
                                    kind: .redaction(rects: rects, token: "[已脱敏]"))
            geometryUsed[item.number, default: []].append(contentsOf: rects)
            hunks.append(hunk)
            markers.append(.init(proposalID: hunk.id, pageNumber: item.number,
                                 pageID: pdf.session.record(for: page).id, rectangles: rects))
        }
        pdf.stagedDiff.stage(hunks)
        return PrivacyScanReport(documentID: pdf.session.id, scannedPages: covered.count, failedPages: failure,
                                 coveredPages: covered, reviewedByModel: !verdicts.isEmpty,
                                 limitReached: foundLimit, markers: markers)
    }
}
