import CoreText
import PDFKit
import UniformTypeIdentifiers
import Vision

struct OCRLine: Sendable {
    let text: String
    let bounds: CGRect
}
enum PageRendering {
    static func context(width: Int, height: Int) throws -> CGContext {
        guard width > 0, height > 0, width <= 16000, height <= 16000, width * height <= 40_000_000,
            let ctx = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        else { throw WorkspaceError("页面尺寸超出可渲染范围。") }
        return ctx
    }
    static func geometry(_ page: PDFPage) throws -> (CGRect, CGAffineTransform) {
        let geometry = try PageGeometryEngine(page)
        let size = geometry.displayedSize
        let pixels = CGAffineTransform(a: size.width, b: 0, c: 0, d: -size.height, tx: 0, ty: size.height)
        return (CGRect(origin: .zero, size: size), geometry.pageToVisual.concatenating(pixels))
    }
    static func image(_ page: PDFPage, scale: CGFloat = 2) throws -> CGImage {
        let (bounds, _) = try geometry(page)
        guard bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0 else {
            throw WorkspaceError("页面边界无效。")
        }
        let factor = min(
            scale, 8192 / max(bounds.width, bounds.height), sqrt(24_000_000 / (bounds.width * bounds.height)))
        let ctx = try context(
            width: max(1, Int(ceil(bounds.width * factor))), height: max(1, Int(ceil(bounds.height * factor))))
        ctx.scaleBy(x: CGFloat(ctx.width) / bounds.width, y: CGFloat(ctx.height) / bounds.height)
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(bounds)
        let rotated = page.bounds(for: .cropBox).applying(page.transform(for: .cropBox)).standardized
        ctx.translateBy(x: -rotated.minX, y: -rotated.minY)
        page.draw(with: .cropBox, to: ctx)
        guard let image = ctx.makeImage() else { throw WorkspaceError("页面渲染失败。") }
        return image
    }
    /// Renders the visible page while burning opaque black bars over any pending
    /// redaction overlays so Vision OCR and multimodal page images can never read
    /// through translucent redaction previews.
    static func sanitizedImage(_ page: PDFPage, scale: CGFloat = 2) throws -> CGImage {
        let redactions = page.annotations.filter(\.isRedaction)
        guard !redactions.isEmpty else { return try image(page, scale: scale) }
        let geometry = try PageGeometryEngine(page)
        let bounds = geometry.displayBounds
        guard bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0 else {
            throw WorkspaceError("页面边界无效。")
        }
        let factor = min(
            scale, 8192 / max(bounds.width, bounds.height), sqrt(24_000_000 / (bounds.width * bounds.height)))
        let ctx = try context(
            width: max(1, Int(ceil(bounds.width * factor))), height: max(1, Int(ceil(bounds.height * factor))))
        ctx.scaleBy(x: CGFloat(ctx.width) / bounds.width, y: CGFloat(ctx.height) / bounds.height)
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(bounds)
        let previousFlags = redactions.map(\.shouldDisplay)
        for item in redactions { item.shouldDisplay = false }
        defer { for (item, flag) in zip(redactions, previousFlags) { item.shouldDisplay = flag } }
        ctx.saveGState()
        let rotated = page.bounds(for: .cropBox).applying(page.transform(for: .cropBox)).standardized
        ctx.translateBy(x: -rotated.minX, y: -rotated.minY)
        page.draw(with: .cropBox, to: ctx)
        ctx.restoreGState()
        ctx.saveGState()
        ctx.setFillColor(NSColor.black.cgColor)
        for item in redactions {
            let rect = item.bounds.insetBy(dx: -1.5, dy: -1.5).applying(geometry.toDisplay).standardized
            ctx.fill(rect)
        }
        ctx.restoreGState()
        guard let image = ctx.makeImage() else { throw WorkspaceError("页面渲染失败。") }
        return image
    }
    static func paper(on page: PDFPage, near rect: CGRect) -> NSColor {
        // Sample a narrow ring of page-space pixels outside the glyph bounds.
        let region = rect.insetBy(dx: -2, dy: -2)
        guard region.width > 0, region.height > 0, let ctx = try? context(width: 32, height: 16), let data = ctx.data
        else { return .white }
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 16))
        ctx.scaleBy(x: 32 / region.width, y: 16 / region.height)
        ctx.translateBy(x: -region.minX, y: -region.minY)
        ctx.concatenate(page.transform(for: .cropBox).inverted())
        page.draw(with: .cropBox, to: ctx)
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        let sample = (0..<512).filter { $0 < 32 || $0 >= 480 || $0 % 32 == 0 || $0 % 32 == 31 }
        func median(_ channel: Int) -> CGFloat {
            let values = sample.map { pixels[$0 * 4 + channel] }.sorted()
            return CGFloat(values[values.count / 2]) / 255
        }
        return NSColor(srgbRed: median(0), green: median(1), blue: median(2), alpha: 1)
    }
    static func lettering(on page: PDFPage, in rect: CGRect, paper: NSColor) -> NSColor {
        guard rect.width > 0, rect.height > 0, let ctx = try? context(width: 96, height: 24),
            let data = ctx.data?.assumingMemoryBound(to: UInt8.self)
        else { return .black }
        ctx.setFillColor(paper.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: 96, height: 24))
        ctx.scaleBy(x: 96 / rect.width, y: 24 / rect.height)
        ctx.translateBy(x: -rect.minX, y: -rect.minY)
        ctx.concatenate(page.transform(for: .cropBox).inverted())
        page.draw(with: .cropBox, to: ctx)
        let background = [paper.redComponent, paper.greenComponent, paper.blueComponent].map { Int($0 * 255) }
        let ranked = (0..<(96 * 24)).map { i in
            (i, (0..<3).reduce(0) { $0 + abs(Int(data[i * 4 + $1]) - background[$1]) })
        }.sorted { $0.1 > $1.1 }
        let index = ranked[12].0 * 4
        return NSColor(
            srgbRed: CGFloat(data[index]) / 255, green: CGFloat(data[index + 1]) / 255,
            blue: CGFloat(data[index + 2]) / 255, alpha: 1)
    }
    static func flattened(_ document: PDFDocument) throws -> Data {
        guard document.allowsPrinting else { throw WorkspaceError("此文档限制导出。") }
        let storage = NSMutableData()
        guard let consumer = CGDataConsumer(data: storage),
            let output = CGContext(consumer: consumer, mediaBox: nil, nil)
        else { throw WorkspaceError("无法创建导出文件。") }
        for i in 0..<document.pageCount {
            try autoreleasepool {
                guard let page = document.page(at: i) else { throw WorkspaceError("无法读取页面。") }
                var box = try geometry(page).0
                let bitmap = try image(page, scale: 3)
                let boxData = Data(bytes: &box, count: MemoryLayout<CGRect>.size)
                output.beginPDFPage([kCGPDFContextMediaBox: boxData] as CFDictionary)
                // Only pixels enter this new file. Never draw the source CGPDFPage into the PDF context.
                output.draw(bitmap, in: box)
                output.endPDFPage()
            }
        }
        output.closePDF()
        return storage as Data
    }
    static func flattenedAsync(
        snapshot: Data,
        progress: @escaping @MainActor @Sendable (Int, Int) -> Void
    ) async throws -> Data {
        let job = Task.detached(priority: .userInitiated) { () throws -> Data in
            guard let document = PDFDocument(data: snapshot), document.pageCount > 0 else {
                throw WorkspaceError("无法读取待导出文档。")
            }
            guard document.allowsPrinting else { throw WorkspaceError("此文档限制导出。") }
            let storage = NSMutableData()
            guard let consumer = CGDataConsumer(data: storage),
                let output = CGContext(consumer: consumer, mediaBox: nil, nil)
            else { throw WorkspaceError("无法创建导出文件。") }
            let total = document.pageCount
            for i in 0..<total {
                try Task.checkCancellation()
                await progress(i + 1, total)
                try autoreleasepool {
                    guard let page = document.page(at: i) else { throw WorkspaceError("无法读取页面。") }
                    var box = try geometry(page).0
                    let bitmap = try image(page, scale: 3)
                    let boxData = Data(bytes: &box, count: MemoryLayout<CGRect>.size)
                    output.beginPDFPage([kCGPDFContextMediaBox: boxData] as CFDictionary)
                    output.draw(bitmap, in: box)
                    output.endPDFPage()
                }
            }
            try Task.checkCancellation()
            output.closePDF()
            return storage as Data
        }
        return try await withTaskCancellationHandler {
            try await job.value
        } onCancel: {
            job.cancel()
        }
    }
    static func embedTextLayer(on page: PDFPage, lines: [OCRLine]) throws -> PDFPage {
        let annotations = page.annotations
        let geometry = try PageGeometryEngine(page)
        var mediaBox = page.bounds(for: .mediaBox)
        let storage = NSMutableData()
        guard let consumer = CGDataConsumer(data: storage),
            let output = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)
        else { throw WorkspaceError("无法创建文字层。") }
        let boxData = Data(bytes: &mediaBox, count: MemoryLayout<CGRect>.size)
        output.beginPDFPage([kCGPDFContextMediaBox: boxData] as CFDictionary)
        output.saveGState()
        if let cgPage = page.pageRef {
            output.drawPDFPage(cgPage)
        } else {
            output.concatenate(page.transform(for: .mediaBox).inverted())
            let displaysAnnotations = page.displaysAnnotations
            page.displaysAnnotations = false
            page.draw(with: .mediaBox, to: output)
            page.displaysAnnotations = displaysAnnotations
        }
        output.restoreGState()
        output.saveGState()
        // Concatenate display-to-page transform so invisible text aligns accurately on 0/90/180/270 rotated scans.
        output.concatenate(geometry.toDisplay.inverted())
        output.setTextDrawingMode(.invisible)
        for line in lines where !line.text.isEmpty && line.bounds.width > 0 && line.bounds.height > 0 {
            let displayRect = line.bounds.applying(geometry.toDisplay).standardized
            guard displayRect.width > 0.5, displayRect.height > 0.5 else { continue }
            let fontSize = max(4, min(120, displayRect.height * 0.85))
            let font = NSFont(name: "PingFang SC", size: fontSize) ?? NSFont.systemFont(ofSize: fontSize)
            let attributed = NSAttributedString(string: line.text, attributes: [.font: font])
            let ctLine = CTLineCreateWithAttributedString(attributed)
            let ctWidth = CGFloat(CTLineGetTypographicBounds(ctLine, nil, nil, nil))
            let scaleX = ctWidth > 0 ? displayRect.width / ctWidth : 1
            output.textMatrix = CGAffineTransform(
                translationX: displayRect.minX,
                y: displayRect.minY + displayRect.height * 0.12
            ).scaledBy(x: scaleX, y: 1)
            CTLineDraw(ctLine, output)
        }
        output.restoreGState()
        output.endPDFPage()
        output.closePDF()
        guard let result = PDFDocument(data: storage as Data)?.page(at: 0) else {
            throw WorkspaceError("无法生成带文字层的页面。")
        }
        result.setBounds(page.bounds(for: .cropBox), for: .cropBox)
        result.rotation = page.rotation
        for annotation in annotations {
            if let copy = annotation.copy() as? PDFAnnotation {
                result.addAnnotation(copy)
            }
        }
        return result
    }
    @MainActor static func recognize(_ page: PDFPage) async throws -> [OCRLine] {
        let bitmap = try sanitizedImage(page)
        let (box, transform) = try geometry(page)
        let job = Task.detached(priority: .userInitiated) {
            try recognizeBitmap(bitmap, box: box, transform: transform)
        }
        return try await withTaskCancellationHandler {
            try await job.value
        } onCancel: {
            job.cancel()
        }
    }
    static func recognizeBitmap(_ bitmap: CGImage, box: CGRect, transform: CGAffineTransform) throws -> [OCRLine] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        request.usesLanguageCorrection = true
        try Task.checkCancellation()
        try VNImageRequestHandler(cgImage: bitmap).perform([request])
        try Task.checkCancellation()
        return (request.results ?? []).compactMap { observation -> OCRLine? in
            guard let text = observation.topCandidates(1).first?.string else { return nil }
            let b = observation.boundingBox
            let display = CGRect(
                x: b.minX * box.width, y: b.minY * box.height, width: b.width * box.width,
                height: b.height * box.height)
            return OCRLine(text: text, bounds: display.applying(transform.inverted()).standardized)
        }
    }

}
extension PDFController {
    func exportFlattened() {
        guard exportTask == nil else { return }
        guard document.allowsPrinting else { error = "此文档限制导出。"; return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.title = "固化导出"
        panel.message = "生成仅含页面图像的副本。文字覆盖和擦除将永久写入像素。"
        panel.nameFieldStringValue = (name as NSString).deletingPathExtension + "（固化）.pdf"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard url.standardizedFileURL != sourceURL?()?.standardizedFileURL else {
            error = "请选择与可编辑原件不同的文件名。"
            return
        }
        guard let snapshot = document.dataRepresentation() else {
            error = "无法读取待导出文档。"
            return
        }
        let total = count
        exportProgress = (0, total)
        exportTask = Task { [weak self] in
            defer {
                self?.exportProgress = nil
                self?.exportTask = nil
            }
            do {
                let data = try await PageRendering.flattenedAsync(snapshot: snapshot) { [weak self] current, total in
                    self?.exportProgress = (current, total)
                }
                try Task.checkCancellation()
                try data.write(to: url, options: .atomic)
            } catch is CancellationError {
                return
            } catch {
                self?.error = error.localizedDescription
            }
        }
    }
    func embedOCRTextLayer(_ batches: [(PDFPage, [OCRLine])]) throws {
        guard document.allowsDocumentAssembly else { throw WorkspaceError("此文档限制页面编辑。") }
        let original = (0..<count).compactMap(document.page(at:))
        var updated = original
        var replacements = [ObjectIdentifier: PDFPage]()
        for (page, lines) in batches where !lines.isEmpty {
            guard let idx = original.firstIndex(where: { $0 === page }) else { continue }
            let replacement = try PageRendering.embedTextLayer(on: page, lines: lines)
            updated[idx] = replacement
            replacements[ObjectIdentifier(page)] = replacement
        }
        guard !replacements.isEmpty else { return }
        let before = OutlineSnapshot.capture(document.outlineRoot)
        func remap(_ node: OutlineSnapshot.Node) -> OutlineSnapshot.Node {
            let replacement = node.page.flatMap { replacements[ObjectIdentifier($0)] }
            return .init(title: node.title, page: replacement ?? node.page, point: node.point, children: node.children.map(remap))
        }
        let after = OutlineSnapshot(roots: before.roots.map(remap))
        changeOrder(from: original, to: updated, title: "嵌入可搜索文字层",
                    applyOutline: before.roots.isEmpty ? nil : (before, after))
    }
    func recognize(page: PDFPage) async throws -> [OCRLine] {
        guard document.allowsCopying else { throw WorkspaceError("此文档限制文字提取。") }
        return try await PageRendering.recognize(page)
    }
}
