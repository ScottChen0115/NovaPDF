import CoreGraphics
import Foundation

/// Built on a private Quartz reader. Only page numbers and group names cross
/// the isolation boundary. Unknown PDF structures fall back to PDFKit discovery.
struct SourceAnnotationIndex: Sendable {
    var editablePages = IndexSet()
    var hasRedactions = false
    var folioPages = IndexSet()
    var groups = [String: IndexSet]()

    static func read(_ lease: SnapshotLease) -> Self? {
        guard let file = CGPDFDocument(lease.url as CFURL), !file.isEncrypted, file.numberOfPages > 0 else { return nil }
        var index = Self()
        for offset in 0..<file.numberOfPages {
            guard !Task.isCancelled else { return nil }
            guard let dictionary = file.page(at: offset + 1)?.dictionary else { return nil }
            var entries: CGPDFArrayRef?
            guard CGPDFDictionaryGetArray(dictionary, "Annots", &entries), let entries else { continue }
            for i in 0..<CGPDFArrayGetCount(entries) {
                var annotation: CGPDFDictionaryRef?
                var author: CGPDFStringRef?
                guard CGPDFArrayGetDictionary(entries, i, &annotation), let annotation else { continue }
                var subtype: UnsafePointer<CChar>?
                if CGPDFDictionaryGetName(annotation, "Subtype", &subtype), let subtype,
                   ["Link", "Widget", "Popup"].contains(String(cString: subtype)) { continue }
                index.editablePages.insert(offset)
                var roleString: CGPDFStringRef?
                var roleName: UnsafePointer<CChar>?
                let role: String?
                if CGPDFDictionaryGetString(annotation, "NovaRole", &roleString), let roleString {
                    role = CGPDFStringCopyTextString(roleString) as String?
                } else if CGPDFDictionaryGetName(annotation, "NovaRole", &roleName), let roleName {
                    role = String(cString: roleName)
                } else { role = nil }
                if role == "folio" { index.folioPages.insert(offset) }
                if role == "redaction" { index.hasRedactions = true }
                guard
                      CGPDFDictionaryGetString(annotation, "T", &author), let author,
                      let name = CGPDFStringCopyTextString(author) as String?, name.hasPrefix("NovaPDF.group.") else { continue }
                index.groups[name, default: IndexSet()].insert(offset)
            }
        }
        return index
    }
}
