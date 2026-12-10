import AppKit
import CoreText
import PDFKit

// A real, editable local PDF gives a first-time reader something to select, move and annotate.
@MainActor enum FieldGuide {
    static func make() -> PDFDocument {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 540, height: 700)
        guard let consumer = CGDataConsumer(data: data), let context = CGContext(consumer: consumer, mediaBox: &box, nil) else { return PDFDocument() }
        let titles = ["纸上阅读\n与编辑", "先预览，再写入", "双文档语义比对"]
        let lead = ["这份指南本身就是一份 PDF。试着选中上方的标题，按 ⌘K，看看能怎样改写它。",
                    "AI 的修改是一份提案，不会直接写进 PDF。先在画布上核对原句和新句，再决定是否接受。",
                    "把相关 PDF 放在同一个工作区。用 @ 指定资料来源，再从回答中的引用回到相应文档和页码。"]
        let details = [
            [("01", "试一次原位 AI 编辑", "选中文字按 ⌘K，输入「改成一句话」。没有选区时 ⌘K 打开命令面板；⌘I 可从当前页开始。"),
             ("02", "不用记住所有快捷键", "按 ⌘F 找词，⌃⌘D 分屏对照同一份文档。按 ⇧⌘P 直接打开命令面板；按 ⌘/ 查看分类快捷键。")],
            [("01", "逐条审阅画布 Diff", "红色划线是拟删除的原文，绿色是替换文字。先用 ⌥↑ 或 ⌥↓ 切换建议，然后按 ⌘Y 接受、⌘⌫ 拒绝。"),
             ("02", "整批接受，仍可撤销", "⇧⌘Y 接受全部建议；一次 ⌘Z 就能撤销整批。接受会改变当前文档，要写入文件请另按 ⌘S。"),
             ("03", "黑框不等于真脱敏", "核对并接受脱敏标记后，用「文件 → 导出真脱敏副本」。普通保存不会销毁原文；对外分享导出的副本。")],
            [("01", "明确哪些资料参与回答", "用 ⇧⌘O 添加只读关联 PDF。在助手里键入 @，选择文件、页码、表格或章节。点击回答中的引用核对原文。"),
             ("02", "定位两侧的实质差异", "按 ⌥⌘D 选择另一份 PDF，左右对照新增、修改、删除的段落。点击一处差异，核对两侧原文。"),
             ("03", "从表格核对一个数字", "在主文档用指针悬停于识别出的表格，可复制 Markdown 或导出 CSV；需要解释时点击「AI 解读」。")]]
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
            text("4.0 旗舰版", 442, 34, 68, 18, mono, blue)
            rule(60)
            if index == 2 {
                // Lay out the searchable Chinese chapter heading as one visible text run.
                // No multiline typesetter, font fallback between characters, or duplicate text layer.
                let face = CTFontCreateWithName("PingFangSC-Regular" as CFString, 40, nil)
                let heading = NSAttributedString(string: titles[index], attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): face,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): ink.cgColor,
                    NSAttributedString.Key(kCTLanguageAttributeName as String): "zh-Hans"
                ])
                context.saveGState()
                context.textMatrix = .identity
                context.textPosition = CGPoint(x: 40, y: 578)
                context.setTextDrawingMode(.fill)
                CTLineDraw(CTLineCreateWithAttributedString(heading), context)
                context.restoreGState()
            } else {
                text(titles[index], 40, 82, 460, 130, serif, ink)
            }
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
        // Embed bookmarks before finalizing the source PDF. Assigning a new PDFKit
        // outlineRoot afterwards can appear to work in memory but disappear on save.
        let chapters: [[String: Any]] = titles.enumerated().map { index, title in
            [kCGPDFOutlineTitle as String: title.replacingOccurrences(of: "\n", with: " "),
             kCGPDFOutlineDestination as String: index + 1]
        }
        CGPDFContextSetOutline(context, [kCGPDFOutlineChildren as String: chapters] as CFDictionary)
        context.closePDF()
        return PDFDocument(data: data as Data) ?? PDFDocument()
    }
}

