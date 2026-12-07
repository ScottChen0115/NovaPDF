import PDFKit
import SwiftUI

struct EditorSheetView: View {
    let kind: EditorSheet
    let pdf: PDFController
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        switch kind {
        case .signature: SignatureSheet(pdf: pdf)
        case .ocr: OCRSheet(pdf: pdf)
        case .batchOCR: BatchOCRSheet(pdf: pdf)
        case .goToPage: GoToPageSheet(pdf: pdf)
        case .crop: CropSheet(pdf: pdf)
        case .split: SplitSheet(pdf: pdf)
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
private struct SignatureSheet: View {
    let pdf: PDFController
    @Environment(\.dismiss) private var dismiss
    @State private var mode = 0
    @State private var preset: StampPreset = .reviewed
    @State private var seal = "已审阅"
    @State private var approver = ""
    @State private var includeDate = true
    @State private var circular = false
    @State private var saveToVault = true
    @State private var saved: [SavedSignature] = []
    @State private var strokes: [[CGPoint]] = []
    @State private var drawing: [CGPoint] = []
    private let pad = CGSize(width: 380, height: 136)

    private var subtitleText: String {
        var parts = [String]()
        let cleanApprover = approver.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanApprover.isEmpty { parts.append(cleanApprover) }
        if includeDate {
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
            parts.append(f.string(from: Date()))
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("签名与印章").font(.title3.bold())
            Text("外观签章用于直观批示与视觉署名，不等同于密码学数字证书签名。")
                .font(.caption).foregroundStyle(.secondary)
            Picker("类型", selection: $mode) {
                Text("手写签名").tag(0)
                Text("专业印章").tag(1)
            }.pickerStyle(.segmented).labelsHidden()
            if mode == 0 {
                if !saved.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(saved) { item in
                                HStack(spacing: 6) {
                                    Button {
                                        pdf.attempt {
                                            let img = try SignatureVault.renderSignature(item.cgStrokes, size: item.canvasSize)
                                            _ = try pdf.placeImage(img, size: CGSize(width: item.canvasSize.width * 0.55,
                                                                                     height: item.canvasSize.height * 0.55))
                                        }
                                        dismiss()
                                    } label: {
                                        Text(item.label).font(.caption.weight(.medium))
                                    }.buttonStyle(.plain)
                                    Button {
                                        try? SignatureVault.shared.delete(id: item.id)
                                        saved.removeAll { $0.id == item.id }
                                    } label: {
                                        Image(systemName: "xmark.circle.fill").font(.caption2).foregroundStyle(.secondary)
                                    }.buttonStyle(.plain)
                                }
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(.primary.opacity(0.06), in: Capsule())
                            }
                        }
                    }
                }
                Canvas { ctx, _ in
                    for stroke in strokes + [drawing] {
                        guard let first = stroke.first else { continue }
                        var path = Path()
                        path.move(to: first)
                        for p in stroke.dropFirst() { path.addLine(to: p) }
                        ctx.stroke(path, with: .color(.primary), lineWidth: 2.2)
                    }
                }.frame(width: pad.width, height: pad.height).background(
                    .background, in: RoundedRectangle(cornerRadius: 8)
                )
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(.primary.opacity(0.15)))
                .gesture(
                    DragGesture(minimumDistance: 0).onChanged { drawing.append($0.location) }
                        .onEnded { _ in
                            if drawing.count > 1 { strokes.append(drawing) }
                            drawing = []
                        })
                HStack {
                    Button("重新书写") { strokes = [] }
                    Spacer()
                    Toggle("加密保存到本地签名库", isOn: $saveToVault).font(.caption)
                }
            } else {
                HStack(spacing: 6) {
                    ForEach(StampPreset.allCases) { item in
                        Button(item.rawValue) { preset = item; seal = item.rawValue }
                            .buttonStyle(.bordered).controlSize(.small)
                    }
                }
                TextField("印章标题", text: $seal).textFieldStyle(.roundedBorder)
                TextField("审批人 / 部门（可选）", text: $approver).textFieldStyle(.roundedBorder)
                HStack {
                    Toggle("附带日期", isOn: $includeDate)
                    Spacer()
                    Toggle("圆形印章", isOn: $circular)
                }
            }
            HStack {
                Button("导入透明图片…") {
                    dismiss()
                    pdf.importImage()
                }
                Spacer()
                Button("取消") { dismiss() }
                Button("插入") { insert() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(
                    mode == 0 ? strokes.isEmpty : seal.isEmpty)
            }
        }.padding(24).frame(width: 430).onAppear {
            saved = (try? SignatureVault.shared.list()) ?? []
        }
    }
    private func insert() {
        pdf.attempt {
            if mode == 0 {
                if saveToVault {
                    let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm"
                    let item = SavedSignature(label: "签名 \(f.string(from: Date()))", canvasSize: pad, strokes: strokes)
                    try? SignatureVault.shared.save(item)
                }
                let image = try SignatureVault.renderSignature(strokes, size: pad)
                _ = try pdf.placeImage(image, size: CGSize(width: pad.width * 0.55, height: pad.height * 0.55))
            } else {
                let (image, size) = try SignatureVault.renderSeal(title: seal, subtitle: subtitleText,
                                                                  color: preset.color, circular: circular)
                _ = try pdf.placeImage(image, size: CGSize(width: size.width * 0.72, height: size.height * 0.72))
            }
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
