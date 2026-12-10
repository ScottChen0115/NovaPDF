import Foundation

/// A model-facing document label, never a local path. The same short label is
/// used by tabs, pills and clickable citations, so duplicate basenames remain
/// unambiguous without disclosing parent folders.
enum ProjectSourceLabel {
    static func clean(_ filename: String) -> String {
        let input = filename.precomposedStringWithCanonicalMapping.replacingOccurrences(of: "\\", with: "/")
        let leaf = input.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? ""
        var safe = ""
        for scalar in leaf.unicodeScalars {
            switch scalar {
            case "[", "【": safe += "("
            case "]", "】": safe += ")"
            case "\"": safe += "’"
            case "·": safe += "•"
            default:
                if CharacterSet.whitespacesAndNewlines.contains(scalar) { safe.append(" "); continue }
                if CharacterSet.controlCharacters.contains(scalar) || scalar.properties.generalCategory == .format { continue }
                safe.unicodeScalars.append(scalar)
            }
        }
        safe = safe.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if safe.lowercased().hasSuffix(".pdf") { safe.removeLast(4) }
        safe = safe.trimmingCharacters(in: .whitespacesAndNewlines)
        if safe.isEmpty || safe.allSatisfy({ $0 == "." }) { safe = "未命名" }
        return String(safe.prefix(88)) + ".pdf"
    }

    static func unique(filename: String, excluding names: [String]) -> String {
        let base = clean(filename)
        let occupied = Set(names.map { clean($0).folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX")) })
        func matches(_ name: String) -> Bool {
            occupied.contains(name.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX")))
        }
        guard matches(base) else { return base }
        let stem = base.dropLast(4)
        var ordinal = 2
        while true {
            let suffix = " (\(ordinal))"
            let candidate = String(stem.prefix(max(1, 88 - suffix.count))) + suffix + ".pdf"
            if !matches(candidate) { return candidate }
            ordinal += 1
        }
    }
}
