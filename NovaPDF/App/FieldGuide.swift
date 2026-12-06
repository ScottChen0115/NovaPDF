import AppKit
import PDFKit

// A real, editable local PDF gives a first-time reader something to select, move and annotate.
@MainActor enum FieldGuide {
    static func make() -> PDFDocument {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 540, height: 700)
        guard let consumer = CGDataConsumer(data: data), let context = CGContext(consumer: consumer, mediaBox: &box, nil) else { return PDFDocument() }
        let titles = ["纸上阅读\n与编辑", "从一处批注开始", "与文档助手协作"]
        let lead = ["一份可以直接编辑的样本文档。选中一行文字，试着加上高亮，再点按它查看或删除批注。",
                    "批注保存在 PDF 中。你可以随时更改颜色、补充备注，或用撤销恢复刚刚删除的内容。",
                    "从一个具体的问题开始，让助手查找证据、解释选段，或按你的要求编辑页面。"]
        let details = [
            [("01", "找到目标页", "通过左侧缩略图、目录和批注列表跳转。按 ⌘F 查找文字，回车查看下一个匹配。"),
             ("02", "试试原文编辑", "切换到编辑，选择编辑原文，点按一行修改文字。普通保存保留编辑对象，固化导出生成像素副本。")],
            [("01", "标记选段", "按 H 选择高亮工具，再拖选文字。点按任一行即可选中整组高亮。"),
             ("02", "清理批注", "点按批注工具条上的删除，或按退格键。批注橡皮擦可连续擦除多个标记。"),
             ("03", "整理页面", "在「页面」模式插入空白页、合并文件或提取选页。按 ⌘Z 撤销修改。")],
            [("01", "连接助手", "在设置中选择接口和模型，再将密钥保存到钥匙串。"),
             ("02", "阅读扫描件", "「编辑」模式的文字识别工具支持离线识别简体中文、繁体中文和英文。"),
             ("03", "核对修改", "点击对话中的操作记录返回对应页面。助手运行时可以随时停止。")]]
        let ink = NSColor(srgbRed: 0.12, green: 0.13, blue: 0.18, alpha: 1)
        let blue = NSColor(srgbRed: 0.30, green: 0.31, blue: 0.64, alpha: 1)
        for index in titles.indices {
            context.beginPDFPage(nil)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            func text(_ string: String, _ x: CGFloat, _ top: CGFloat, _ width: CGFloat, _ height: CGFloat, _ font: NSFont, _ color: NSColor) {
                (string as NSString).draw(with: CGRect(x: x, y: 700 - top - height, width: width, height: height),
                    options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font, .foregroundColor: color])
            }
            func rule(_ y: CGFloat) {
                context.setFillColor(ink.withAlphaComponent(0.15).cgColor)
                context.fill(CGRect(x: 42, y: 700-y, width: 456, height: 0.7))
            }
            let mono = NSFont.monospacedSystemFont(ofSize: 9, weight: .medium)
            let serif = NSFont(name: "Songti SC", size: index == 0 ? 52 : 40) ?? .systemFont(ofSize: 46)
            text("NovaPDF   /   使用指南", 42, 34, 320, 18, mono, blue)
            text("第二版", 449, 34, 60, 18, mono, blue)
            rule(60)
            text(titles[index], 40, 82, 460, 130, serif, ink)
            let introY: CGFloat = index == 0 ? 221 : 152
            text(lead[index], 43, introY, 418, 64, .systemFont(ofSize: 15), ink)
            if index == 0 {
                let panel = CGRect(x: 42, y: 295, width: 456, height: 132)
                context.saveGState()
                context.clip(to: panel)
                context.setFillColor(NSColor(srgbRed: 0.91, green: 0.91, blue: 0.97, alpha: 1).cgColor)
                context.fill(panel)
                for n in 0..<18 {
                    let t = CGFloat(n)
                    context.beginPath()
                    context.move(to: CGPoint(x: 14+t*4, y: 285+t*3))
                    context.addCurve(to: CGPoint(x: 520+t*3, y: 390-t*3), control1: CGPoint(x: 220, y: 490+t*3), control2: CGPoint(x: 300, y: 225+t*7))
                    context.setStrokeColor(blue.withAlphaComponent(0.65).cgColor)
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

