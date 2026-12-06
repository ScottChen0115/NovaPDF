import CoreGraphics
import Foundation

/// Built on a private Quartz reader. Only page numbers and group names cross
/// the isolation boundary. Unknown PDF structures fall back to PDFKit discovery.
struct SourceAnnotationIndex: Sendable {
    var pages = IndexSet()
    var groups = [String: IndexSet]()

    static func read(_ lease: SnapshotLease) -> Self? {
        guard let file = CGPDFDocument(lease.url as CFURL), !file.isEncrypted, file.numberOfPages > 0 else { return nil }
        var index = Self()
        for offset in 0..<file.numberOfPages {
            guard !Task.isCancelled else { return nil }
            guard let dictionary = file.page(at: offset + 1)?.dictionary else { return nil }
            var entries: CGPDFArrayRef?
            guard CGPDFDictionaryGetArray(dictionary, "Annots", &entries), let entries else { continue }
            index.pages.insert(offset)
            for i in 0..<CGPDFArrayGetCount(entries) {
                var annotation: CGPDFDictionaryRef?
                var author: CGPDFStringRef?
                guard CGPDFArrayGetDictionary(entries, i, &annotation), let annotation,
                      CGPDFDictionaryGetString(annotation, "T", &author), let author,
                      let name = CGPDFStringCopyTextString(author) as String?, name.hasPrefix("NovaPDF.group.") else { continue }
                index.groups[name, default: IndexSet()].insert(offset)
            }
        }
        return index
    }
}
