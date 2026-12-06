import PDFKit
import SwiftUI

@MainActor @Observable final class DecorationDraft {
    let page: PDFPage
    let role: String
    let sample: PDFPage
    let number: Int
    private weak var pdf: PDFController?
    var first: Int { didSet { refresh() } }
    var last: Int { didSet { refresh() } }
    var style: Decoration { didSet { refresh() } }
    var error: String?
    init(pdf: PDFController, role: String, page: PDFPage) throws {
        self.pdf = pdf; self.page = page; self.role = role
        number = pdf.number(of: page) ?? 1
        guard let copy = page.copy() as? PDFPage else { throw WorkspaceError("无法预览当前页。") }
        sample = copy
        first = 1; last = pdf.count
        style = page.annotations.first(where: { $0.novaRole == role }).flatMap(Decoration.read) ?? Decoration()
        refresh()
    }
    func refresh() {
        guard let pdf else { return }
        for a in sample.annotations where a.novaRole == role { sample.removeAnnotation(a) }
        if first <= number && number <= last {
            do {
                for a in try pdf.decorations(style, role: role, page: page, number: number) { sample.addAnnotation(a) }
                error = nil
            } catch { self.error = error.localizedDescription }
        }
        pdf.view.overlay.needsDisplay = true
    }
    func apply(remove: Bool = false) {
        guard let pdf else { return }
        do {
            guard first <= last else { throw WorkspaceError("请检查页面范围。") }
            try pdf.applyDecoration(style, role: role, range: first...last, remove: remove)
            pdf.closeLiveInspector()
        } catch { self.error = error.localizedDescription }
    }
    func draw(in reader: ReadingView) {
        guard first <= number, number <= last, reader.visiblePages.contains(page),
              let ctx = NSGraphicsContext.current?.cgContext, let geometry = try? PageGeometryEngine(page) else { return }
        let rect = reader.convert(geometry.crop, from: page)
        ctx.saveGState()
        ctx.clip(to: rect)
        ctx.setFillColor(NSColor.white.cgColor); ctx.fill(rect)
        ctx.translateBy(x: rect.minX, y: reader.isFlipped ? rect.maxY : rect.minY)
        ctx.scaleBy(x: rect.width/geometry.displayedSize.width,
                    y: (reader.isFlipped ? -1 : 1) * rect.height/geometry.displayedSize.height)
        let transformed = geometry.crop.applying(sample.transform(for: .cropBox)).standardized
        ctx.translateBy(x: -transformed.minX, y: -transformed.minY)
        sample.draw(with: .cropBox, to: ctx)
        ctx.restoreGState()
    }
}
extension PDFController {
    func inspectDecoration(_ role: String) {
        attempt {
            try checkEditing()
            presentation.preview = try DecorationDraft(pdf: self, role: role, page: page(pageNumber))
            view.overlay.needsDisplay = true
        }
    }
    func closeLiveInspector() { presentation.preview = nil; view.overlay.needsDisplay = true; focusCanvas() }
}
struct LiveInspector: View {
    @Bindable var draft: DecorationDraft
    let pdf: PDFController
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(draft.role == "watermark" ? "水印" : "页眉页脚").font(DesignTokens.title)
            if draft.role == "watermark" {
                TextField("水印文字", text: $draft.style.text)
                Toggle("平铺整页", isOn: $draft.style.tiled)
                LabeledContent("透明度") { Slider(value: $draft.style.opacity, in: 0...1) }
                LabeledContent("旋转") { Slider(value: $draft.style.rotation, in: -180...180) }
            } else {
                TextField("页眉", text: $draft.style.header)
                TextField("页脚", text: $draft.style.footer)
                Text("{page} 当前页 · {total} 总页数").font(.caption)
            }
            ColorPicker("颜色", selection: Binding(get: { Color(nsColor: draft.style.color) }, set: {
                guard let c = NSColor($0).usingColorSpace(.sRGB) else { return }
                var s = draft.style; s.red = c.redComponent; s.green = c.greenComponent; s.blue = c.blueComponent
                draft.style = s
            }), supportsOpacity: false)
            HStack(spacing: 6) {
                Text("页码")
                TextField("起", value: $draft.first, format: .number).textFieldStyle(.roundedBorder).frame(width: 56)
                Text("至")
                TextField("止", value: $draft.last, format: .number).textFieldStyle(.roundedBorder).frame(width: 56)
            }
            if let error = draft.error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack(spacing: 8) {
                Button("移除", role: .destructive) { draft.apply(remove: true) }
                Spacer()
                Button("取消") { pdf.closeLiveInspector() }
                Button("应用") { draft.apply() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }.padding(16).frame(width: 280).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(DesignTokens.dividerHairline, lineWidth: 1))
            .shadow(color: .black.opacity(0.14), radius: 10, y: 3)
    }
}
