import AppKit
import CoreGraphics
import PDFKit
import UniformTypeIdentifiers

struct RedactionPlan: Sendable {
    let pageIndicesToSanitize: Set<Int>
    let redactionRectsByPage: [Int: [CGRect]]
    let redactionDisplayRectsByPage: [Int: [CGRect]]
    let expectedRemovedTokens: [String]

    init(
        pageIndicesToSanitize: Set<Int>,
        redactionRectsByPage: [Int: [CGRect]],
        redactionDisplayRectsByPage: [Int: [CGRect]] = [:],
        expectedRemovedTokens: [String]
    ) {
        self.pageIndicesToSanitize = pageIndicesToSanitize
        self.redactionRectsByPage = redactionRectsByPage
        self.redactionDisplayRectsByPage = redactionDisplayRectsByPage
        self.expectedRemovedTokens = expectedRemovedTokens
    }
}

struct RedactionVerificationReport: Sendable {
    let pageCount: Int
    let sanitizedPageCount: Int
    let vectorPreservedPageCount: Int
    let selectiveVectorRedactedPageCount: Int
    let passed: Bool
    let failureReason: String?

    init(
        pageCount: Int,
        sanitizedPageCount: Int,
        vectorPreservedPageCount: Int,
        selectiveVectorRedactedPageCount: Int = 0,
        passed: Bool,
        failureReason: String?
    ) {
        self.pageCount = pageCount
        self.sanitizedPageCount = sanitizedPageCount
        self.vectorPreservedPageCount = vectorPreservedPageCount
        self.selectiveVectorRedactedPageCount = selectiveVectorRedactedPageCount
        self.passed = passed
        self.failureReason = failureReason
    }
}

enum RedactionPlanner {
    @MainActor static func plan(for document: PDFDocument, additionalTokens: [String] = []) -> RedactionPlan {
        var sanitize = Set<Int>()
        var rectsByPage = [Int: [CGRect]]()
        var displayRectsByPage = [Int: [CGRect]]()
        var tokens = Set(additionalTokens.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })

        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else { continue }
            let sensitive = page.annotations.filter { $0.isRedaction || $0.novaRole == "mask" }
            guard !sensitive.isEmpty else { continue }
            sanitize.insert(index)
            let geometry = try? PageGeometryEngine(page)
            var rects = [CGRect]()
            var displayRects = [CGRect]()
            for item in sensitive {
                let expanded = item.bounds.insetBy(dx: -1.5, dy: -1.5)
                rects.append(expanded)
                if let geometry {
                    displayRects.append(expanded.applying(geometry.toDisplay).standardized)
                } else {
                    displayRects.append(expanded)
                }
                if item.isRedaction,
                   let hitText = page.selection(for: expanded)?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                   hitText.count >= 2 {
                    tokens.insert(hitText)
                }
            }
            rectsByPage[index] = rects
            displayRectsByPage[index] = displayRects
        }
        return RedactionPlan(pageIndicesToSanitize: sanitize,
                             redactionRectsByPage: rectsByPage,
                             redactionDisplayRectsByPage: displayRectsByPage,
                             expectedRemovedTokens: Array(tokens))
    }
}

enum SanitizedPageWriter {
    /// Streams a brand-new PDF directly to a temporary URL on disk:
    /// - Pages with redactions/masks undergo operator-level selective vector redaction via `PDFContentRewriter`
    ///   (stripping targeted text operators & burning solid black vector bars while preserving crisp selectable
    ///   vector text on untouched regions), automatically falling back to 4x pixel sanitization when overlapping
    ///   images or complex transparency groups.
    /// - Clean unmodified pages retain crisp vector drawing and selectable text via CGPDFPage.
    /// - Strips document metadata and incremental xref history.
    @MainActor static func writeSanitizedCopy(of document: PDFDocument,
                                              plan: RedactionPlan,
                                              to destination: URL,
                                              stripMetadata: Bool = true,
                                              scale: CGFloat = 4) throws -> RedactionVerificationReport {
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

        var selectiveVectorCount = 0

        for index in 0..<document.pageCount {
            try autoreleasepool {
                guard let page = document.page(at: index) else { throw WorkspaceError("无法读取第 \(index + 1) 页。") }
                let geometry = try PageGeometryEngine(page)
                var box = geometry.displayBounds
                let boxData = Data(bytes: &box, count: MemoryLayout<CGRect>.size)

                if plan.pageIndicesToSanitize.contains(index) {
                    let result = try PDFContentRewriter.redactRegions(
                        on: page,
                        rects: plan.redactionRectsByPage[index] ?? [],
                        expectedTokens: plan.expectedRemovedTokens,
                        fallbackScale: max(4, scale)
                    )
                    if result.preservedVectorText { selectiveVectorCount += 1 }
                    var sanitizedBox = result.page.bounds(for: .mediaBox)
                    let sanitizedBoxData = Data(bytes: &sanitizedBox, count: MemoryLayout<CGRect>.size)
                    output.beginPDFPage([kCGPDFContextMediaBox: sanitizedBoxData] as CFDictionary)
                    if let cgPage = result.page.pageRef {
                        output.drawPDFPage(cgPage)
                    } else {
                        result.page.draw(with: .mediaBox, to: output)
                    }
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
                                           plan: plan,
                                           selectiveVectorRedactedPageCount: selectiveVectorCount)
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
}

enum ExportVerifier {
    static func verify(
        url: URL,
        expectedPageCount: Int,
        plan: RedactionPlan,
        selectiveVectorRedactedPageCount: Int = 0
    ) -> RedactionVerificationReport {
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
            if !page.annotations.isEmpty {
                return RedactionVerificationReport(pageCount: pdfDoc.pageCount, sanitizedPageCount: 0,
                                                   vectorPreservedPageCount: 0, passed: false,
                                                   failureReason: "第 \(index + 1) 页仍残留批注对象，已拦截导出。")
            }
            let extracted = page.string ?? ""
            // Verify zero residual text inside every redacted rectangle.
            let displayRects = plan.redactionDisplayRectsByPage[index] ?? plan.redactionRectsByPage[index] ?? []
            for rect in displayRects {
                if let hit = page.selection(for: rect)?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !hit.isEmpty {
                    return RedactionVerificationReport(pageCount: pdfDoc.pageCount, sanitizedPageCount: 0,
                                                       vectorPreservedPageCount: 0, passed: false,
                                                       failureReason: "第 \(index + 1) 页脱敏区域内仍残留可提取文字，已拦截导出。")
                }
            }
            // Verify zero expected removed tokens in extracted text AND raw content stream bytes.
            for token in plan.expectedRemovedTokens where token.count >= 2 {
                if extracted.localizedCaseInsensitiveContains(token) {
                    return RedactionVerificationReport(pageCount: pdfDoc.pageCount, sanitizedPageCount: 0,
                                                       vectorPreservedPageCount: 0, passed: false,
                                                       failureReason: "第 \(index + 1) 页仍残留未彻底清除的敏感词。")
                }
            }
            if let cgPage = cgDoc.page(at: index + 1), !plan.expectedRemovedTokens.isEmpty {
                let rawStrings = extractStreamData(from: cgPage)
                for token in plan.expectedRemovedTokens where token.count >= 2 {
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
                                           selectiveVectorRedactedPageCount: selectiveVectorRedactedPageCount,
                                           passed: true,
                                           failureReason: nil)
    }

    private static func extractStreamData(from page: CGPDFPage) -> String {
        let streams = PDFStreamParser.extractDecodedStreams(from: page)
        return streams.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n")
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
            : "将对 \(plan.pageIndicesToSanitize.count) 个含脱敏区域的页面执行底层内容流精确擦除（复杂图像重叠页自动降级 4× 像素擦除），其余文字与页面保留清晰矢量与可选性。"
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
