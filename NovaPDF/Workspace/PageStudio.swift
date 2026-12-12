import AppKit
import PDFKit
import SwiftUI

struct PageStudioView: View {
    @Bindable var pdf: PDFController
    @State private var columnWidth: CGFloat = 160
    @State private var dragScope = UUID().uuidString

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("页面工作台").font(DesignTokens.title)
                Text("共 \(pdf.count) 页 · 已选 \(pdf.selectedNumbers.count) 页")
                    .font(DesignTokens.metric).foregroundStyle(.secondary)
                Spacer()
                HStack(spacing: 6) {
                    Image(systemName: "square.grid.3x3").font(.caption).foregroundStyle(.secondary)
                    Slider(value: $columnWidth, in: 110...240).frame(width: 96)
                    Image(systemName: "square.grid.2x2").font(.caption).foregroundStyle(.secondary)
                }
                Button("裁剪页面…") { pdf.sheet = .crop }.buttonStyle(.bordered).controlSize(.small)
                Button("拆分导出…") { pdf.sheet = .split }.buttonStyle(.bordered).controlSize(.small)
                Button("完成") { pdf.presentation.pageStudio = false }
                    .buttonStyle(.borderedProminent).controlSize(.small)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(.bar)
            Divider()
            ScrollView {
                let columns = [GridItem(.adaptive(minimum: columnWidth, maximum: columnWidth + 40), spacing: 20)]
                LazyVGrid(columns: columns, spacing: 24) {
                    ForEach(0..<pdf.count, id: \.self) { index in
                        if let page = pdf.document.page(at: index) {
                            let n = index + 1
                            let isSelected = pdf.chosen.contains(n) || (pdf.chosen.isEmpty && pdf.pageNumber == n)
                            PageStudioTile(pdf: pdf, page: page, number: n,
                                           revision: pdf.session.record(for: page).revision,
                                           selected: isSelected, width: columnWidth)
                            .onTapGesture { handleTap(page: page, number: n) }
                            .onTapGesture(count: 2) {
                                pdf.jump(page)
                                pdf.presentation.pageStudio = false
                            }
                            .draggable("\(dragScope)/\(n)")
                            .dropDestination(for: String.self) { items, _ in
                                guard let item = items.first, item.hasPrefix(dragScope + "/"),
                                      let from = Int(item.dropFirst(dragScope.count + 1)) else { return false }
                                let numbers = pdf.chosen.contains(from) ? pdf.chosen.sorted() : [from]
                                let dest = min(n, pdf.count - numbers.count + 1)
                                pdf.attempt { try pdf.organize("move", numbers: numbers, destination: dest) }
                                return true
                            }
                        }
                    }
                }
                .padding(24)
            }
        }
        .background(Color(nsColor: DesignTokens.canvasDesk(pdf.presentation.theme)))
    }

    private func handleTap(page: PDFPage, number: Int) {
        let flags = NSApp.currentEvent?.modifierFlags ?? []
        if flags.contains(.command) {
            if pdf.chosen.isEmpty { pdf.chosen.insert(pdf.pageNumber) }
            if pdf.chosen.contains(number) { pdf.chosen.remove(number) } else { pdf.chosen.insert(number) }
        } else if flags.contains(.shift) {
            let anchor = pdf.chosen.min() ?? pdf.pageNumber
            pdf.chosen = Set(min(anchor, number)...max(anchor, number))
        } else {
            pdf.chosen = [number]
        }
        pdf.jump(page)
    }
}

private struct PageStudioTile: View {
    let pdf: PDFController
    let page: PDFPage
    let number: Int
    let revision: Int
    let selected: Bool
    let width: CGFloat
    @State private var frame = ThumbnailFrame()
    @State private var hovered = false

    private struct Key: Hashable { let page: ObjectIdentifier; let revision: Int }

    var body: some View {
        let record = pdf.session.record(for: page)
        let height = width * 1.28
        VStack(spacing: 8) {
            Group {
                if let img = pdf.session.previews.cachedImage(for: record) ?? frame.image(for: record.id) {
                    Image(nsImage: img).resizable().aspectRatio(contentMode: .fit)
                } else {
                    Rectangle().fill(.white)
                }
            }
            .frame(width: width - 12, height: height - 12)
            .background(.white)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Color.black.opacity(0.08), lineWidth: 0.5))
            .shadow(color: .black.opacity(hovered || selected ? 0.20 : 0.12), radius: hovered || selected ? 10 : 5, y: 3)
            .padding(5)
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(selected ? DesignTokens.accentPrimary : (hovered ? DesignTokens.borderStrong : .clear),
                        lineWidth: selected ? 2 : 1))

            Text("第 \(number) 页")
                .font(.system(size: 11, weight: selected ? .semibold : .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(selected ? .white : .secondary)
                .padding(.horizontal, selected ? 9 : 6).padding(.vertical, 2)
                .background(selected ? DesignTokens.accentPrimary : .clear, in: Capsule())
        }
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .animation(.easeOut(duration: 0.14), value: hovered)
        .task(id: Key(page: ObjectIdentifier(page), revision: revision)) {
            let id = pdf.session.record(for: page).id
            if let result = await pdf.session.previews.image(for: page, session: pdf.session), !Task.isCancelled {
                frame = ThumbnailFrame(id: id, pixels: result)
            }
        }
    }
}

struct CropSheet: View {
    let pdf: PDFController
    @State private var insets = CropInsets()
    @State private var scope: CropScope = .current
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("裁剪页面边界").font(.title3.bold())
            Text("裁剪会调整可见裁剪框（CropBox），原始框外内容仍可随时恢复。如需永久清除框外敏感内容，请使用「导出真脱敏副本」。")
                .font(.caption).foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("上边距 (pt)"); TextField("0", value: $insets.top, format: .number).textFieldStyle(.roundedBorder).frame(width: 72)
                    Text("下边距 (pt)"); TextField("0", value: $insets.bottom, format: .number).textFieldStyle(.roundedBorder).frame(width: 72)
                }
                GridRow {
                    Text("左边距 (pt)"); TextField("0", value: $insets.left, format: .number).textFieldStyle(.roundedBorder).frame(width: 72)
                    Text("右边距 (pt)"); TextField("0", value: $insets.right, format: .number).textFieldStyle(.roundedBorder).frame(width: 72)
                }
            }
            Picker("应用范围", selection: $scope) {
                ForEach(CropScope.allCases) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
            HStack {
                Button("在画布上框选…") {
                    pdf.presentation.pageStudio = false
                    pdf.presentation.cropSession = VisualCropSession(insets: insets, scope: scope)
                    dismiss()
                }
                Button("恢复原边界") {
                    pdf.attempt { try pdf.resetCrop(scope: scope) }
                    dismiss()
                }
                Spacer()
                Button("取消") { dismiss() }
                Button("应用裁剪") {
                    pdf.attempt { try pdf.applyCrop(insets, scope: scope) }
                    dismiss()
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width: 480)
    }
}

struct SplitSheet: View {
    let pdf: PDFController
    @State private var mode = 0
    @State private var rangeText = "1-1"
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let chapters = pdf.outlineSplitGroups()
        VStack(alignment: .leading, spacing: 16) {
            Text("拆分 PDF 文档").font(.title3.bold())
            Picker("拆分方式", selection: $mode) {
                Text("按页码范围").tag(0)
                Text("按一级目录章节 (\(chapters.count))").tag(1)
            }.pickerStyle(.segmented).labelsHidden()
            if mode == 0 {
                Text("用逗号分隔多个目标文件，例如：1-3, 4-6, 7").font(.caption).foregroundStyle(.secondary)
                TextField("例如 1-2, 3-\(pdf.count)", text: $rangeText).textFieldStyle(.roundedBorder)
            } else if chapters.isEmpty {
                Text("当前文档没有一级目录书签。可先在左侧「目录」添加书签，或切换为按页码范围拆分。")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(chapters.enumerated()), id: \.offset) { idx, item in
                            HStack {
                                Text("\(idx + 1). \(item.title)").lineLimit(1)
                                Spacer()
                                Text("第 \(item.pages.first ?? 1)–\(item.pages.last ?? 1) 页")
                                    .font(DesignTokens.metric).foregroundStyle(.secondary)
                            }
                        }
                    }
                }.frame(maxHeight: 140)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("选择目标文件夹并拆分…") { executeSplit(chapters: chapters) }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(mode == 1 && chapters.isEmpty)
            }
        }
        .padding(24).frame(width: 440)
        .onAppear {
            rangeText = pdf.count > 1 ? "1-1, 2-\(pdf.count)" : "1-1"
        }
    }

    private func executeSplit(chapters: [(title: String, pages: [Int])]) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "拆分到此文件夹"
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        pdf.attempt {
            let groups: [(String, [Int])]
            if mode == 0 {
                let parsed = try PageRange.parseGroups(rangeText, limit: pdf.count)
                groups = parsed.map { ("p\($0.first ?? 1)-\($0.last ?? 1)", $0) }
            } else {
                groups = chapters
            }
            _ = try pdf.splitDocument(groups: groups, into: dir)
        }
        dismiss()
    }
}
