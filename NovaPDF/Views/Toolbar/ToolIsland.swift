import SwiftUI
import PDFKit

struct SurfaceButton: ButtonStyle {
    let active: Bool
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 13, weight: active ? .semibold : .regular))
            .padding(.horizontal, 8).frame(height: 28)
            .foregroundStyle(active ? DesignTokens.accentPrimary : .primary)
            .background(
                active ? DesignTokens.accentPrimary.opacity(0.12) : Color.primary.opacity(configuration.isPressed ? 0.10 : 0),
                in: RoundedRectangle(cornerRadius: 7)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7).stroke(active ? DesignTokens.accentPrimary.opacity(0.3) : .clear, lineWidth: 1)
            )
            .opacity(enabled ? 1 : 0.4).contentShape(Rectangle())
    }
}
struct IslandButton: View {
    let symbol: String, title: String, active: Bool, action: () -> Void
    init(_ symbol: String, _ title: String, active: Bool = false, action: @escaping () -> Void) {
        self.symbol = symbol
        self.title = title
        self.active = active
        self.action = action
    }
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 15, weight: .medium)).frame(width: 32, height: 32)
                .background(active ? DesignTokens.accentPrimary.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 8))
        }.buttonStyle(.plain).help(title).accessibilityLabel(title)
    }
}
struct ToolIsland: View {
    @Bindable var pdf: PDFController
    @State private var showFormat = false
    private var rule: some View { Divider().frame(height: 20).padding(.horizontal, 3) }
    private func tool(_ value: CanvasTool, _ icon: String, _ title: String) -> some View {
        IslandButton(icon, title + (CommandCatalog.keys.first { $0.value == value }.map { "  " + $0.key.uppercased() } ?? ""), active: pdf.tool == value) {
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
                        IslandButton("photo", "插入图片") { pdf.importImage() }
                        IslandButton("signature", "签名印章") { pdf.sheet = .signature }
                        tool(.mask, "eraser", "局部擦除")
                        tool(.redaction, "eye.slash", "标记真脱敏")
                        rule
                        IslandButton("drop", "水印") { pdf.inspectDecoration("watermark") }
                        IslandButton("rectangle.topthird.inset.filled", "页眉页脚") { pdf.inspectDecoration("folio") }
                        rule
                        IslandButton("text.viewfinder", "OCR 识别") { pdf.sheet = .ocr }
                        IslandButton("checkmark.shield", "导出真脱敏副本") { pdf.exportRedactedCopy() }
                        IslandButton("square.and.arrow.up", "全图固化导出") {
                            pdf.view.finishInline()
                            pdf.exportFlattened()
                        }
                    case .annotate:
                        tool(.highlight, "highlighter", "高亮")
                        tool(.underline, "underline", "下划线")
                        tool(.strike, "strikethrough", "删除线")
                        Menu {
                            ForEach(Ink.allCases, id: \.self) { ink in
                                Button { pdf.ink = ink } label: {
                                    if pdf.ink == ink { Label(ink.title, systemImage: "checkmark") } else { Text(ink.title) }
                                }
                            }
                        } label: {
                            Circle().fill(Color(nsColor: pdf.ink.color)).frame(width: 14, height: 14)
                                .overlay(Circle().stroke(.primary.opacity(0.25))).frame(width: 32, height: 32)
                        }.menuStyle(.borderlessButton).fixedSize().help("批注颜色").accessibilityLabel("批注颜色")
                        rule
                        tool(.note, "note.text", "便签批注")
                        tool(.rectangle, "rectangle", "矩形框")
                        tool(.circle, "circle", "椭圆")
                        tool(.line, "line.diagonal", "直线")
                        tool(.arrow, "arrow.up.right", "箭头")
                        tool(.pen, "pencil.tip", "自由画笔")
                        tool(.highlighterPen, "paintbrush.pointed", "荧光笔")
                        rule
                        tool(.eraser, "eraser", "批注橡皮擦")
                        IslandButton("trash", "清空本页批注") { pdf.sheet = .clearPage }
                    case .pages:
                        IslandButton("square.grid.2x2", "页面灯箱网格", active: pdf.presentation.pageStudio) {
                            pdf.presentation.pageStudio.toggle()
                        }
                        rule
                        IslandButton("rotate.left", "左旋 90°") { rotate("rotate_ccw") }
                        IslandButton("rotate.right", "右旋 90°") { rotate("rotate_cw") }
                        IslandButton("crop", "裁剪页面") { pdf.sheet = .crop }
                        rule
                        Menu {
                            Button("插入空白页") { pdf.insertBlank() }
                            Button("从文件插入…") { pdf.insertPDF() }
                        } label: {
                            Image(systemName: "doc.badge.plus").font(.system(size: 15, weight: .medium)).frame(width: 32,height: 32)
                        }
                        .menuStyle(.borderlessButton).fixedSize().help("插入页面").accessibilityLabel("插入页面")
                        IslandButton("doc.on.doc", "提取页面") { pdf.extract() }
                        IslandButton("scissors", "拆分 PDF") { pdf.sheet = .split }
                        IslandButton("rectangle.stack.badge.plus", "合并 PDF") { pdf.insertPDF(append: true) }
                        rule
                        IslandButton("trash", "删除选中页") { pdf.sheet = .deletePages }.disabled(
                            pdf.selectedNumbers.count >= pdf.count)
                    }
                }.fixedSize().padding(.horizontal, 10)
            }.scrollIndicators(.hidden)
            if pdf.mode == .edit && (pdf.inline != nil || pdf.selected?.type == "FreeText") {
                rule
                ViewThatFits(in: .horizontal) {
                    FormatStrip(pdf: pdf).fixedSize()
                    IslandButton("textformat", "文字格式") { showFormat.toggle() }
                        .popover(isPresented: $showFormat) { FormatStrip(pdf: pdf).padding(8) }
                }.padding(.trailing, 8)
            }
        }.fixedSize(horizontal: false, vertical: true).frame(height: 36)
            .background { IslandMaterial().clipShape(RoundedRectangle(cornerRadius: 16)).allowsHitTesting(false) }
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(DesignTokens.dividerHairline, lineWidth: 1))
            .shadow(color: .black.opacity(0.12), radius: 7, y: 2)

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
                ForEach(NSFontManager.shared.availableFontFamilies.sorted(), id: \.self) { family in
                    Button(family) { change { $0.family = family } }
                }
            }.fixedSize()
            IconButton("minus", "减小字号") { change { $0.size = max(4, $0.size - 1) } }
            TextField("字号", value: Binding<Double>(get: { Double(pdf.format.size) }, set: { size in change { $0.size = CGFloat(min(256, max(4, size))) } }), format: .number).frame(width: 36).font(DesignTokens.metric)
            IconButton("plus", "增大字号") { change { $0.size = min(256, $0.size + 1) } }
            ColorPicker(
                "文字颜色",
                selection: Binding(
                    get: { Color(nsColor: pdf.format.color) }, set: { c in change { $0.color = NSColor(c) } }),
                supportsOpacity: false
            ).labelsHidden()
            IslandButton("bold", "粗体", active: pdf.format.bold) { change { $0.bold.toggle() } }.accessibilityLabel("粗体")
            IslandButton("italic", "斜体", active: pdf.format.italic) { change { $0.italic.toggle() } }.accessibilityLabel(
                "斜体")
        }
    }
}

private struct IslandMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let glass = NSVisualEffectView()
        glass.material = .popover
        glass.blendingMode = .withinWindow
        return glass
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.state = .followsWindowActiveState
    }
}
