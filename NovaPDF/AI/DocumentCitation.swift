import PDFKit
import SwiftUI

struct DocumentCitation: Equatable {
    let page: Int
    let quote: String?
    let documentName: String?


    var url: URL? {
        var components = URLComponents()
        components.scheme = "novapdf-cite"
        components.host = "page"
        components.path = "/\(page)"
        var items = [URLQueryItem]()
        if let quote { items.append(.init(name: "q", value: quote)) }
        if let documentName { items.append(.init(name: "doc", value: documentName)) }
        components.queryItems = items.isEmpty ? nil : items
        return components.url
    }

    init(page: Int, quote: String?, documentName: String? = nil) {
        self.page = page
        self.quote = quote
        self.documentName = documentName
    }

    init?(url: URL) {
        guard url.scheme == "novapdf-cite", url.host == "page",
              let page = Int(url.lastPathComponent), page > 0 else { return nil }
        self.page = page
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        quote = items?.first { $0.name == "q" }?.value
        documentName = items?.first { $0.name == "doc" }?.value
    }

    static func link(_ content: inout AttributedString) {
        // Work on parsed runs so fenced and inline code, and existing links, stay intact.
        let source = String(content.characters)
        let pattern = /\[(?:(?:([^\[\]·\r\n]{1,180})\s*·\s*)?[pP]\.?\s*([0-9]+)(?:\s+"([^"\n]{1,240})")?|第\s*([0-9]+)\s*页)\]/
        for match in source.matches(of: pattern).reversed() {
            let (_, label, first, quote, chinese) = match.output
            guard let number = Int(first ?? chinese ?? ""), number > 0,
                  let lower = AttributedString.Index(match.range.lowerBound, within: content),
                  let upper = AttributedString.Index(match.range.upperBound, within: content),
                  let url = DocumentCitation(page: number, quote: quote.map(String.init),
                      documentName: label.map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }).url else { continue }
            let range = lower..<upper
            guard content[range].runs.allSatisfy({
                $0.link == nil && $0.inlinePresentationIntent?.contains(.code) != true
            }) else { continue }
            content[range].link = url
            content[range].foregroundColor = DesignTokens.accentPrimary
            content[range].backgroundColor = DesignTokens.accentSoft
        }
    }
}

extension PDFController {
    func revealWorkspaceCitation(_ citation: DocumentCitation) {
        let labels = WorkspaceSourceLabels(pdf: self)
        if let label = citation.documentName {
            guard let item = labels.resolve(label) else {
                error = "引用中的文档不在当前工作区：\(label)"
                return
            }
            if let id = item.id {
                project.navigate(to: id, pageNumber: citation.page, quote: citation.quote)
            } else {
                project.select(nil)
                revealCitation(citation.page, quote: citation.quote)
            }
        } else {
            // A legacy page-only reference in the editable document must not
            // drift to whichever linked tab happens to be visible today.
            project.select(nil)
            revealCitation(citation.page, quote: citation.quote)
        }
    }

    func revealCitation(_ number: Int, quote: String?) {
        guard let page = try? page(number) else { return }
        let reader = view
        let candidate = document.allowsCopying ? quote.flatMap { try? exactSelection($0, on: page) } : nil
        let crop = page.bounds(for: .cropBox)
        let selected = candidate.flatMap { selection in
            safeSelectionText(selection) != nil && crop.contains(selection.bounds(for: page)) ? selection : nil
        }
        let bounds = selected?.bounds(for: page)
        let target = bounds.flatMap { $0.isNull || $0.isEmpty ? nil : $0 }
        jump(page, rect: target)
        if let target, let scroll = reader.documentView?.enclosingScrollView {
            let clip = scroll.contentView
            let rect = clip.convert(reader.convert(target, from: page), from: reader)
            var centered = clip.bounds
            centered.origin = CGPoint(x: rect.midX - centered.width / 2, y: rect.midY - centered.height / 2)
            clip.scroll(to: clip.constrainBoundsRect(centered).origin)
            scroll.reflectScrolledClipView(clip)
        }
        let lines = selected?.selectionsByLine().map { $0.bounds(for: page) } ?? []
        reader.pulseCitation(on: page, bounds: lines)
    }
}

extension ReadingView {
    func pulseCitation(on page: PDFPage, bounds: [CGRect]) {
        citationTask?.cancel()
        let start = ProcessInfo.processInfo.systemUptime
        citationPulse = (page, bounds, start)
        overlay.needsDisplay = true
        citationTask = Task { [weak self] in
            let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            repeat {
                try? await Task.sleep(for: .milliseconds(reduced ? 1200 : 33))
                guard !Task.isCancelled, let self else { return }
                self.overlay.needsDisplay = true
            } while ProcessInfo.processInfo.systemUptime - start < 1.2
            self?.citationPulse = nil
        }
    }

    func drawCitation() {
        guard let (page, rects, start) = citationPulse, visiblePages.contains(page) else { return }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let alpha = reduced ? 0.26 : 0.14 + 0.22 * sin(.pi * min(1, elapsed / 1.2))
        let crop = page.bounds(for: .cropBox)
        let regions = rects.isEmpty ? [crop] : rects
        for region in regions {
            let hit = region.intersection(crop)
            guard !hit.isNull, !hit.isEmpty else { continue }
            let path = NSBezierPath(roundedRect: convert(hit, from: page), xRadius: 3, yRadius: 3)
            if !rects.isEmpty { DesignTokens.accentNSColor.withAlphaComponent(alpha).setFill(); path.fill() }
            DesignTokens.accentNSColor.withAlphaComponent(alpha + 0.25).setStroke()
            path.lineWidth = 2
            path.stroke()
        }
    }
}
