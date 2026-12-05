import PDFKit
import SwiftUI

struct WorkspaceToolbar: View {
    @Bindable var pdf: PDFController
    @FocusState private var finding: Bool
    var body: some View {
        HStack(spacing: 6) {
            IconButton("sidebar.left", "侧边栏") { pdf.sidebarVisible.toggle() }
            RibbonButton("folder", "打开") { NSDocumentController.shared.openDocument(nil) }
            RibbonButton("square.and.arrow.down", "保存") { pdf.saveFile?() }
            Divider().frame(height: 17)
            IconButton("arrow.uturn.backward", "撤销") { pdf.undo.undo() }.disabled(!pdf.canUndo)
            IconButton("arrow.uturn.forward", "重做") { pdf.undo.redo() }.disabled(!pdf.canRedo)
            Spacer(minLength: 8)
            HStack(spacing: 2) {
                ForEach(WorkspaceMode.allCases, id: \.self) { mode in
                    Button(mode.rawValue) { withAnimation(.easeOut(duration: 0.2)) { pdf.mode = mode } }
                        .buttonStyle(SurfaceButton(active: pdf.mode == mode)).accessibilityAddTraits(
                            pdf.mode == mode ? .isSelected : [])
                }
            }.padding(2).background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
            Spacer(minLength: 8)
            IconButton("minus", "缩小") { pdf.view.zoomOut(nil) }
            Menu {
                Button("适应页面") { pdf.fitPage() }
                Button("单页阅读") { pdf.view.displayMode = .singlePage }
                Button("连续滚动") { pdf.view.displayMode = .singlePageContinuous }
                Button("双页阅读") { pdf.view.displayMode = .twoUpContinuous }
            } label: {
                Text("\(Int((pdf.scale*100).rounded()))%").font(.system(size: 12, design: .monospaced))
            }
            .fixedSize().menuStyle(.borderlessButton)
            IconButton("plus", "放大") { pdf.view.zoomIn(nil) }
            RibbonButton("arrow.left.and.right", "适应宽度") { pdf.fitWidth() }
            Divider().frame(height: 17)
            if pdf.showSearch {
                TextField("搜索文档", text: $pdf.query).focused($finding).frame(width: 92)
                    .onSubmit { pdf.nextMatch(1) }.onExitCommand {
                        pdf.query = ""
                        pdf.showSearch = false
                    }
            }
            IconButton(pdf.showSearch ? "xmark" : "magnifyingglass", "搜索 ⌘F") {
                pdf.showSearch.toggle()
                finding = pdf.showSearch
                if !pdf.showSearch { pdf.query = "" }
            }
            RibbonButton("sparkles", "AI 助手", active: pdf.inspectorVisible) { pdf.inspectorVisible.toggle() }
        }
        .padding(.leading, 82).padding(.trailing, 12).frame(height: 40)
        .background(.bar)
        .onAppear {
            pdf.focusSearch = {
                pdf.showSearch = true
                Task { @MainActor in finding = true }
            }
        }
    }
}
struct SurfaceButton: ButtonStyle {
    let active: Bool
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 13, weight: active ? .semibold : .regular))
            .padding(.horizontal, 8).frame(height: 28)
            .foregroundStyle(active ? Color.indigo : .primary)
            .background(
                active ? Color.indigo.opacity(0.12) : Color.primary.opacity(configuration.isPressed ? 0.10 : 0),
                in: RoundedRectangle(cornerRadius: 7)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7).stroke(active ? Color.indigo.opacity(0.3) : .clear, lineWidth: 1)
            )
            .opacity(enabled ? 1 : 0.4).contentShape(Rectangle())
    }
}
struct RibbonButton: View {
    let symbol: String, title: String, active: Bool, action: () -> Void
    init(_ symbol: String, _ title: String, active: Bool = false, action: @escaping () -> Void) {
        self.symbol = symbol
        self.title = title
        self.active = active
        self.action = action
    }
    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 14, weight: .medium))
                Text(title)
            }
        }
        .buttonStyle(SurfaceButton(active: active)).help(title)
    }
}
struct EditingRibbon: View {
    @Bindable var pdf: PDFController
    private var rule: some View { Divider().frame(height: 20).padding(.horizontal, 3) }
    private func tool(_ value: CanvasTool, _ icon: String, _ title: String) -> some View {
        RibbonButton(icon, title, active: pdf.tool == value) {
            pdf.view.finishInline()
            if let markup = value.markup, let selection = pdf.view.currentSelection, !(selection.string ?? "").isEmpty {
                pdf.attempt { _ = try pdf.mark(selection, type: markup, color: pdf.ink) }
                pdf.tool = .pointer
            } else {
                pdf.select(nil)
                pdf.tool = pdf.tool == value ? .pointer : value
            }
        }
    }
    var body: some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal) {
                HStack(spacing: 1) {
                    switch pdf.mode {
                    case .read: EmptyView()
                    case .edit:
                        tool(.original, "text.cursor", "编辑原文")
                        tool(.text, "character.textbox", "添加文字")
                        rule
                        RibbonButton("photo", "插入图片") { pdf.importImage() }
                        RibbonButton("signature", "签名印章") { pdf.sheet = .signature }
                        tool(.mask, "eraser", "局部擦除")
                        rule
                        RibbonButton("drop", "水印") { pdf.sheet = .watermark }
                        RibbonButton("rectangle.topthird.inset.filled", "页眉页脚") { pdf.sheet = .folio }
                        rule
                        RibbonButton("text.viewfinder", "OCR 识别") { pdf.sheet = .ocr }
                        RibbonButton("square.and.arrow.up", "固化导出") {
                            pdf.view.finishInline()
                            pdf.exportFlattened()
                        }
                    case .annotate:
                        tool(.highlight, "highlighter", "高亮")
                        tool(.underline, "underline", "下划线")
                        tool(.strike, "strikethrough", "删除线")
                        HStack(spacing: 5) {
                            ForEach(Ink.allCases, id: \.self) { ink in
                                Button {
                                    pdf.ink = ink
                                } label: {
                                    Circle().fill(Color(nsColor: ink.color)).frame(width: 13, height: 13).padding(2)
                                        .overlay(Circle().stroke(pdf.ink == ink ? Color.secondary : .clear))
                                }.buttonStyle(.plain).help(ink.title).accessibilityLabel(ink.title)
                            }
                        }.padding(.horizontal, 6)
                        rule
                        tool(.note, "note.text", "便签批注")
                        tool(.rectangle, "rectangle", "矩形框")
                        tool(.pen, "pencil.tip", "自由画笔")
                        rule
                        tool(.eraser, "eraser", "批注橡皮擦")
                        RibbonButton("trash", "清空本页批注") { pdf.sheet = .clearPage }
                    case .pages:
                        RibbonButton("rotate.left", "左旋 90°") { rotate("rotate_ccw") }
                        RibbonButton("rotate.right", "右旋 90°") { rotate("rotate_cw") }
                        rule
                        Menu {
                            Button("插入空白页") { pdf.insertBlank() }
                            Button("从文件插入…") { pdf.insertPDF() }
                        } label: {
                            Label("插入页面", systemImage: "doc.badge.plus")
                        }
                        .menuStyle(.borderlessButton).fixedSize().padding(.horizontal, 8)
                        RibbonButton("doc.on.doc", "提取页面") { pdf.extract() }
                        RibbonButton("rectangle.stack.badge.plus", "合并 PDF") { pdf.insertPDF(append: true) }
                        rule
                        RibbonButton("trash", "删除选中页") { pdf.sheet = .deletePages }.disabled(
                            pdf.selectedNumbers.count >= pdf.count)
                    }
                }.fixedSize().padding(.horizontal, 10)
            }.scrollIndicators(.hidden)
            if pdf.mode == .edit && (pdf.inline != nil || pdf.selected?.type == "FreeText") {
                rule
                FormatStrip(pdf: pdf).padding(.trailing, 10)
            }
        }.frame(height: 44).background(.bar)
            .overlay(alignment: .bottom) { Rectangle().fill(.primary.opacity(0.10)).frame(height: 1) }
    }
    private func rotate(_ op: String) { pdf.attempt { try pdf.organize(op, numbers: pdf.selectedNumbers) } }
}
private struct FormatStrip: View {
    let pdf: PDFController
    private func change(_ f: (inout TextFormat) -> Void) {
        var v = pdf.format
        f(&v)
        pdf.setFormat(v)
    }
    var body: some View {
        HStack(spacing: 4) {
            Menu(pdf.format.family) {
                ForEach(["PingFang SC", "SF Pro", "Songti SC", "Heiti SC"], id: \.self) { family in
                    Button(family) { change { $0.family = family } }
                }
            }.fixedSize()
            IconButton("minus", "减小字号") { change { $0.size = max(4, $0.size - 1) } }
            Text("\(Int(pdf.format.size))").monospacedDigit()
            IconButton("plus", "增大字号") { change { $0.size = min(256, $0.size + 1) } }
            ColorPicker(
                "文字颜色",
                selection: Binding(
                    get: { Color(nsColor: pdf.format.color) }, set: { c in change { $0.color = NSColor(c) } }),
                supportsOpacity: false
            ).labelsHidden()
            RibbonButton("bold", "", active: pdf.format.bold) { change { $0.bold.toggle() } }.accessibilityLabel("粗体")
            RibbonButton("italic", "", active: pdf.format.italic) { change { $0.italic.toggle() } }.accessibilityLabel(
                "斜体")
        }
    }
}
