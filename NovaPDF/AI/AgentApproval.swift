import Foundation

enum PendingApproval: Equatable {
    case deletePages([Int])
    case cropPages(pages: [Int], insets: CropInsets?)
    case markRedactions(pattern: String, matchCount: Int)
    case sharePageImage(page: Int, region: Bool, host: String)

    var title: String {
        switch self {
        case .deletePages(let pages): "删除 \(pages.count) 页？"
        case .cropPages(let pages, let insets): insets == nil ? "重置 \(pages.count) 页裁剪？" : "裁剪 \(pages.count) 页？"
        case .markRedactions(_, let count): "标记 \(count) 处待脱敏内容？"
        case .sharePageImage: "发送页面图像？"
        }
    }
    var detail: String {
        switch self {
        case .deletePages(let pages): return Self.describe(pages)
        case .cropPages(let pages, let insets):
            if let i = insets {
                return Self.describe(pages) + "\n上 \(i.top) · 下 \(i.bottom) · 左 \(i.left) · 右 \(i.right) pt"
            }
            return Self.describe(pages)
        case .markRedactions(let pattern, _): return "匹配「\(pattern)」。标记可撤销，导出副本需另行操作。"
        case .sharePageImage(let page, let region, let host):
            return "将第 \(page) 页\(region ? "选区" : "整页")的图像发送至 \(host)。"
        }
    }
    var isDestructive: Bool {
        if case .deletePages = self { return true }
        return false
    }
    var confirmTitle: String {
        switch self {
        case .deletePages: "确认删除"
        case .cropPages(_, let insets): insets == nil ? "确认重置" : "确认裁剪"
        case .markRedactions: "确认标记"
        case .sharePageImage: "允许发送"
        }
    }
    private static func describe(_ pages: [Int]) -> String {
        "第 " + pages.prefix(18).map(String.init).joined(separator: "、") + (pages.count > 18 ? " 等页" : " 页")
    }
}

enum ContextBudget {
    static func toolText(_ text: String, page: Int?) -> String {
        guard text.count > 16_000 else { return text }
        let prefix = text.prefix(15_800)
        let boundary = prefix.lastIndex(of: "\n").flatMap { prefix.distance(from: prefix.startIndex, to: $0) > 8_000 ? $0 : nil }
        let retained = boundary.map { String(prefix[..<$0]) } ?? String(prefix)
        let pageHint = page.map { "，起始参考页 \($0)" } ?? ""
        return retained + "\n[结果已截断\(pageHint)。请用页码或范围查询后续内容。]"
    }

    static func compact(_ history: [ChatMessage]) -> [ChatMessage] {
        let turns = history.indices.filter { history[$0].role == "user" }
        let preserve = turns.suffix(2).first ?? 0
        var result = history
        var remaining = 72_000
        var imageBudget = 2
        for index in result.indices.reversed() where result[index].role == "tool" {
            if result[index].jpeg != nil {
                if index < preserve || imageBudget == 0 {
                    result[index].jpeg = nil
                    result[index].content += " [先前图像已从上下文移除。]"
                } else { imageBudget -= 1 }
            }
            let limit = min(remaining, index < preserve ? 550 : 16_000)
            if result[index].content.count > limit {
                result[index].content = String(result[index].content.prefix(max(0, limit))) + "\n[工具原文已压缩]"
            }
            remaining = max(0, remaining - result[index].content.count)
        }
        return result
    }
}
