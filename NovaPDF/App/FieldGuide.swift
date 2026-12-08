import AppKit
import PDFKit

// A real, editable local PDF gives a first-time reader something to select, move and annotate.
@MainActor enum FieldGuide {
    static func make() -> PDFDocument {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 540, height: 700)
        guard let consumer = CGDataConsumer(data: data), let context = CGContext(consumer: consumer, mediaBox: &box, nil) else { return PDFDocument() }
        let titles = ["纸上阅读\n与编辑", "专业编辑与脱敏", "深度 AI 协作"]
        let lead = ["一份可直接编辑的交互指南。按 ⌘K 呼出命令面板，体验 4 套护眼纸张主题、分屏与流畅阅读。",
                    "所有文字框、图形、笔迹与印章均可自由拖拽缩放，支持多范围裁剪、章节拆分与像素级真脱敏。",
                    "支持 DeepSeek、OpenAI、Anthropic 与本地 Ollama，结合本地语义检索与可跳转页码引用精准问答。"]
        let details = [
            [("01", "护眼主题与导航", "点击缩放百分比切换纯净原稿、羊皮护眼、暗夜静谧或智能深色；按 ⌘F 全文检索，⌃⌘D 开启分屏。"),
             ("02", "原文编辑与对象操控", "切换到「编辑」可直接修改原文、插入加密签名/矢量公章；指针模式下支持 8 控点缩放与 5pt 智能对齐吸附。")],
            [("01", "丰富批注与平滑笔迹", "按 H 高亮、P 样条平滑画笔或荧光笔；选中任意文字即可唤出选词卡，一键解释、翻译或钉为便签。"),
             ("02", "页面灯箱与批量裁剪", "在「页面」模式打开全画布灯箱网格，支持拖拽重排、奇偶/范围裁剪，以及按章节或页码拆分 PDF。"),
             ("03", "像素级真脱敏导出", "使用「标记真脱敏」或查找栏一键标记敏感词后导出真脱敏副本：脱敏页永久销毁原文，干净页保留清晰矢量。")],
            [("01", "多供应商与视觉识图", "按 ⌘, 配置 DeepSeek、OpenAI、Anthropic 或本机 Ollama；开启图像输入后可经审批查看图表与公式。"),
             ("02", "本地混合检索与引用回跳", "助手在本地执行 BM25 + 语义混合检索；点击回复中的 [p.1] 引用徽章即可直达对应段落并高亮脉冲定位。"),
             ("03", "全书批量离线 OCR", "通过「编辑 → 批量 OCR」离线识别扫描页并一次嵌入可搜索文字层，支持中途取消与 ⌘Z 完整撤销。")]]
        let ink = NSColor(srgbRed: 0.11, green: 0.12, blue: 0.16, alpha: 1)
        let blue = DesignTokens.rgb(0x2854D6)
        for index in titles.indices {
            context.beginPDFPage(nil)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            func text(_ string: String, _ x: CGFloat, _ top: CGFloat, _ width: CGFloat, _ height: CGFloat, _ font: NSFont, _ color: NSColor) {
                (string as NSString).draw(with: CGRect(x: x, y: 700 - top - height, width: width, height: height),
                    options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font, .foregroundColor: color])
            }
            func rule(_ y: CGFloat) {
                context.setFillColor(ink.withAlphaComponent(0.14).cgColor)
                context.fill(CGRect(x: 42, y: 700-y, width: 456, height: 0.7))
            }
            let mono = NSFont.monospacedSystemFont(ofSize: 9, weight: .medium)
            let serif = NSFont(name: "Songti SC", size: index == 0 ? 52 : 40) ?? .systemFont(ofSize: 46)
            text("NovaPDF   /   使用指南", 42, 34, 320, 18, mono, blue)
            text("3.0 正式版", 442, 34, 68, 18, mono, blue)
            rule(60)
            text(titles[index], 40, 82, 460, 130, serif, ink)
            let introY: CGFloat = index == 0 ? 221 : 152
            text(lead[index], 43, introY, 418, 64, .systemFont(ofSize: 15), ink)
            if index == 0 {
                let panel = CGRect(x: 42, y: 295, width: 456, height: 132)
                context.saveGState()
                context.clip(to: panel)
                context.setFillColor(NSColor(srgbRed: 0.93, green: 0.95, blue: 0.99, alpha: 1).cgColor)
                context.fill(panel)
                for n in 0..<18 {
                    let t = CGFloat(n)
                    context.beginPath()
                    context.move(to: CGPoint(x: 14+t*4, y: 285+t*3))
                    context.addCurve(to: CGPoint(x: 520+t*3, y: 390-t*3), control1: CGPoint(x: 220, y: 490+t*3), control2: CGPoint(x: 300, y: 225+t*7))
                    context.setStrokeColor(blue.withAlphaComponent(0.55).cgColor)
                    context.setLineWidth(0.9)
                    context.strokePath()
                }
                context.restoreGState()
            }
            let start: CGFloat = index == 0 ? 434 : 254
            for (i, item) in details[index].enumerated() {
                let y = start + CGFloat(i) * (index == 0 ? 83 : 112)
                text(item.0, 43, y+3, 38, 18, mono, blue)
                text(item.1, 84, y, 406, 26, .systemFont(ofSize: 18, weight: .semibold), ink)
                text(item.2, 84, y+29, 400, 62, .systemFont(ofSize: 13), ink)
            }
            rule(646)
            text("NovaPDF", 42, 659, 140, 20, .systemFont(ofSize: 10, weight: .medium), ink)
            text("0\(index+1) / 03", 438, 660, 74, 18, mono, blue)
            NSGraphicsContext.restoreGraphicsState()
            context.endPDFPage()
        }
        context.closePDF()
        let doc = PDFDocument(data: data as Data) ?? PDFDocument()
        let root = PDFOutline()
        for (index, title) in titles.enumerated() {
            guard let page = doc.page(at: index) else { continue }
            let node = PDFOutline()
            node.label = title.replacingOccurrences(of: "\n", with: " ")
            node.destination = PDFDestination(page: page, at: CGPoint(x: 0, y: 700))
            root.insertChild(node, at: index)
        }
        doc.outlineRoot = root
        return doc
    }
}

