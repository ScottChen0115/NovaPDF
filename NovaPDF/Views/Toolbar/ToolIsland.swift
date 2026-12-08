import SwiftUI
import PDFKit

struct SurfaceButton: ButtonStyle {
    let active: Bool
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 12, weight: active ? .semibold : .medium))
            .padding(.horizontal, 9).frame(height: 26)
            .foregroundStyle(active ? DesignTokens.accentPrimary : .secondary)
            .background(
                active ? DesignTokens.accentSoft : Color.primary.opacity(configuration.isPressed ? 0.08 : 0),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(active ? DesignTokens.accentBorder : .clear, lineWidth: 0.75)
            )
            .opacity(enabled ? 1 : 0.4).contentShape(Rectangle())
    }
}
struct IslandButton: View {
    let symbol: String, title: String, active: Bool, action: () -> Void
    @State private var hovered = false
    init(_ symbol: String, _ title: String, active: Bool = false, action: @escaping () -> Void) {
        self.symbol = symbol
        self.title = title
        self.active = active
        self.action = action
    }
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? DesignTokens.accentPrimary : .primary.opacity(hovered ? 0.95 : 0.78))
                .frame(width: 31, height: 31)
                .background(
                    active ? DesignTokens.accentMedium : (hovered ? DesignTokens.surfaceHover : .clear),
                    in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .stroke(active ? DesignTokens.accentBorder : .clear, lineWidth: 0.75)
                )
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(.easeOut(duration: 0.12), value: hovered)
        .animation(.easeOut(duration: 0.14), value: active)
        .help(title).accessibilityLabel(title)
    }
}
struct ToolIsland: View {
    @Bindable var pdf: PDFController
    @State private var showFormat = false
    @Environment(\.colorScheme) private var scheme
    private var rule: some View {
        Rectangle().fill(DesignTokens.dividerHairline).frame(width: 1, height: 18).padding(.horizontal, 4)
    }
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
                HStack(spacing: 2) {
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
                            ZStack {
                                Circle().stroke(DesignTokens.borderStrong, lineWidth: 1).frame(width: 18, height: 18)
                                Circle().fill(Color(nsColor: pdf.ink.color)).frame(width: 13, height: 13)
                            }.frame(width: 31, height: 31)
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
                            Image(systemName: "doc.badge.plus").font(.system(size: 14, weight: .medium))
                                .foregroundStyle(.primary.opacity(0.8))
                                .frame(width: 31, height: 31)
                        }
                        .menuStyle(.borderlessButton).fixedSize().help("插入页面").accessibilityLabel("插入页面")
                        IslandButton("doc.on.doc", "提取页面") { pdf.extract() }
                        IslandButton("scissors", "拆分 PDF") { pdf.sheet = .split }
                        IslandButton("rectangle.stack.badge.plus", "合并 PDF") { pdf.insertPDF(append: true) }
                        rule
                        IslandButton("trash", "删除选中页") { pdf.sheet = .deletePages }.disabled(
                            pdf.selectedNumbers.count >= pdf.count)
                    }
                }.fixedSize().padding(.horizontal, 8)
            }.scrollIndicators(.hidden)
            if pdf.mode == .edit && (pdf.inline != nil || pdf.selected?.type == "FreeText") {
                rule
                ViewThatFits(in: .horizontal) {
                    FormatStrip(pdf: pdf).fixedSize()
                    IslandButton("textformat", "文字格式") { showFormat.toggle() }
                        .popover(isPresented: $showFormat) { FormatStrip(pdf: pdf).padding(10) }
                }.padding(.trailing, 8)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(height: 40)
        .background { IslandMaterial().clipShape(Capsule()).allowsHitTesting(false) }
        .overlay(
            Capsule().strokeBorder(
                LinearGradient(
                    colors: [
                        Color.white.opacity(scheme == .dark ? 0.16 : 0.78),
                        Color.primary.opacity(scheme == .dark ? 0.14 : 0.09)
                    ],
                    startPoint: .top, endPoint: .bottom
                ),
                lineWidth: 0.75
            )
        )
        .shadow(color: .black.opacity(scheme == .dark ? 0.36 : 0.11), radius: 14, y: 5)
        .shadow(color: .black.opacity(scheme == .dark ? 0.22 : 0.05), radius: 2, y: 1)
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
            TextField("字号", value: Binding<Double>(get: { Double(pdf.format.size) }, set: { size in change { $0.size = CGFloat(min(256, max(4, size))) } }), format: .number)
                .textFieldStyle(.roundedBorder).frame(width: 40).font(DesignTokens.metric)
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
