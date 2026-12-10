import PDFKit

struct WorkspaceCommand: Identifiable {
    let title: String, alias: String, shortcut: String
    let reason: String?
    let action: @MainActor () -> Void
    var id: String { alias }
}

@MainActor enum CommandCatalog {
    static let keys: [String: CanvasTool] = ["v": .pointer, "h": .highlight, "u": .underline, "t": .text,
        "n": .note, "r": .rectangle, "p": .pen, "e": .eraser]
    static let tools: [(CanvasTool, String, String)] = [
        (.pointer,"选择","select"), (.highlight,"高亮","highlight"), (.underline,"下划线","underline"),
        (.text,"添加文字","text"), (.note,"便签","note"), (.rectangle,"矩形框","rectangle"),
        (.circle,"椭圆","circle ellipse ty"), (.line,"直线","line zx"), (.arrow,"箭头","arrow jt"),
        (.pen,"自由画笔","pen"), (.highlighterPen,"荧光笔","highlighter pen ygb"),
        (.eraser,"批注橡皮擦","eraser"), (.strike,"删除线","strikethrough"),
        (.original,"编辑原文","edit original"), (.mask,"局部擦除","mask"), (.redaction,"标记真脱敏","redact tm")]
    static func choose(_ tool: CanvasTool, in pdf: PDFController) {
        guard pdf.canPerformPrimaryActions else { return }
        guard tool == .pointer || (!pdf.isLocked && pdf.document.allowsCommenting) else { return }
        pdf.view.finishInline()
        if tool == .text || tool == .mask || tool == .original || tool == .redaction { pdf.mode = .edit }
        else if tool != .pointer { pdf.mode = .annotate }
        pdf.select(nil); pdf.tool = tool; pdf.focusCanvas()
    }
    static func entries(_ pdf: PDFController) -> [WorkspaceCommand] {
        var rows = [WorkspaceCommand]()
        let permission = (pdf.isLocked || !pdf.document.allowsCommenting) ? "文档限制编辑" : nil
        let assembly = (pdf.isLocked || !pdf.document.allowsDocumentAssembly) ? "文档限制页面整理" : nil
        func add(_ title: String, _ alias: String, _ key: String = "", _ reason: String? = nil, _ action: @escaping @MainActor () -> Void) {
            rows.append(.init(title: title, alias: alias, shortcut: key, reason: reason, action: action))
        }
        if !pdf.canPerformPrimaryActions {
            add("返回主文档","main document zd") { pdf.switchProjectTab(nil); pdf.focusCanvas() }
            add("添加关联文档","attach project add pdf","⇧⌘O") { pdf.chooseProjectDocuments() }
            add("打开文件","open dk","⌘O") { NSDocumentController.shared.openDocument(nil) }
            add("文档助手","assistant wdzs","⇧⌘A") { pdf.togglePanel(assistant: true) }
            return rows
        }
        add("添加关联文档","attach project add pdf","⇧⌘O") { pdf.chooseProjectDocuments() }
        add("查找文档","find cz","⌘F") { pdf.openFind() }
        add("左右分屏","split horizontal zyfp","⌃⌘D") { pdf.toggleSplit(.horizontal) }
        add("上下分屏","split vertical sxfp") { pdf.toggleSplit(.vertical) }
        if pdf.secondary != nil { add("关闭分屏","close split gbfp") { pdf.toggleSplit() } }
        add("对比两份 PDF…","compare diff duibi","⌥⌘D",pdf.isLocked && pdf.isPrimaryDocumentActive ? "文档尚未解锁" : nil) {
            pdf.beginComparison()
        }
        add("适应宽度","fit width sykd") { pdf.fitWidth() }
        add("适应页面","fit page syym","⌘9") { pdf.fitPage() }
        add("实际大小","actual size sjdx","⌘0") { pdf.view.scaleFactor = 1 }
        add("放大","zoom in fd","⌘+") { pdf.view.zoomIn(nil) }
        add("缩小","zoom out sx","⌘−") { pdf.view.zoomOut(nil) }
        for (theme, alias) in zip(PaperTheme.allCases, ["crisp cj","sepia yp","dusk ah ay","smart dark zn"]) {
            add(theme.rawValue, alias) { pdf.presentation.theme = theme }
        }
        for (tool,title,alias) in tools {
            add(title, alias, keys.first { $0.value == tool }?.key.uppercased() ?? "", tool == .pointer ? nil : permission) { choose(tool, in: pdf) }
        }
        add("水印","watermark sy","",permission) { pdf.inspectDecoration("watermark") }
        add("页眉页脚","header footer ymyj","",permission) { pdf.inspectDecoration("folio") }
        add("插入图片","insert image crtp","",permission) { pdf.importImage() }
        add("签名印章","signature stamp qmyz","",permission) { pdf.sheet = .signature }
        add("批量 OCR 并嵌入文字层", "batch OCR") { pdf.sheet = .batchOCR }
        add("文字识别","ocr wzsb") { pdf.sheet = .ocr }
        add("导出真脱敏副本","export redacted safe tm","") { pdf.exportRedactedCopy() }
        add("固化导出","export flatten ghdc","⇧⌥⌘S") { pdf.exportFlattened() }
        add("页面灯箱网格","page studio grid ymgzt","") { pdf.presentation.pageStudio.toggle() }
        add("裁剪页面","crop pages cjym","",assembly) { pdf.sheet = .crop }
        add("拆分文档","split pdf cfwd","",assembly) { pdf.sheet = .split }
        add("添加书签","add bookmark tjsq","",assembly) { pdf.attempt { try pdf.addBookmark(title: "第 \(pdf.pageNumber) 页") } }
        add("左旋页面","rotate left","",assembly) { pdf.attempt { try pdf.organize("rotate_ccw", numbers: pdf.selectedNumbers) } }
        add("右旋页面","rotate right","",assembly) { pdf.attempt { try pdf.organize("rotate_cw", numbers: pdf.selectedNumbers) } }
        add("插入空白页","insert blank","",assembly) { pdf.insertBlank() }
        add("插入页面","insert pages","",assembly) { pdf.insertPDF() }
        add("提取页面","extract pages","",assembly) { pdf.extract() }
        add("合并文档","merge pdf","",assembly) { pdf.insertPDF(append: true) }
        add("删除选中页","delete pages","",assembly ?? (pdf.selectedNumbers.count >= pdf.count ? "至少保留一页" : nil)) { pdf.sheet = .deletePages }
        add("清空本页批注","clear annotations","",permission) { pdf.sheet = .clearPage }
        add("打开文件","open dk","⌘O") { NSDocumentController.shared.openDocument(nil) }
        add("保存","save bc","⌘S") { pdf.saveFile?() }
        add("撤销","undo cx","⌘Z",pdf.undo.canUndo ? nil : "没有可撤销的操作") { pdf.undo.undo() }
        add("重做","redo cz","⇧⌘Z",pdf.undo.canRedo ? nil : "没有可重做的操作") { pdf.undo.redo() }
        add("文档助手","assistant wdzs","⇧⌘A") { pdf.togglePanel(assistant: true) }
        add("侧边栏", "sidebar cbl") { pdf.togglePanel(assistant: false) }
        for (title, alias, mode) in [("单页","single page", PDFDisplayMode.singlePage),
                                      ("连续滚动","continuous", .singlePageContinuous), ("双页","two up", .twoUpContinuous)] {
            add(title, alias) { pdf.view.displayMode = mode }
        }
        return rows
    }
    static func matches(_ query: String, pdf: PDFController) -> [WorkspaceCommand] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let n = Int(q), n > 0, let source = pdf.project.activeDocument {
            return [.init(title: "前往关联文档第 \(n) 页", alias: "linked goto", shortcut: "↩", reason: n > source.pageCount ? "页码超出范围" : nil) {
                pdf.project.navigate(to: source.id, pageNumber: n)
            }]
        }
        if let n = Int(q), n > 0, pdf.canPerformPrimaryActions {
            return [.init(title: "前往第 \(n) 页", alias: "goto", shortcut: "↩", reason: n > pdf.count ? "页码超出范围" : nil) {
                if let p = try? pdf.page(n) { pdf.jump(p) }
            }]
        }
        let list = entries(pdf)
        guard !q.isEmpty else { return Array(list.prefix(8)) }
        func rank(_ command: WorkspaceCommand) -> Int? {
            let words = [command.title] + command.alias.lowercased().split(separator: " ").map(String.init)
            if words.contains(q) { return 0 }
            if words.contains(where: { $0.hasPrefix(q) }) { return 1 }
            if command.alias.contains(q) || command.title.contains(q) { return 2 }
            for word in words {
                var letters = q[...]
                for letter in word where letters.first == letter { letters = letters.dropFirst() }
                if letters.isEmpty { return 3 }
            }
            return nil
        }
        return list.enumerated().compactMap { index, command in
            rank(command).map { (rank: $0, index: index, command: command) }
        }.sorted { ($0.rank, $0.index) < ($1.rank, $1.index) }.prefix(8).map(\.command)
    }
}
