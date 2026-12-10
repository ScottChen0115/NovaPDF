import AppKit
import CoreGraphics
import PDFKit
import UniformTypeIdentifiers

struct RedactionPlan: Sendable {
    let pageIndicesToSanitize: Set<Int>
    let redactionRectsByPage: [Int: [CGRect]]
    let expectedRemovedTokens: [String]
}

struct RedactionVerificationReport: Sendable {
    let pageCount: Int
    let sanitizedPageCount: Int
    let vectorPreservedPageCount: Int
    let passed: Bool
    let failureReason: String?
}

enum RedactionPlanner {
    @MainActor static func plan(for document: PDFDocument, additionalTokens: [String] = []) -> RedactionPlan {
        var sanitize = Set<Int>()
        var rectsByPage = [Int: [CGRect]]()
        var tokens = Set(additionalTokens.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })

        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else { continue }
            let sensitive = page.annotations.filter { $0.isRedaction || $0.novaRole == "mask" }
            guard !sensitive.isEmpty else { continue }
            sanitize.insert(index)
            var rects = [CGRect]()
            for item in sensitive {
                let expanded = item.bounds.insetBy(dx: -1.5, dy: -1.5)
                rects.append(expanded)
                if item.isRedaction,
                   let hitText = page.selection(for: expanded)?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                   hitText.count >= 2 {
                    tokens.insert(hitText)
                }
            }
            rectsByPage[index] = rects
        }
        return RedactionPlan(pageIndicesToSanitize: sanitize,
                             redactionRectsByPage: rectsByPage,
                             expectedRemovedTokens: Array(tokens))
    }
}

enum SanitizedPageWriter {
    /// Streams a brand-new PDF directly to a temporary URL on disk:
    /// - Pages with redactions/masks are rasterized to pixels with opaque redaction bars burned in,
    ///   strictly clipped to the visible cropBox (destroying underlying text, hidden layers, and out-of-crop text).
    /// - Clean unmodified pages retain crisp vector drawing and selectable text via CGPDFPage.
    /// - Strips document metadata and incremental xref history.
    @MainActor static func writeSanitizedCopy(of document: PDFDocument,
                                              plan: RedactionPlan,
                                              to destination: URL,
                                              stripMetadata: Bool = true,
                                              scale: CGFloat = 3) throws -> RedactionVerificationReport {
        guard document.allowsPrinting else { throw WorkspaceError("此文档限制安全导出。") }
        guard document.pageCount > 0 else { throw WorkspaceError("文档为空。") }

        let fm = FileManager.default
        let tempDir = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                 appropriateFor: destination, create: true)
        let tempFile = tempDir.appendingPathComponent("sanitized.pdf")
        defer {
            try? fm.removeItem(at: tempFile)
            try? fm.removeItem(at: tempDir)
        }

        let auxInfo: [CFString: Any] = stripMetadata ? [
            kCGPDFContextCreator: "NovaPDF",
            kCGPDFContextAuthor: "",
            kCGPDFContextTitle: "",
            kCGPDFContextSubject: "",
            kCGPDFContextKeywords: "",
        ] : [:]

        guard let output = CGContext(tempFile as CFURL, mediaBox: nil, auxInfo as CFDictionary) else {
            throw WorkspaceError("无法创建临时安全导出文件。")
        }

        for index in 0..<document.pageCount {
            try autoreleasepool {
                guard let page = document.page(at: index) else { throw WorkspaceError("无法读取第 \(index + 1) 页。") }
                let geometry = try PageGeometryEngine(page)
                var box = geometry.displayBounds
                let boxData = Data(bytes: &box, count: MemoryLayout<CGRect>.size)

                if plan.pageIndicesToSanitize.contains(index) {
                    // Render the page pixels with opaque redaction boxes burned in, never copying CGPDFPage streams.
                    let bitmap = try renderSanitizedBitmap(page: page,
                                                           redactionRects: plan.redactionRectsByPage[index] ?? [],
                                                           scale: scale)
                    output.beginPDFPage([kCGPDFContextMediaBox: boxData] as CFDictionary)
                    output.draw(bitmap, in: box)
                    output.endPDFPage()
                } else {
                    // Preserve clean pages as crisp vectors with selectable text.
                    output.beginPDFPage([kCGPDFContextMediaBox: boxData] as CFDictionary)
                    output.saveGState()
                    output.setFillColor(NSColor.white.cgColor)
                    output.fill(box)
                    let rotated = page.bounds(for: .cropBox).applying(page.transform(for: .cropBox)).standardized
                    output.translateBy(x: -rotated.minX, y: -rotated.minY)
                    page.draw(with: .cropBox, to: output)
                    output.restoreGState()
                    output.endPDFPage()
                }
            }
        }
        output.closePDF()

        let report = ExportVerifier.verify(url: tempFile,
                                           expectedPageCount: document.pageCount,
                                           plan: plan)
        guard report.passed else {
            throw WorkspaceError(report.failureReason ?? "安全导出校验失败，已中止输出。")
        }

        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: tempFile)
        } else {
            try fm.moveItem(at: tempFile, to: destination)
        }
        return report
    }

    @MainActor private static func renderSanitizedBitmap(page: PDFPage,
                                                         redactionRects: [CGRect],
                                                         scale: CGFloat) throws -> CGImage {
        let geometry = try PageGeometryEngine(page)
        let bounds = geometry.displayBounds
        let factor = min(scale, 8192 / max(bounds.width, bounds.height),
                         sqrt(24_000_000 / max(1, bounds.width * bounds.height)))
        let ctx = try PageRendering.context(width: max(1, Int(ceil(bounds.width * factor))),
                                            height: max(1, Int(ceil(bounds.height * factor))))
        let sx = CGFloat(ctx.width) / bounds.width
        let sy = CGFloat(ctx.height) / bounds.height
        ctx.scaleBy(x: sx, y: sy)
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(bounds)

        // Draw original page content & non-redaction annotations
        let hiddenRedactions = page.annotations.filter(\.isRedaction)
        let previousFlags = hiddenRedactions.map(\.shouldDisplay)
        for item in hiddenRedactions { item.shouldDisplay = false }
        defer { for (item, flag) in zip(hiddenRedactions, previousFlags) { item.shouldDisplay = flag } }

        ctx.saveGState()
        let rotated = page.bounds(for: .cropBox).applying(page.transform(for: .cropBox)).standardized
        ctx.translateBy(x: -rotated.minX, y: -rotated.minY)
        page.draw(with: .cropBox, to: ctx)
        ctx.restoreGState()

        // Burn opaque black redaction bars into pixel buffer
        if !redactionRects.isEmpty {
            ctx.saveGState()
            ctx.setFillColor(NSColor.black.cgColor)
            for rect in redactionRects {
                let displayRect = rect.applying(geometry.toDisplay).standardized
                ctx.fill(displayRect)
            }
            ctx.restoreGState()
        }

        guard let image = ctx.makeImage() else { throw WorkspaceError("脱敏页面光栅化失败。") }
        return image
    }
}

enum ExportVerifier {
    static func verify(url: URL, expectedPageCount: Int, plan: RedactionPlan) -> RedactionVerificationReport {
        guard let cgDoc = CGPDFDocument(url as CFURL),
              let pdfDoc = PDFDocument(url: url),
              cgDoc.numberOfPages == expectedPageCount,
              pdfDoc.pageCount == expectedPageCount else {
            return RedactionVerificationReport(pageCount: 0, sanitizedPageCount: 0, vectorPreservedPageCount: 0,
                                               passed: false, failureReason: "导出副本页数校验失败。")
        }

        for index in plan.pageIndicesToSanitize {
            guard let page = pdfDoc.page(at: index) else {
                return RedactionVerificationReport(pageCount: pdfDoc.pageCount, sanitizedPageCount: 0,
                                                   vectorPreservedPageCount: 0, passed: false,
                                                   failureReason: "无法读取脱敏页 \(index + 1)。")
            }
            let extracted = page.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !extracted.isEmpty {
                return RedactionVerificationReport(pageCount: pdfDoc.pageCount, sanitizedPageCount: 0,
                                                   vectorPreservedPageCount: 0, passed: false,
                                                   failureReason: "第 \(index + 1) 页仍残留可提取底层文字，已拦截导出。")
            }
            if !page.annotations.isEmpty {
                return RedactionVerificationReport(pageCount: pdfDoc.pageCount, sanitizedPageCount: 0,
                                                   vectorPreservedPageCount: 0, passed: false,
                                                   failureReason: "第 \(index + 1) 页仍残留批注对象，已拦截导出。")
            }
            // Verify expected removed tokens do not appear in raw content stream bytes
            if let cgPage = cgDoc.page(at: index + 1), !plan.expectedRemovedTokens.isEmpty {
                let rawStrings = extractStreamData(from: cgPage)
                for token in plan.expectedRemovedTokens {
                    if rawStrings.localizedCaseInsensitiveContains(token) {
                        return RedactionVerificationReport(pageCount: pdfDoc.pageCount, sanitizedPageCount: 0,
                                                           vectorPreservedPageCount: 0, passed: false,
                                                           failureReason: "第 \(index + 1) 页底层流中检测到未彻底清除的敏感词。")
                    }
                }
            }
        }

        let sanitizedCount = plan.pageIndicesToSanitize.count
        let preservedCount = max(0, expectedPageCount - sanitizedCount)
        return RedactionVerificationReport(pageCount: expectedPageCount,
                                           sanitizedPageCount: sanitizedCount,
                                           vectorPreservedPageCount: preservedCount,
                                           passed: true,
                                           failureReason: nil)
    }

    private static func extractStreamData(from page: CGPDFPage) -> String {
        guard let dict = page.dictionary else { return "" }
        var stream: CGPDFStreamRef?
        if CGPDFDictionaryGetStream(dict, "Contents", &stream), let stream {
            var format: CGPDFDataFormat = .raw
            if let data = CGPDFStreamCopyData(stream, &format) as Data? {
                return String(decoding: data, as: UTF8.self)
            }
        }
        return ""
    }
}

extension PDFController {
    func exportRedactedCopy(validating: (@MainActor () -> Bool)? = nil) {
        guard document.allowsPrinting, canPerformPrimaryActions, !sessionClosed,
              validating?() != false else { error = "此文档限制安全导出，或待审阅范围已改变。"; return }
        view.finishInline()
        let before = revision
        let plan = RedactionPlanner.plan(for: document)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.title = "导出真脱敏安全副本"
        panel.message = plan.pageIndicesToSanitize.isEmpty
            ? "生成清理元数据与历史修订的干净矢量副本。"
            : "将对 \(plan.pageIndicesToSanitize.count) 个含脱敏/遮盖的页面执行像素级真擦除，其余 \(count - plan.pageIndicesToSanitize.count) 页保留清晰矢量与可选文字。"
        panel.nameFieldStringValue = (name as NSString).deletingPathExtension + "（安全脱敏）.pdf"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard revision == before, !sessionClosed, canPerformPrimaryActions,
              document.allowsPrinting, validating?() != false else {
            error = "文档或已采纳的脱敏区域已改变；未导出。"
            return
        }
        guard url.resolvingSymlinksInPath().standardizedFileURL != sourceURL?()?.resolvingSymlinksInPath().standardizedFileURL else {
            error = "请选择与可编辑原件不同的文件名。"
            return
        }
        attempt {
            _ = try SanitizedPageWriter.writeSanitizedCopy(of: document, plan: plan, to: url)
        }
    }
}
