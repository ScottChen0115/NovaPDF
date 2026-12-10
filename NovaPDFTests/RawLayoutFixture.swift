import Foundation

/// Native PDF text operators, with the declared boxes retained exactly. Do not
/// use PDFKit's reserializer to make test inputs with negative crop origins.
enum RawLayoutFixture {
    static func textPage(_ lines: [(x: Int, y: Int, size: Int, text: String)]) -> String {
        lines.map { line in
            let escaped = line.text.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "(", with: "\\(").replacingOccurrences(of: ")", with: "\\)")
            return "BT /F \(line.size) Tf 1 0 0 1 \(line.x) \(line.y) Tm (\(escaped)) Tj ET"
        }.joined(separator: "\n")
    }

    static func data(streams: [String], boxes: String = "/MediaBox [0 0 612 792]",
                     rotations: [Int] = [], annotations: [Int: String] = [:]) -> Data {
        precondition(!streams.isEmpty)
        let pages = streams.indices.map { "\(4 + 2 * $0) 0 R" }.joined(separator: " ")
        var objects = [
            "<< /Type /Catalog /Pages 2 0 R >>",
            "<< /Type /Pages /Count \(streams.count) /Kids [\(pages)] >>",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"
        ]
        for (index, stream) in streams.enumerated() {
            let angle = rotations.indices.contains(index) ? rotations[index] : 0
            objects.append("<< /Type /Page /Parent 2 0 R \(boxes) /Rotate \(angle) /Resources << /Font << /F 3 0 R >> >> /Contents \(5 + 2 * index) 0 R \(annotations[index] ?? "") >>")
            objects.append("<< /Length \(stream.utf8.count) >>\nstream\n\(stream)\nendstream")
        }
        var data = Data("%PDF-1.4\n".utf8), offsets = [Int]()
        for (index, object) in objects.enumerated() {
            offsets.append(data.count)
            data.append(contentsOf: "\(index + 1) 0 obj\n\(object)\nendobj\n".utf8)
        }
        let start = data.count
        let xref = offsets.map { String(format: "%010d 00000 n \n", $0) }.joined()
        data.append(contentsOf: "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n\(xref)trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(start)\n%%EOF\n".utf8)
        return data
    }
}
