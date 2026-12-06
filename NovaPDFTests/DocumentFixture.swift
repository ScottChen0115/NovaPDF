import Foundation

/// A deterministic, two-column PDF written page by page. No user's documents are needed.
enum DocumentFixture {
    static func url() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("pdf")
    }

    static func write(to url: URL, pages: Int, annotations: (Int) -> String = { _ in "" }) throws {
        let output = try FileHandle(forWritingTo: createFile(at: url))
        defer { try? output.close() }
        var offsets = [Int](repeating: 0, count: 4 + pages * 2)
        var position = 0
        func put(_ line: String) throws {
            let data = Data(line.utf8)
            try output.write(contentsOf: data)
            position += data.count
        }
        func object(_ n: Int, _ body: String) throws {
            offsets[n] = position
            try put("\(n) 0 obj\n\(body)\nendobj\n")
        }
        try put("%PDF-1.4\n")
        try object(1, "<< /Type /Catalog /Pages 2 0 R >>")
        let children = (0..<pages).map { "\(4 + 2 * $0) 0 R" }.joined(separator: " ")
        try object(2, "<< /Type /Pages /Kids [\(children)] /Count \(pages) >>")
        try object(3, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>")
        let lines = (0..<40).map { "(Column text, line \($0 + 1).) Tj T*" }.joined(separator: "\n")
        for i in 0..<pages {
            let id = 4 + i * 2
            let content = [40, 320].map {
                "BT /F 11 Tf 15 TL \($0) 735 Td (Page \(i + 1)) Tj T*\n\(lines)\nET\n"
            }.joined()
            let additions = annotations(i)
            let entries = additions.isEmpty ? "" : " " + additions
            try object(id, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792]\(entries) /Resources << /Font << /F 3 0 R >> >> /Contents \(id + 1) 0 R >>")
            try object(id + 1, "<< /Length \(content.utf8.count) >>\nstream\n\(content)endstream")
        }
        let xref = position
        try put("xref\n0 \(offsets.count)\n0000000000 65535 f \n")
        for offset in offsets.dropFirst() { try put(String(format: "%010d 00000 n \n", offset)) }
        try put("trailer\n<< /Size \(offsets.count) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n")
    }

    private static func createFile(at url: URL) throws -> URL {
        try Data().write(to: url, options: .withoutOverwriting)
        return url
    }
}
