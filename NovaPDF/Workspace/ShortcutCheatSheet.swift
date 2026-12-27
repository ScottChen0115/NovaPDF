import AppKit
import SwiftUI

/// Single, app-wide panel: help is available even when no PDF window is open.
@MainActor final class ShortcutReferenceController {
    static let panelID = NSUserInterfaceItemIdentifier("NovaPDF.ShortcutCheatSheet")
    private var panel: ShortcutReferencePanel?

    func show() {
        if panel == nil {
            let window = ShortcutReferencePanel(contentRect: NSRect(x: 0, y: 0, width: 620, height: 410),
                                                styleMask: [.titled, .closable, .resizable, .utilityWindow],
                                                backing: .buffered, defer: false)
            window.identifier = Self.panelID
            window.title = "快捷键列表"
            window.contentViewController = NSHostingController(rootView: ShortcutCheatSheet())
            window.contentMinSize = NSSize(width: 500, height: 320)
            window.setContentSize(NSSize(width: 620, height: 410))
            window.isReleasedWhenClosed = false
            window.center()
            panel = window
        }
        panel?.makeKeyAndOrderFront(nil)
    }
}

@MainActor private final class ShortcutReferencePanel: NSPanel {
    override func cancelOperation(_ sender: Any?) { close() }
}

enum ShortcutChapter: String, CaseIterable, Identifiable {
    case reading = "阅读", editing = "编辑", review = "画布 Diff", inline = "原位 AI", project = "多文档"
    var id: Self { self }
    var icon: String {
        switch self {
        case .reading: "book"
        case .editing: "pencil"
        case .review: "checkmark.rectangle.stack"
        case .inline: "text.cursor"
        case .project: "doc.on.doc"
        }
    }
    var scope: String {
        switch self {
        case .reading: "在主文档中定位、搜索和分屏。"
        case .editing: "单字母工具键只在画布获得焦点时生效。"
        case .review: "有待审建议且未在打字时生效；接受不会自动保存文件。"
        case .inline: "先在画布上选择文字、便签或文本框；Esc 退出编辑。"
        case .project: "关联文档只读。先选择资料，再让助手回答。"
        }
    }

    /// Each token is one whole key chord, never an ellipsized fragment.
    var rows: [(title: String, keys: [String])] {
        switch self {
        case .reading: [
            ("查找文字", ["⌘F"]), ("下一个／上一个匹配", ["⌘G", "⇧⌘G"]),
            ("前往页码", ["⌥⌘G"]), ("适应页面／实际大小", ["⌘9", "⌘0"]),
            ("切换同一文档的左右分屏", ["⌃⌘D"]), ("打开快捷键列表", ["⌘/"])
        ]
        case .editing: [
            ("撤销／重做", ["⌘Z", "⇧⌘Z"]), ("保存主文档", ["⌘S"]),
            ("指针／高亮／下划线", ["V", "H", "U"]), ("文本框／便签／矩形", ["T", "N", "R"]),
            ("画笔／批注橡皮擦", ["P", "E"]), ("提交原文段落编辑", ["⌘↩"])
        ]
        case .review: [
            ("接受当前建议", ["⌘Y"]), ("拒绝当前建议", ["⌘⌫", "⌘N"]),
            ("上一条／下一条建议", ["⌥↑", "⌥↓"]), ("接受全部（可一次撤销）", ["⇧⌘Y"]),
            ("撤销刚接受的修改", ["⌘Z"])
        ]
        case .inline: [
            ("有目标：原位 AI；无目标：命令面板", ["⌘K"]),
            ("明确打开原位 AI，无目标时从当前页开始", ["⌘I"]),
            ("直接打开全局命令面板", ["⇧⌘P"]), ("退出原位编辑或命令面板", ["Esc"]),
            ("仅在副驾建议可见时采用（画布焦点）", ["⌥Tab"])
        ]
        case .project: [
            ("添加只读关联 PDF", ["⇧⌘O"]), ("对比两份 PDF 的段落差异", ["⌥⌘D"]),
            ("切换文档助手", ["⇧⌘A"]), ("在助手输入框选择引用资料", ["@"]),
            ("在引用候选中移动", ["↑", "↓"]), ("插入所选引用", ["Tab", "↩"]),
            ("关闭引用候选", ["Esc"])
        ]
        }
    }
}

struct ShortcutCheatSheet: View {
    @State private var chapter = ShortcutChapter.reading

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Image(systemName: "keyboard").font(.title2).foregroundStyle(DesignTokens.accentPrimary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("快捷键列表").font(.title3.weight(.semibold))
                    Text("⌘ Command   ·   ⇧ Shift   ·   ⌥ Option   ·   ⌃ Control   ·   ↩ Return   ·   ⌫ Delete")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(16)
            Divider()
            HStack(alignment: .top, spacing: 0) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(ShortcutChapter.allCases) { item in
                        Button {
                            chapter = item
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: item.icon).frame(width: 16).accessibilityHidden(true)
                                Text(item.rawValue)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 8).padding(.vertical, 7)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(chapter == item ? DesignTokens.accentPrimary : .primary)
                        .background(chapter == item ? DesignTokens.accentSoft : .clear,
                                    in: RoundedRectangle(cornerRadius: 6))
                        .accessibilityAddTraits(chapter == item ? .isSelected : [])
                    }
                }
                .frame(width: 104).padding(8)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(chapter.rawValue).font(DesignTokens.title)
                        Text(chapter.scope).font(.caption).foregroundStyle(.secondary).padding(.top, 4)
                        Divider().padding(.top, 13)
                        ForEach(chapter.rows, id: \.title) { row in
                            HStack(spacing: 6) {
                                Text(row.title).font(DesignTokens.body).fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 6)
                                ForEach(row.keys, id: \.self) { key in
                                    StudioKeycap(text: key).fixedSize()
                                }
                            }
                            .padding(.vertical, 8)
                            .accessibilityElement(children: .combine)
                            Divider()
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(16)
                }
                .id(chapter)
            }
        }
        .frame(minWidth: 500, minHeight: 320)
    }
}
