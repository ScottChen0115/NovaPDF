import AppKit
import Observation
import PDFKit

enum MarkupKind: String, Equatable, Sendable {
    case highlight, underline, strikeout

    var subtype: PDFAnnotationSubtype {
        switch self {
        case .highlight: .highlight
        case .underline: .underline
        case .strikeout: .strikeOut
        }
    }
}

enum OutlineDiffOp: Equatable, Sendable {
    case add(title: String, pageNumber: Int, parentPath: [Int])
    case rename(path: [Int], title: String)
    case delete(path: [Int])
}

struct ProposedHunk: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case replaceText(targetRects: [CGRect], oldText: String, newText: String, paragraphBounds: CGRect?)
        case replaceAnnotation(oldText: String, newText: String)
        case markup(rects: [CGRect], subtype: MarkupKind, ink: Ink, comment: String?)
        case note(point: CGPoint, text: String)
        case redaction(rects: [CGRect], token: String)
        case outline(operations: [OutlineDiffOp])
        case removeAnnotations(pageNumber: Int, filter: String)
        case decoration(style: Decoration, role: String, remove: Bool)
        case crop(pages: [Int], insets: CropInsets?)
        case organize(operation: String, pages: [Int], destination: Int?)
    }

    let id: UUID
    let pageNumber: Int
    let anchorRect: CGRect
    let rationale: String?
    let kind: Kind

    init(id: UUID = UUID(), pageNumber: Int, anchorRect: CGRect, rationale: String? = nil, kind: Kind) {
        self.id = id
        self.pageNumber = pageNumber
        self.anchorRect = anchorRect
        self.rationale = rationale
        self.kind = kind
    }
}

@MainActor @Observable
final class StagedDiffStore {
    private(set) var hunks: [ProposedHunk] = []
    var activeIndex = 0
    var activeHunk: ProposedHunk? { hunks.indices.contains(activeIndex) ? hunks[activeIndex] : nil }
    @ObservationIgnored weak var pdf: PDFController?
    @ObservationIgnored private var basedOnRevision: Int?

    func stage(_ incoming: [ProposedHunk]) {
        guard !incoming.isEmpty else { return }
        // Once a user edits/undoes independently, old anchors cannot be trusted.
        if !hunks.isEmpty, let pdf, let basedOnRevision, basedOnRevision != pdf.revision {
            rejectAll()
        }
        var seen = Set(hunks.map(\.id))
        let unique = incoming.filter { seen.insert($0.id).inserted }
        guard !unique.isEmpty else { return }
        basedOnRevision = pdf?.revision
        hunks.append(contentsOf: unique)
        activeIndex = 0
        reveal()
    }

    func step(_ delta: Int) {
        guard !hunks.isEmpty else { return }
        let current = hunks.indices.contains(activeIndex) ? activeIndex : 0
        let offset = delta % hunks.count
        activeIndex = (current + offset + hunks.count) % hunks.count
        reveal()
    }

    func acceptCurrent(in pdf: PDFController) throws {
        guard let hunk = activeHunk else { return }
        try validate(in: pdf)
        if let targetPage = try? pdf.page(hunk.pageNumber), !pdf.view.visiblePages.contains(targetPage) {
            pdf.jump(targetPage, rect: hunk.anchorRect.isEmpty ? nil : hunk.anchorRect)
        }
        let orderRevision = pdf.session.orderRevision
        let isReorderOperation: Bool = {
            if case let .organize(op, _, _) = hunk.kind { return op == "delete" || op == "move" }
            return false
        }()
        try pdf.applyStagedHunks([hunk])
        // A reorder (delete/move) invalidates every numerically anchored proposal.
        // In-place native page content rewrites preserve page indices and keep remaining hunks valid.
        if !isReorderOperation || pdf.session.orderRevision == orderRevision { basedOnRevision = pdf.revision }
        rejectCurrent()
    }

    func rejectCurrent() {
        guard hunks.indices.contains(activeIndex) else { return }
        hunks.remove(at: activeIndex)
        activeIndex = max(0, min(activeIndex, hunks.count - 1))
        if hunks.isEmpty { basedOnRevision = nil }
        reveal()
    }

    func acceptAll(in pdf: PDFController) throws {
        guard !hunks.isEmpty else { return }
        try validate(in: pdf)
        try pdf.applyStagedHunks(hunks)
        rejectAll()
    }

    func rejectAll() {
        hunks.removeAll()
        activeIndex = 0
        basedOnRevision = nil
        reveal()
    }

    private func validate(in pdf: PDFController) throws {
        try pdf.requirePrimaryDocument()
        guard !pdf.sessionClosed, !pdf.isLocked,
              self.pdf == nil || self.pdf === pdf,
              basedOnRevision == nil || basedOnRevision == pdf.revision else {
            throw WorkspaceError("文档已更改，不能应用旧的建议。请放弃并重新生成。")
        }
    }

    private func reveal() {
        guard let pdf else { return }
        if let hunk = activeHunk, let page = try? pdf.page(hunk.pageNumber) {
            pdf.jump(page, rect: hunk.anchorRect.isEmpty ? nil : hunk.anchorRect)
        }
        pdf.primary.refreshAdornments()
        pdf.secondary?.refreshAdornments()
    }
}

extension PDFController {
    /// Uses the same redaction bounds as sanitized rendering. A covered selection must
    /// not appear in a model request or an AI edit proposal, even transiently.
    func hasProtectedArea(_ rect: CGRect, on page: PDFPage) -> Bool {
        page.annotations.contains { $0.isRedaction && $0.bounds.insetBy(dx: -1, dy: -1).intersects(rect) }
    }

    func stageInlineText(pageNumber: Int, rects: [CGRect], oldText: String, newText: String,
                         paragraphBounds: CGRect? = nil) throws {
        let page = try page(pageNumber)
        guard !rects.isEmpty, !rects.contains(where: { hasProtectedArea($0, on: page) }) else {
            throw WorkspaceError("此选区不可用于 AI 改写。")
        }
        let box = rects.reduce(CGRect.null) { $0.union($1) }
        stagedDiff.stage([.init(pageNumber: pageNumber, anchorRect: box,
                               kind: .replaceText(targetRects: rects, oldText: oldText, newText: newText,
                                                  paragraphBounds: paragraphBounds))])
    }

    func proposedReplacements(pageNumber: Int, target: String, replacement: String, all: Bool,
                              rationale: String? = nil) throws -> [ProposedHunk] {
        try checkEditing()
        guard !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw WorkspaceError("请输入要替换的文字。")
        }
        let numbers = all ? Array(1...max(1, count)) : [pageNumber]
        var proposals = [ProposedHunk]()
        for number in numbers {
            try Task.checkCancellation()
            let page = try page(number)
            let masks = page.annotations.filter { $0.novaRole == "mask" }
            for range in Self.ranges(of: target, in: page.string ?? "") {
                guard let selection = page.selection(for: range) else { continue }
                let rects = selection.selectionsByLine().map { $0.bounds(for: page) }.filter { !$0.isEmpty }
                guard let first = rects.first, !rects.contains(where: { hasProtectedArea($0, on: page) }),
                      !masks.contains(where: { $0.bounds.contains(CGPoint(x: first.midX, y: first.midY)) }) else { continue }
                proposals.append(.init(pageNumber: number, anchorRect: rects.reduce(.null) { $0.union($1) },
                                       rationale: rationale,
                                       kind: .replaceText(targetRects: rects, oldText: selection.string ?? target,
                                                          newText: replacement, paragraphBounds: rects.count > 1 ? rects.reduce(.null) { $0.union($1) } : nil)))
                guard proposals.count <= 250 else { throw WorkspaceError("匹配超过 250 处，请缩小范围。") }
            }
            for item in page.annotations where item.type == "FreeText" && !item.isPageDecoration && !item.isRedaction
                && !hasProtectedArea(item.bounds, on: page) {
                let old = item.contents ?? ""
                guard !Self.ranges(of: target, in: old).isEmpty else { continue }
                let new = old.replacingOccurrences(of: target, with: replacement, options: .caseInsensitive)
                proposals.append(.init(pageNumber: number, anchorRect: item.bounds, rationale: rationale,
                                       kind: .replaceText(targetRects: [item.bounds], oldText: old, newText: new,
                                                          paragraphBounds: nil)))
                guard proposals.count <= 250 else { throw WorkspaceError("匹配超过 250 处，请缩小范围。") }
            }
        }
        guard !proposals.isEmpty else { throw WorkspaceError("没有找到可见的匹配文字。") }
        return proposals
    }

    func proposedMarkup(pageNumber: Int, quote: String, kind: MarkupKind, ink: Ink, comment: String?,
                        rationale: String? = nil) throws -> ProposedHunk {
        try checkEditing()
        let page = try page(pageNumber)
        let selection = try exactSelection(quote, on: page)
        let rects = selection.selectionsByLine().map { $0.bounds(for: page) }.filter { !$0.isEmpty }
        guard !rects.isEmpty, !rects.contains(where: { hasProtectedArea($0, on: page) }) else {
            throw WorkspaceError("未找到可安全高亮的引文。")
        }
        return .init(pageNumber: pageNumber, anchorRect: rects.reduce(.null) { $0.union($1) }, rationale: rationale,
                     kind: .markup(rects: rects, subtype: kind, ink: ink, comment: comment))
    }

    func proposedRedactions(_ matches: [Int: [NSRange]]) throws -> [ProposedHunk] {
        var hunks = [ProposedHunk]()
        for number in matches.keys.sorted() {
            let page = try page(number)
            for range in matches[number, default: []] where range.length > 0 {
                guard let selection = page.selection(for: range) else { continue }
                let rects = selection.selectionsByLine().map { $0.bounds(for: page) }
                    .filter { !$0.isEmpty && !hasProtectedArea($0, on: page) }
                guard !rects.isEmpty else { continue }
                hunks.append(.init(pageNumber: number, anchorRect: rects.reduce(.null) { $0.union($1) },
                                   kind: .redaction(rects: rects, token: "[已脱敏]")))
            }
        }
        return hunks
    }

    /// Prepare all operations before applying any. In particular, validation
    /// failure leaves PDFKit, the undo stack and the review queue unchanged.
    func applyStagedHunks(_ hunks: [ProposedHunk]) throws {
        guard !hunks.isEmpty else { return }
        var inserts = [(PDFPage, PDFAnnotation)]()
        var annotationEdits = [(PDFAnnotation, String?, String)]()
        var removals = [PDFAnnotation]()
        var crops = [(page: PDFPage, before: CGRect, after: CGRect)]()
        var rotations = [(page: PDFPage, before: Int, after: Int)]()
        var orders: (before: [PDFPage], after: [PDFPage])?
        var decoratedRoles = Set<String>()
        var overflows = false
        var someReflow = false
        var usedScannedFallback = false
        var oldOutline: OutlineSnapshot?
        var nextOutline: OutlineSnapshot?
        var replacedAreas = [Int: [CGRect]]()
        var newRedactions = [Int: [CGRect]]()
        var nativeEditsByPage = [ObjectIdentifier: (page: PDFPage, edits: [NativeTextEdit])]()
        var nativeEditPageOrder = [ObjectIdentifier]()

        for hunk in hunks {
            if case .redaction(let rects, _) = hunk.kind {
                newRedactions[hunk.pageNumber, default: []].append(contentsOf: rects)
            }
        }

        for hunk in hunks {
            let page = try page(hunk.pageNumber)
            func validate(_ rects: [CGRect], protectingContent: Bool = false) throws {
                let crop = page.bounds(for: .cropBox).union(page.bounds(for: .mediaBox))
                guard !rects.isEmpty, rects.allSatisfy({ r in
                    !r.isNull && !r.isEmpty && [r.minX, r.minY, r.maxX, r.maxY].allSatisfy(\.isFinite) && r.intersects(crop)
                }) else { throw WorkspaceError("建议变更的页面坐标无效。") }
                if protectingContent, rects.contains(where: { rect in
                    hasProtectedArea(rect, on: page) || newRedactions[hunk.pageNumber, default: []].contains { $0.intersects(rect) }
                }) {
                    throw WorkspaceError("建议变更与脱敏区域重叠。请先移除冲突的建议。")
                }
            }

            switch hunk.kind {
            case let .replaceText(rects, oldText, replacement, paragraphBounds):
                try checkEditing()
                try validate(rects, protectingContent: true)
                let overlaps = rects.contains { rect in
                    replacedAreas[hunk.pageNumber, default: []].contains { previous in
                        let intersection = previous.intersection(rect)
                        return !intersection.isEmpty && intersection.width > 0.5 && intersection.height > 0.5
                    }
                }
                guard !overlaps else { throw WorkspaceError("两条文字建议重叠，不能一次应用。") }
                replacedAreas[hunk.pageNumber, default: []].append(contentsOf: rects)
                if rects.count == 1, let item = page.annotations.reversed().first(where: {
                    $0.type == "FreeText" && !$0.isPageDecoration && $0.bounds == rects[0] && ($0.contents ?? "") == oldText
                }) {
                    annotationEdits.append((item, item.contents, replacement))
                    continue
                }
                let first = rects[0]
                guard !page.annotations.contains(where: { item in
                    item.novaRole == "mask" && rects.contains { rect in
                        item.bounds.contains(CGPoint(x: rect.midX, y: rect.midY))
                    }
                }) else { throw WorkspaceError("该处文字已被另一项编辑替换。") }

                if document.allowsDocumentAssembly {
                    let editItem: NativeTextEdit
                    if let paragraphBounds {
                        try validate([paragraphBounds], protectingContent: true)
                        let target = ParagraphEditTarget(bounds: paragraphBounds, lineRects: rects, text: oldText)
                        let (_, style) = paragraphDraft(page: page, target: target)
                        editItem = NativeTextEdit(
                            targetRects: rects,
                            newText: replacement,
                            format: style,
                            paragraphBounds: paragraphBounds,
                            originalTargetText: oldText
                        )
                        someReflow = true
                    } else {
                        let selection = page.selection(for: first)
                        let resolved = PDFFontMatcher.resolveFormat(
                            page: page, selection: selection, rect: first, textHint: oldText
                        )
                        editItem = NativeTextEdit(
                            targetRects: rects,
                            newText: replacement,
                            format: resolved.format,
                            baselineOrigin: resolved.baselineOrigin,
                            originalTargetText: oldText
                        )
                    }
                    let key = ObjectIdentifier(page)
                    if nativeEditsByPage[key] == nil {
                        nativeEditPageOrder.append(key)
                        nativeEditsByPage[key] = (page, [editItem])
                    } else {
                        nativeEditsByPage[key]?.edits.append(editItem)
                    }
                    continue
                }

                // Fallback only when the PDF restricts document assembly.
                if let paragraphBounds {
                    try validate([paragraphBounds], protectingContent: true)
                    let target = ParagraphEditTarget(bounds: paragraphBounds, lineRects: rects, text: oldText)
                    let (_, style) = paragraphDraft(page: page, target: target)
                    let (objects, overflow) = try prepareParagraphReflow(page: page, target: target, newText: replacement, format: style)
                    inserts += objects
                    overflows = overflows || overflow
                    someReflow = true
                    continue
                }
                let selection = page.selection(for: first)
                let resolved = PDFFontMatcher.resolveFormat(page: page, selection: selection, rect: first, textHint: oldText)
                let paper = PageRendering.paper(on: page, near: first)
                let draft = InlineDraft(page: page, bounds: first, text: replacement, paper: paper, initialFormat: resolved.format)
                let objects = replacementObjects(draft, format: resolved.format)
                guard let group = objects.last?.1.userName, objects.count >= 2 else {
                    throw WorkspaceError("不能为建议编辑创建可靠的底色遮罩。")
                }
                inserts += objects
                let textObject = inserts.removeLast()
                for rect in rects.dropFirst() {
                    let mask = rectangle(rect.insetBy(dx: -0.6, dy: -0.6),
                                         fill: PageRendering.paper(on: page, near: rect), stroke: .clear)
                    mask.tag("mask")
                    mask.userName = group
                    inserts.append((page, mask))
                }
                inserts.append(textObject)
            case let .replaceAnnotation(oldText, newText):
                try checkEditing()
                try validate([hunk.anchorRect], protectingContent: true)
                let candidates = page.annotations.filter {
                    ["Text", "FreeText"].contains($0.type ?? "") && !$0.isPageDecoration && !$0.isRedaction
                        && $0.bounds == hunk.anchorRect && ($0.contents ?? "") == oldText
                }
                guard candidates.count == 1, let item = candidates.first,
                      !annotationEdits.contains(where: { $0.0 === item }) else {
                    throw WorkspaceError("原批注无法唯一定位，或有重复建议。")
                }
                if let metadata = ParagraphReflowMetadata.read(item), let (draft, style) = reopenParagraph(item),
                   let target = draft.paragraph {
                    try validate(target.lineRects, protectingContent: true)
                    let old = group(item)
                    guard !removals.contains(where: { $0 === item }) else { throw WorkspaceError("整段存在重复编辑。") }
                    let (objects, overflow) = try prepareParagraphReflow(page: page, target: target, newText: newText, format: style,
                        preserveGroup: item.userName, preferredLineHeight: metadata.preferredLineHeight)
                    removals += old
                    inserts += objects
                    overflows = overflows || overflow
                    someReflow = true
                    continue
                }
                annotationEdits.append((item, item.contents, newText))
                if let popup = item.popup, popup.contents != nil { annotationEdits.append((popup, popup.contents, newText)) }
            case let .markup(rects, kind, ink, comment):
                try checkEditing()
                try validate(rects, protectingContent: true)
                let group = session.annotations.makeGroupID()
                for rect in rects {
                    let item = PDFAnnotation(bounds: rect, forType: kind.subtype, withProperties: nil)
                    item.userName = group
                    item.quadrilateralPoints = [
                        CGPoint(x: 0, y: rect.height), CGPoint(x: rect.width, y: rect.height),
                        .zero, CGPoint(x: rect.width, y: 0)
                    ].map { NSValue(point: $0) }
                    item.color = ink.color
                    item.contents = comment.flatMap { $0.isEmpty ? nil : $0 }
                    if item.contents != nil { attachPopup(to: item, page: page) }
                    inserts.append((page, item))
                }
            case let .note(point, text):
                try checkEditing()
                let bounds = CGRect(origin: point, size: hunk.anchorRect.size)
                try validate([bounds])
                guard bounds == hunk.anchorRect,
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw WorkspaceError("请输入便签内容。")
                }
                let item = PDFAnnotation(bounds: bounds, forType: .text, withProperties: nil)
                item.contents = text
                item.iconType = .comment
                item.color = Ink.yellow.color
                attachPopup(to: item, page: page)
                inserts.append((page, item))
            case let .redaction(rects, _):
                try checkEditing()
                try validate(rects)
                inserts += rects.map { (page, InkBuilder.redactionAnnotation(rect: $0.insetBy(dx: -1, dy: -1))) }
            case let .outline(operations):
                guard document.allowsDocumentAssembly else { throw WorkspaceError("此文档限制目录编辑。") }
                if oldOutline == nil { oldOutline = OutlineSnapshot.capture(document.outlineRoot) }
                guard let snapshot = nextOutline ?? oldOutline else { continue }
                nextOutline = try snapshot.applying(operations, in: self)
            case let .removeAnnotations(filterPageNumber, filter):
                try checkEditing()
                removals += try annotationsMatching(pageNumber: filterPageNumber, filter: filter)
            case let .decoration(style, role, remove):
                try checkEditing()
                guard decoratedRoles.insert(role).inserted, (0...1).contains(style.opacity), style.rotation.isFinite else {
                    throw WorkspaceError("水印或页眉页脚的参数重复或无效。")
                }
                for index in 0..<count {
                    let target = try self.page(index + 1)
                    removals += target.annotations.filter { $0.novaRole == role }
                    if !remove {
                        inserts += try decorations(style, role: role, page: target, number: index + 1).map { (target, $0) }
                    }
                }
            case let .crop(numbers, insets):
                guard document.allowsDocumentAssembly, !numbers.isEmpty, Set(numbers).count == numbers.count else {
                    throw WorkspaceError("无法裁剪所选页面。")
                }
                for number in numbers {
                    let target = try self.page(number)
                    guard !crops.contains(where: { $0.page === target }) else {
                        throw WorkspaceError("同一页面存在多条裁剪建议。")
                    }
                    let before = target.bounds(for: .cropBox)
                    let after = try insets.map { try proposedCropBounds($0, page: target, number: number) }
                        ?? target.bounds(for: .mediaBox)
                    crops.append((target, before, after))
                }
            case let .organize(operation, numbers, destination):
                guard document.allowsDocumentAssembly, !numbers.isEmpty, Set(numbers).count == numbers.count else {
                    throw WorkspaceError("请选择互不重复的页码。")
                }
                let selected = try numbers.sorted().map(self.page)
                switch operation {
                case "rotate_cw", "rotate_ccw":
                    let angle = operation == "rotate_cw" ? 90 : 270
                    for target in selected {
                        guard !rotations.contains(where: { $0.page === target }) else {
                            throw WorkspaceError("同一页面存在多条旋转建议。")
                        }
                        rotations.append((target, target.rotation, (target.rotation + angle) % 360))
                    }
                case "delete", "move":
                    guard orders == nil else { throw WorkspaceError("请分开审阅多项页面顺序调整。") }
                    let before = (0..<count).compactMap(document.page(at:))
                    var after = before.filter { !selected.contains($0) }
                    if operation == "move" {
                        guard let destination, (1...(after.count + 1)).contains(destination) else {
                            throw WorkspaceError("目标页码超出可移动范围。")
                        }
                        after.insert(contentsOf: selected, at: destination - 1)
                    }
                    guard !after.isEmpty else { throw WorkspaceError("文档至少需要保留一页。") }
                    if before != after { orders = (before, after) }
                default: throw WorkspaceError("未知的页面操作。")
                }
            }
        }

        // Execute native vector content-stream rewrites after all validations pass.
        var pageReplacements = [ObjectIdentifier: PDFPage]()
        var annotationRemap = [ObjectIdentifier: PDFAnnotation]()
        for key in nativeEditPageOrder {
            guard let entry = nativeEditsByPage[key] else { continue }
            let result = try PDFContentRewriter.replaceText(on: entry.page, edits: entry.edits)
            overflows = overflows || result.overflow
            usedScannedFallback = usedScannedFallback || result.usedScannedFallback
            pageReplacements[key] = result.page
            let oldAnnots = entry.page.annotations
            let newAnnots = result.page.annotations
            if oldAnnots.count == newAnnots.count {
                for (oldItem, newItem) in zip(oldAnnots, newAnnots) {
                    annotationRemap[ObjectIdentifier(oldItem)] = newItem
                }
            }
        }

        func mappedPage(_ page: PDFPage) -> PDFPage {
            pageReplacements[ObjectIdentifier(page)] ?? page
        }
        func mappedAnnotation(_ item: PDFAnnotation) -> PDFAnnotation {
            annotationRemap[ObjectIdentifier(item)] ?? item
        }

        let remappedInserts = inserts.map { (mappedPage($0.0), $0.1) }
        let remappedRemovals = removals.map(mappedAnnotation)
        let remappedUpdates = annotationEdits.map { (mappedAnnotation($0.0), $0.1, $0.2) }
        let remappedCrops = crops.map { (page: mappedPage($0.page), before: $0.before, after: $0.after) }
        let remappedRotations = rotations.map { (page: mappedPage($0.page), before: $0.before, after: $0.after) }

        if !pageReplacements.isEmpty {
            let currentOutline = oldOutline ?? OutlineSnapshot.capture(document.outlineRoot)
            let baseTargetOutline = nextOutline ?? currentOutline
            if !currentOutline.roots.isEmpty || nextOutline != nil {
                func remapNode(_ node: OutlineSnapshot.Node) -> OutlineSnapshot.Node {
                    let next = node.page.flatMap { pageReplacements[ObjectIdentifier($0)] }
                    return .init(title: node.title, page: next ?? node.page, point: node.point, children: node.children.map(remapNode))
                }
                if oldOutline == nil { oldOutline = currentOutline }
                nextOutline = OutlineSnapshot(roots: baseTargetOutline.roots.map(remapNode))
            }
        }

        let finalOrderChange: (before: [PDFPage], after: [PDFPage])?
        if let existingOrder = orders {
            let deletedPages = Set(existingOrder.before).subtracting(existingOrder.after)
            let nativePages = Set(nativeEditsByPage.values.map(\.page))
            guard deletedPages.isDisjoint(with: nativePages) else {
                throw WorkspaceError("删除页面与其他建议冲突，请分开审阅。")
            }
            finalOrderChange = (existingOrder.before, existingOrder.after.map(mappedPage))
        } else if !pageReplacements.isEmpty {
            let before = (0..<count).compactMap(document.page(at:))
            finalOrderChange = (before, before.map(mappedPage))
        } else {
            finalOrderChange = nil
        }

        let insertions = remappedInserts.flatMap { page, item in [(page, item)] + (item.popup.map { [(page, $0)] } ?? []) }
        let removedItems = remappedRemovals.flatMap { [$0] + ($0.popup.map { [$0] } ?? []) }
        let removedIDs = Set(removedItems.map(ObjectIdentifier.init))
        let updates = remappedUpdates
        let outlineBefore = oldOutline
        let outlineAfter = nextOutline
        let cropChanges = remappedCrops
        let rotationChanges = remappedRotations
        let orderChange = finalOrderChange
        let shouldUpdateNotice = someReflow || usedScannedFallback
        let notice: String? = overflows
            ? ParagraphReflowEngine.overflowNotice
            : (usedScannedFallback ? PDFContentRewriter.scannedFallbackNotice : nil)
        let changedPages = Set(remappedInserts.map(\.0) + updates.compactMap { $0.0.page } + removedItems.compactMap(\.page)
                               + cropChanges.map(\.page) + rotationChanges.map(\.page))
        if let existingOrder = orders {
            let deletedPages = Set(existingOrder.before).subtracting(existingOrder.after)
            guard deletedPages.isDisjoint(with: changedPages), deletedPages.isEmpty || outlineAfter == nil else {
                throw WorkspaceError("删除页面与其他建议冲突，请分开审阅。")
            }
        }
        let insertionsByPage = Dictionary(grouping: insertions) { $0.0 }
        let annotationPages = Set(insertionsByPage.keys).union(removedItems.compactMap(\.page))
        let annotationChanges = annotationPages.map { page in
            let before = page.annotations
            let after = before.filter { !removedIDs.contains(ObjectIdentifier($0)) }
                + (insertionsByPage[page] ?? []).map(\.1)
            return (page: page, before: before, after: after)
        }
        func restoreAnnotations(on page: PDFPage, _ order: [PDFAnnotation]) {
            let current = page.annotations
            let prefix = zip(current, order).prefix { $0 === $1 }.count
            for item in current.dropFirst(prefix).reversed() { page.removeAnnotation(item) }
            for item in order.dropFirst(prefix) where !page.annotations.contains(item) { page.addAnnotation(item) }
        }
        let delta = orderChange.map { DocumentDelta.order(before: $0.before, after: $0.after) } ?? .content(changedPages)
        guard !changedPages.isEmpty || orderChange != nil || outlineAfter != nil else { return }
        if let selected, removedIDs.contains(ObjectIdentifier(selected)) { select(nil) }
        edit(hunks.count == 1 ? "采纳 AI 建议" : "采纳全部 AI 建议", delta: delta) { [weak self] in
            for item in annotationChanges { restoreAnnotations(on: item.page, item.after) }
            if shouldUpdateNotice { self?.paragraphNotice = notice }
            for (item, _, after) in updates { item.contents = after }
            for crop in cropChanges { crop.page.setBounds(crop.after, for: .cropBox) }
            for rotation in rotationChanges { rotation.page.rotation = rotation.after }
            if let orderChange {
                self?.session.invalidate(changedPages)
                self?.installOrder(orderChange.after)
            }
            if let outlineAfter {
                self?.document.outlineRoot = outlineAfter.buildOutline()
                self?.refreshOutline()
            }
        } revert: { [weak self] in
            if let orderChange { self?.installOrder(orderChange.before) }
            for item in annotationChanges { restoreAnnotations(on: item.page, item.before) }
            if shouldUpdateNotice { self?.paragraphNotice = nil }
            for (item, before, _) in updates { item.contents = before }
            for crop in cropChanges { crop.page.setBounds(crop.before, for: .cropBox) }
            for rotation in rotationChanges { rotation.page.rotation = rotation.before }
            if orderChange != nil { self?.session.invalidate(changedPages) }
            if let outlineBefore {
                self?.document.outlineRoot = outlineBefore.buildOutline()
                self?.refreshOutline()
            }
        }
    }
}

extension OutlineSnapshot {
    func applying(_ operations: [OutlineDiffOp], in pdf: PDFController) throws -> Self {
        func transform(_ nodes: [Node], _ path: ArraySlice<Int>, _ f: (inout [Node], Int) -> Void) throws -> [Node] {
            guard let index = path.first, nodes.indices.contains(index) else { throw WorkspaceError("书签路径无效。") }
            var result = nodes
            if path.count == 1 { f(&result, index) }
            else {
                let node = nodes[index]
                result[index] = .init(title: node.title, page: node.page, point: node.point,
                                      children: try transform(node.children, path.dropFirst(), f))
            }
            return result
        }
        func validTitle(_ value: String) throws -> String {
            let label = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty else { throw WorkspaceError("请输入书签标题。") }
            return label
        }
        var nodes = roots
        for op in operations {
            switch op {
            case let .add(title, number, parent):
                let page = try pdf.page(number)
                let box = page.bounds(for: .cropBox)
                let node = Node(title: try validTitle(title), page: page, point: .init(x: box.minX, y: box.maxY), children: [])
                if parent.isEmpty { nodes.append(node) }
                else {
                    nodes = try transform(nodes, parent[...]) { list, i in
                        let old = list[i]
                        list[i] = .init(title: old.title, page: old.page, point: old.point, children: old.children + [node])
                    }
                }
            case let .rename(path, title):
                let label = try validTitle(title)
                nodes = try transform(nodes, path[...]) { list, i in
                    let old = list[i]
                    list[i] = .init(title: label, page: old.page, point: old.point, children: old.children)
                }
            case let .delete(path):
                nodes = try transform(nodes, path[...]) { list, i in list.remove(at: i) }
            }
        }
        return .init(roots: nodes)
    }
}
