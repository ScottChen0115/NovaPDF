import Darwin
import Foundation
import OSLog
import PDFKit

let documentSignposts = OSSignposter(subsystem: "studio.novapdf.app", category: "Document")

/// Both the UI and worker readers open the same immutable generation. An atomic save,
/// external replacement or security-scope expiry cannot change it underneath a worker.
final class SnapshotLease: Sendable {
    let url: URL
    private let directory: URL

    init(copying source: URL) throws {
        let fm = FileManager.default
        directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        url = directory.appendingPathComponent("source.pdf")
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        do {
            if clonefile(source.path, url.path, 0) != 0 { try fm.copyItem(at: source, to: url) }
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: directory)
    }
}

enum DocumentFileStore {
    static func open(_ url: URL) throws -> (PDFDocument, SnapshotLease) {
        let interval = documentSignposts.beginInterval("Open PDF")
        defer { documentSignposts.endInterval("Open PDF", interval) }
        let lease = try SnapshotLease(copying: url)
        guard let pdf = PDFDocument(url: lease.url), pdf.isLocked || pdf.pageCount > 0 else {
            throw WorkspaceError("文档为空或已损坏。")
        }
        return (pdf, lease)
    }
}
