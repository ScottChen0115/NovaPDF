import SwiftUI
import PDFKit

enum WorkspaceMode: String, CaseIterable { case read = "阅读", edit = "编辑", annotate = "批注", pages = "页面" }
enum SidebarTab: String, CaseIterable {
    case pages = "缩略图", outline = "目录", annotations = "批注", project = "项目"
    var symbol: String {
        switch self { case .pages: "rectangle.grid.1x2"; case .outline: "list.bullet.indent"; case .annotations: "text.bubble"; case .project: "folder.badge.gearshape" }
    }
}
enum Ink: String, CaseIterable, Sendable {
    case yellow, mint, sky, rose, lavender
    var title: String { switch self { case .yellow: "琥珀黄"; case .mint: "薄荷绿"; case .sky: "天空蓝"; case .rose: "珊瑚粉"; case .lavender: "淡紫" } }
    var color: NSColor {
        let rgb: (CGFloat, CGFloat, CGFloat) = switch self {
        case .yellow: (1, 0.84, 0.32)
        case .mint: (0.39, 0.85, 0.68)
        case .sky: (0.43, 0.75, 0.99)
        case .rose: (0.98, 0.58, 0.70)
        case .lavender: (0.72, 0.61, 0.93)
        }
        return NSColor(srgbRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: 0.60)
    }
}
struct WorkspaceError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
struct WorkspaceToast: Identifiable, Equatable {
    enum Action: Equatable {
        case openSettings
        case switchToPrimary
        var title: String {
            switch self {
            case .openSettings: "打开设置…"
            case .switchToPrimary: "切回主文档"
            }
        }
    }
    let id = UUID()
    let message: String
    let symbol: String
    let isWarning: Bool
    let action: Action?
}
struct OutlineEntry: Identifiable {
    let id = UUID()
    let path: [Int]
    let title: String
    let page: PDFPage?
    let children: [OutlineEntry]?
    init(node: PDFOutline, path: [Int] = []) {
        self.path = path
        title = node.label ?? "未命名章节"
        page = (node.destination ?? (node.action as? PDFActionGoTo)?.destination)?.page
        let items = (0..<node.numberOfChildren).compactMap { index -> OutlineEntry? in
            guard let child = node.child(at: index) else { return nil }
            return OutlineEntry(node: child, path: path + [index])
        }
        children = items.isEmpty ? nil : items
    }
    static func rootChildren(of root: PDFOutline?) -> [OutlineEntry] {
        guard let root else { return [] }
        return (0..<root.numberOfChildren).compactMap { index -> OutlineEntry? in
            guard let child = root.child(at: index) else { return nil }
            return OutlineEntry(node: child, path: [index])
        }
    }
}
enum PageGeometry {
    static func point(x: Double, y: Double, in box: CGRect) throws -> CGPoint {
        guard (0...1).contains(x), (0...1).contains(y), !box.isEmpty else {
            throw WorkspaceError("页面坐标比例必须在 0 到 1 之间。")
        }
        return CGPoint(x: box.minX + x * box.width, y: box.minY + y * box.height)
    }
}

