import PDFKit
import SwiftUI

struct EditorSheetView: View {
    let kind: EditorSheet
    let pdf: PDFController
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        switch kind {
        case .signature: SignatureSheet(pdf: pdf)
        case .watermark, .folio: DecorationSheet(pdf: pdf, kind: kind)
        case .ocr: OCRSheet(pdf: pdf)
        case .goToPage: GoToPageSheet(pdf: pdf)
        case .clearPage, .deletePages:
            VStack(alignment: .leading, spacing: 18) {
                Text(kind == .clearPage ? "清空第 \(pdf.pageNumber) 页的批注？" : "删除选中的 \(pdf.selectedNumbers.count) 页？").font(
                    .headline)
                Text("可以使用 ⌘Z 撤销。").foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("取消") { dismiss() }
                    Button("确认删除", role: .destructive) {
                        pdf.attempt {
                            if kind == .clearPage {
                                _ = try pdf.clearAnnotations(pageNumber: pdf.pageNumber, filter: "all")
                            } else {
                                try pdf.organize("delete", numbers: pdf.selectedNumbers)
                            }
                        }
                        dismiss()
                    }
                }
            }.padding(24).frame(minWidth: 320)
        }
    }
}
private struct DecorationSheet: View {
    let pdf: PDFController, kind: EditorSheet
    @State private var style = Decoration()
    @State private var first = 1
    @State private var last = 1
    @Environment(\.dismiss) private var dismiss
    private var role: String { kind == .watermark ? "watermark" : "folio" }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(kind == .watermark ? "文档水印" : "页眉与页脚").font(.title3.bold())
            Form {
                if kind == .watermark {
                    TextField("水印文字", text: $style.text)
                    Toggle("平铺整页", isOn: $style.tiled)
                    LabeledContent("不透明度") {
                        Slider(value: $style.opacity, in: 0.02...1)
                        Text("\(Int(style.opacity*100))%").monospacedDigit()
                    }
                    LabeledContent("旋转角度") {
                        Slider(value: $style.rotation, in: -180...180)
                        Text("\(Int(style.rotation))°").monospacedDigit()
                    }
                } else {
                    TextField("页眉", text: $style.header)
                    TextField("页脚", text: $style.footer)
                    Text("使用 {page} 表示页码，{total} 表示总页数。").font(.caption).foregroundStyle(.secondary)
                }
                ColorPicker(
                    "文字颜色",
                    selection: Binding(
                        get: { Color(nsColor: style.color) },
                        set: { c in
                            if let rgb = NSColor(c).usingColorSpace(.sRGB) {
                                style.red = rgb.redComponent
                                style.green = rgb.greenComponent
                                style.blue = rgb.blueComponent
                            }
                        }), supportsOpacity: false)
                LabeledContent("页面范围") {
                    TextField("起始页", value: $first, format: .number).frame(width: 52)
                    Text("至")
                    TextField("结束页", value: $last, format: .number).frame(width: 52)
                }
            }
            HStack {
                Button("移除", role: .destructive) { apply(true) }
                Spacer()
                Button("取消") { dismiss() }
                Button("应用") { apply(false) }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 440).onAppear {
            last = pdf.count
            if let a = (try? pdf.page(pdf.pageNumber))?.annotations.first(where: { $0.novaRole == role }),
                let saved = Decoration.read(a)
            {
                style = saved
            }
        }
    }
    private func apply(_ remove: Bool) {
        do {
            guard first <= last else { throw WorkspaceError("起始页不能大于结束页。") }
            try pdf.applyDecoration(style, role: role, range: first...last, remove: remove)
            dismiss()
        } catch {
            dismiss()
            pdf.error = error.localizedDescription
        }
    }
}
private struct SignatureSheet: View {
    let pdf: PDFController
    @Environment(\.dismiss) private var dismiss
    @State private var mode = 0
    @State private var seal = "已审阅"
    @State private var strokes: [[CGPoint]] = []
    @State private var drawing: [CGPoint] = []
    private let pad = CGSize(width: 360, height: 136)
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("签名与印章").font(.title3.bold())
            Picker("类型", selection: $mode) {
                Text("手写签名").tag(0)
                Text("文字印章").tag(1)
            }.pickerStyle(.segmented).labelsHidden()
            if mode == 0 {
                Canvas { ctx, _ in
                    for stroke in strokes + [drawing] {
                        guard let first = stroke.first else { continue }
                        var path = Path()
                        path.move(to: first)
                        for p in stroke.dropFirst() { path.addLine(to: p) }
                        ctx.stroke(path, with: .color(.primary), lineWidth: 2.2)
                    }
                }.frame(width: pad.width, height: pad.height).background(
                    .background, in: RoundedRectangle(cornerRadius: 7)
                )
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(.primary.opacity(0.15)))
                .gesture(
                    DragGesture(minimumDistance: 0).onChanged { drawing.append($0.location) }
                        .onEnded { _ in
                            if drawing.count > 1 { strokes.append(drawing) }
                            drawing = []
                        })
                Button("重新书写") { strokes = [] }
            } else {
                HStack { ForEach(["已审阅", "机密", "批准"], id: \.self) { s in Button(s) { seal = s } } }
                TextField("自定义印章文字", text: $seal)
                Text(seal).font(.title.bold()).foregroundStyle(.red).padding(8).overlay(
                    RoundedRectangle(cornerRadius: 3).stroke(.red, lineWidth: 2))
            }
            HStack {
                Button("导入透明图片…") {
                    dismiss()
                    pdf.importImage()
                }
                Spacer()
                Button("取消") { dismiss() }
                Button("插入") { insert() }.keyboardShortcut(.defaultAction).disabled(
                    mode == 0 ? strokes.isEmpty : seal.isEmpty)
            }
        }.padding(24)
    }
    private func insert() {
        pdf.attempt {
            let font = NSFont.systemFont(ofSize: 32, weight: .bold)
            let size =
                mode == 0
                ? pad
                : CGSize(width: min(800, (seal as NSString).size(withAttributes: [.font: font]).width + 28), height: 60)
            let image = try ImageStamp.artwork(size: size) {
                if mode == 0 {
                    NSColor.black.setStroke()
                    for stroke in strokes {
                        let path = NSBezierPath()
                        path.lineWidth = 2.4
                        path.lineCapStyle = .round
                        path.lineJoinStyle = .round
                        for (i, p) in stroke.enumerated() {
                            let pt = CGPoint(x: p.x, y: pad.height - p.y)
                            if i == 0 { path.move(to: pt) } else { path.line(to: pt) }
                        }
                        path.stroke()
                    }
                } else {
                    let color = NSColor.systemRed
                    color.setStroke()
                    let border = NSBezierPath(
                        roundedRect: CGRect(origin: .zero, size: size).insetBy(dx: 2, dy: 2), xRadius: 4, yRadius: 4)
                    border.lineWidth = 3
                    border.stroke()
                    (seal as NSString).draw(
                        at: CGPoint(x: 14, y: 10), withAttributes: [.font: font, .foregroundColor: color])
                }
            }
            _ = try pdf.placeImage(image, size: CGSize(width: size.width * 0.65, height: size.height * 0.65))
        }
        dismiss()
    }
}
private struct OCRSheet: View {
    let pdf: PDFController
    @State private var first = 1
    @State private var last = 1
    @State private var working = false
    @State private var status = ""
    @State private var result = ""
    @State private var batches: [(PDFPage, [OCRLine])] = []
    @State private var job: Task<Void, Never>?
    @State private var revision = 0
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("离线文字识别").font(.title3.bold())
            HStack {
                Text("页码")
                TextField("起始页", value: $first, format: .number).frame(width: 54)
                Text("至")
                TextField("结束页", value: $last, format: .number).frame(width: 54)
                Spacer()
                Button("开始识别") { recognize() }.disabled(working)
            }
            TextEditor(text: $result).font(.body).frame(height: 170)
            if !status.isEmpty { Text(status).font(.caption).foregroundStyle(.secondary) }
            HStack {
                Button("复制文字") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(result, forType: .string)
                }.disabled(result.isEmpty)
                Spacer()
                Button("关闭") { dismiss() }
                Button("生成覆盖文字") { overlays() }.disabled(batches.isEmpty || working)
                Button("嵌入可搜索文字层") { embedLayer() }
                    .keyboardShortcut(.defaultAction).disabled(batches.isEmpty || working)
            }
        }.padding(24).frame(width: 500).onAppear {
            first = pdf.pageNumber
            last = first
        }.onDisappear { job?.cancel() }
    }
    private func recognize() {
        guard first > 0, first <= last, last <= pdf.count else {
            status = "请输入有效页码范围。"
            return
        }
        working = true
        batches = []
        result = ""
        revision = pdf.revision
        let range = first...last
        job = Task {
            defer { working = false }
            do {
                for n in range {
                    try Task.checkCancellation()
                    status = "正在识别第 \(n) 页…"
                    let page = try pdf.page(n)
                    let lines = try await pdf.recognize(page: page)
                    try Task.checkCancellation()
                    batches.append((page, lines))
                    result += "第 \(n) 页\n" + lines.map(\.text).joined(separator: "\n") + "\n\n"
                }
                status = "已识别 \(batches.flatMap(\.1).count) 行文字"
            } catch { status = error.localizedDescription }
        }
    }
    private func overlays() {
        pdf.attempt {
            try pdf.checkEditing()
            guard pdf.revision == revision else { throw WorkspaceError("页面已修改，请重新识别。") }
            var added: [(PDFPage, PDFAnnotation)] = []
            for (page, lines) in batches {
                for line in lines {
                    var format = TextFormat()
                    format.size = max(5, line.bounds.height * 0.8)
                    let draft = InlineDraft(
                        page: page, bounds: line.bounds, text: line.text,
                        paper: PageRendering.paper(on: page, near: line.bounds))
                    added += pdf.replacementObjects(draft, format: format)
                }
            }
            if !added.isEmpty { pdf.add(added, title: "添加识别文字") }
        }
        dismiss()
    }
    private func embedLayer() {
        pdf.attempt {
            try pdf.checkEditing()
            guard pdf.revision == revision else { throw WorkspaceError("页面已修改，请重新识别。") }
            try pdf.embedOCRTextLayer(batches)
        }
        dismiss()
    }
}
private struct GoToPageSheet: View {
    let pdf: PDFController
    @State private var target = 1
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("前往页面").font(.title3.bold())
            HStack {
                Text("页码（1 – \(pdf.count)）")
                TextField("页码", value: $target, format: .number)
                    .textFieldStyle(.roundedBorder).frame(width: 72)
                    .onSubmit { jump() }
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("前往") { jump() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!(1...max(1, pdf.count)).contains(target))
            }
        }
        .padding(24).frame(width: 300)
        .onAppear { target = pdf.pageNumber }
    }
    private func jump() {
        guard (1...pdf.count).contains(target), let page = try? pdf.page(target) else { return }
        pdf.jump(page)
        dismiss()
    }
}
