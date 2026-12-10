import PDFKit

extension PDFController {
    /// Inspect the *current* page geometry at the moment a selection leaves the
    /// UI. A selection cached before a redaction is never a grant to share it.
    func safeSelectionText(_ selection: PDFSelection?) -> String? {
        guard !sessionClosed, !isLocked, document.allowsCopying, let selection,
              !selection.pages.isEmpty else { return nil }
        for page in selection.pages {
            guard number(of: page) != nil else { return nil }
            let protected = page.annotations.filter { $0.isRedaction || $0.novaRole == "mask" }
            if !protected.isEmpty {
                let rect = selection.bounds(for: page).standardized
                guard !rect.isEmpty, !rect.isInfinite, !rect.isNull,
                      !protected.contains(where: { $0.bounds.insetBy(dx: -1.5, dy: -1.5).intersects(rect) })
                else { return nil }
            }
        }
        return selection.string
    }
}
