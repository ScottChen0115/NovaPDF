import AppKit
import CoreGraphics
import CoreText
import Foundation
import PDFKit

struct NativeTextEdit {
    let targetRects: [CGRect]
    let newText: String
    let format: TextFormat
    var baselineOrigin: CGPoint? = nil
    var paragraphBounds: CGRect? = nil
    var preferredLineHeight: CGFloat? = nil
    var originalTargetText: String? = nil
}

struct NativeRewriteResult {
    let page: PDFPage
    let usedScannedFallback: Bool
    let overflow: Bool
}

struct SelectiveRedactionPageResult {
    let page: PDFPage
    let preservedVectorText: Bool
}

@MainActor enum PDFContentRewriter {
    static let scannedFallbackNotice = "此页为扫描图像，已自动修补底图"

    /// Rewrites targeted text natively inside the PDF page's vector content stream.
    /// - Vector pages: strips targeted text-showing operators (`Tj`/`TJ`/`'`/`"`) directly from `/Contents`
    ///   (preserving gradients, tables, vector shapes, images, and untouched text with zero white masks),
    ///   then draws replacement text as crisp native CoreText vectors.
    /// - Scanned image pages (Option A): when no text operators intersect `targetRects`, generates a
    ///   localized edge-feathered background patch interpolated from surrounding paper pixels, draws native
    ///   vector CoreText on top, and reports `usedScannedFallback = true`.
    static func replaceText(on page: PDFPage, edits: [NativeTextEdit]) throws -> NativeRewriteResult {
        guard !edits.isEmpty else {
            return NativeRewriteResult(page: page, usedScannedFallback: false, overflow: false)
        }
        let geometry = try PageGeometryEngine(page)
        let originalAnnotations = page.annotations
        let originalCrop = page.bounds(for: .cropBox)
        let originalRotation = page.rotation

        // Obtain a clean single-page vector PDF with classic xref and directly patchable /Contents.
        let (baseData, baseCGPage, contentRefs) = try preparePatchableSinglePagePDF(from: page)
        let analysis = PDFStreamParser.analyze(baseCGPage)

        // Collect operator patches per stream, preserved partial-line snippets, and scanned fallback rects.
        var strippedRuns = [TextOperatorRun]()
        var strippedRunKeys = Set<String>()
        var preservedSnippets = [(text: String, rect: CGRect, format: TextFormat, baselineOrigin: CGPoint?)]()
        var scannedPatchRects = [CGRect]()
        var usedScannedFallback = false

        for edit in edits {
            let unionTarget = edit.targetRects.reduce(CGRect.null) { $0.union($1) }
            var matchedForEdit = [TextOperatorRun]()
            for rect in edit.targetRects {
                for run in analysis.textRuns(intersecting: rect, tolerance: 1.5) {
                    let key = "\(run.streamIndex):\(run.byteRange.lowerBound)-\(run.byteRange.upperBound)"
                    if strippedRunKeys.insert(key).inserted {
                        strippedRuns.append(run)
                        matchedForEdit.append(run)
                    }
                }
            }

            if matchedForEdit.isEmpty {
                // Option A: Scanned image page (no text operators in target rects) -> edge-feathered patch.
                usedScannedFallback = true
                scannedPatchRects.append(contentsOf: edit.targetRects)
            } else if edit.paragraphBounds == nil, !unionTarget.isNull, !unionTarget.isEmpty {
                // Check if any stripped run extended significantly past unionTarget (partial-line replacement).
                let combinedRunBounds = matchedForEdit.reduce(CGRect.null) { $0.union($1.bounds) }
                if combinedRunBounds.width > unionTarget.width + 6 {
                    let preserved = extractPreservedLineFragments(
                        on: page,
                        runBounds: combinedRunBounds,
                        excluding: unionTarget,
                        analysis: analysis
                    )
                    preservedSnippets.append(contentsOf: preserved)
                }
            }
        }

        // Apply operator-level stream stripping via ISO 32000-1 incremental update.
        let strippedCGPage: CGPDFPage
        if !strippedRuns.isEmpty {
            let patchedData = try patchContentStreams(
                in: baseData,
                streams: analysis.streams,
                contentRefs: contentRefs,
                removing: strippedRuns
            )
            guard let provider = CGDataProvider(data: patchedData as CFData),
                  let cgDoc = CGPDFDocument(provider),
                  let first = cgDoc.page(at: 1) else {
                throw WorkspaceError("无法解析重写后的 PDF 页面流。")
            }
            strippedCGPage = first
        } else {
            strippedCGPage = baseCGPage
        }

        // Composite stripped vector page + any Option A feathered patches + new vector CoreText glyphs.
        var mediaBox = page.bounds(for: .mediaBox)
        let outputStorage = NSMutableData()
        guard let consumer = CGDataConsumer(data: outputStorage),
              let output = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw WorkspaceError("无法创建矢量页面输出上下文。")
        }

        let boxData = Data(bytes: &mediaBox, count: MemoryLayout<CGRect>.size)
        output.beginPDFPage([kCGPDFContextMediaBox: boxData] as CFDictionary)

        // 1. Draw the stripped vector page (100% vector gradients, tables, images, untouched text).
        output.saveGState()
        output.drawPDFPage(strippedCGPage)
        output.restoreGState()

        // 2. For scanned image pages (Option A), draw localized edge-feathered background patches.
        if !scannedPatchRects.isEmpty {
            for rect in scannedPatchRects {
                if let patch = makeFeatheredBackgroundPatch(on: page, rect: rect) {
                    output.saveGState()
                    output.interpolationQuality = .high
                    output.draw(patch.image, in: patch.drawRect)
                    output.restoreGState()
                }
            }
        }

        // 3. Draw preserved prefix/suffix snippets from any partial-line operator split.
        for snippet in preservedSnippets where !snippet.text.isEmpty {
            drawSingleLineVectorText(
                snippet.text,
                in: snippet.rect,
                format: snippet.format,
                baselineOrigin: snippet.baselineOrigin,
                geometry: geometry,
                context: output
            )
        }

        // 4. Draw new replacement text as crisp native CoreText vectors.
        var anyOverflow = false
        for edit in edits {
            guard !edit.newText.isEmpty else { continue }
            if let paragraphBounds = edit.paragraphBounds {
                let displayed = paragraphBounds.applying(geometry.toDisplay).standardized.intersection(geometry.displayBounds)
                guard !displayed.isEmpty else { continue }
                let lineHeight = edit.preferredLineHeight
                    ?? ParagraphReflowEngine.lineHeight(edit.targetRects, geometry: geometry, fallback: edit.format.size)
                let layout = try ParagraphReflowEngine.layout(
                    edit.newText,
                    in: displayed,
                    format: edit.format,
                    preferredLineHeight: lineHeight
                )
                anyOverflow = anyOverflow || layout.overflow
                var fitted = edit.format
                fitted.size = layout.fontSize
                let baselineSpacing = max(fitted.size, min(max(0, lineHeight) * (layout.fontSize / max(1, edit.format.size)), fitted.size * 1.4))
                let lineSpacing = max(0, baselineSpacing - fitted.size * 1.05)
                drawParagraphVectorText(
                    edit.newText,
                    inDisplayRect: displayed,
                    format: fitted,
                    lineSpacing: lineSpacing,
                    geometry: geometry,
                    context: output
                )
            } else if let primaryRect = edit.targetRects.first {
                drawSingleLineVectorText(
                    edit.newText,
                    in: primaryRect,
                    format: edit.format,
                    baselineOrigin: edit.baselineOrigin,
                    geometry: geometry,
                    context: output
                )
            }
        }

        output.endPDFPage()
        output.closePDF()

        guard let resultDoc = PDFDocument(data: outputStorage as Data),
              let resultPage = resultDoc.page(at: 0) else {
            throw WorkspaceError("无法生成原生矢量重写页面。")
        }
        resultPage.setBounds(originalCrop, for: .cropBox)
        resultPage.rotation = originalRotation

        // Preserve all existing annotations (links, widgets, highlights, stamps, etc.) cleanly.
        for annotation in originalAnnotations {
            if let copy = annotation.copy() as? PDFAnnotation {
                resultPage.addAnnotation(copy)
            }
        }

        return NativeRewriteResult(
            page: resultPage,
            usedScannedFallback: usedScannedFallback,
            overflow: anyOverflow
        )
    }

    /// Operator-level selective vector redaction:
    /// Strips ONLY text operators intersecting `rects` from the page content stream, burns solid opaque black
    /// vector redaction bars over `rects`, and preserves crisp selectable vector text everywhere else on the page!
    /// Automatically falls back to 4x pixel-level sanitization when a redaction rect overlaps an Image XObject,
    /// inline image, Form XObject, or transparency group, ensuring 100% zero-residual security.
    static func redactRegions(
        on page: PDFPage,
        rects: [CGRect],
        expectedTokens: [String] = [],
        fallbackScale: CGFloat = 4
    ) throws -> SelectiveRedactionPageResult {
        guard !rects.isEmpty else {
            return SelectiveRedactionPageResult(page: page, preservedVectorText: true)
        }
        let geometry = try PageGeometryEngine(page)
        let (baseData, baseCGPage, contentRefs) = try preparePatchableSinglePagePDF(from: page)
        let analysis = PDFStreamParser.analyze(baseCGPage)

        // Safety gate: fall back to 4x full-page pixel sanitization when complex compositing or image overlap exists.
        let overlapsImage = analysis.images.contains { img in
            rects.contains { $0.intersects(img.bounds) }
        }
        let canUseSelectiveVector = analysis.hasTextOperators
            && !analysis.hasTransparencyGroup
            && !analysis.hasFormXObjects
            && !analysis.hasInlineImages
            && !overlapsImage

        if canUseSelectiveVector {
            var strippedRuns = [TextOperatorRun]()
            var seenKeys = Set<String>()
            var preservedSnippets = [(text: String, rect: CGRect, format: TextFormat, baselineOrigin: CGPoint?)]()

            for rect in rects {
                for run in analysis.textRuns(intersecting: rect, tolerance: 1.5) {
                    let key = "\(run.streamIndex):\(run.byteRange.lowerBound)-\(run.byteRange.upperBound)"
                    if seenKeys.insert(key).inserted {
                        strippedRuns.append(run)
                        if run.bounds.width > rect.width + 6 {
                            let fragments = extractPreservedLineFragments(
                                on: page,
                                runBounds: run.bounds,
                                excluding: rect,
                                analysis: analysis
                            )
                            // Never re-emit any fragment that intersects another redaction rect or contains an expected secret token.
                            let safe = fragments.filter { frag in
                                !rects.contains(where: { $0.intersects(frag.rect) })
                                    && !expectedTokens.contains(where: { !$0.isEmpty && frag.text.localizedCaseInsensitiveContains($0) })
                            }
                            preservedSnippets.append(contentsOf: safe)
                        }
                    }
                }
            }

            let strippedCGPage: CGPDFPage?
            if !strippedRuns.isEmpty {
                let patchedData = try patchContentStreams(
                    in: baseData,
                    streams: analysis.streams,
                    contentRefs: contentRefs,
                    removing: strippedRuns
                )
                strippedCGPage = CGDataProvider(data: patchedData as CFData)
                    .flatMap { CGPDFDocument($0) }
                    .flatMap { $0.page(at: 1) }
            } else {
                strippedCGPage = baseCGPage
            }

            if let strippedCGPage {
                var displayBox = geometry.displayBounds
                let storage = NSMutableData()
                if let consumer = CGDataConsumer(data: storage),
                   let output = CGContext(consumer: consumer, mediaBox: &displayBox, nil) {
                    let boxData = Data(bytes: &displayBox, count: MemoryLayout<CGRect>.size)
                    output.beginPDFPage([kCGPDFContextMediaBox: boxData] as CFDictionary)
                    output.saveGState()
                    output.setFillColor(NSColor.white.cgColor)
                    output.fill(displayBox)
                    // Clip strictly to visible displayBounds so out-of-crop text is also excluded.
                    output.clip(to: displayBox)
                    output.concatenate(geometry.toDisplay)
                    output.drawPDFPage(strippedCGPage)
                    output.restoreGState()

                    // Draw any non-redacted prefix/suffix fragments on partially redacted lines.
                    for snippet in preservedSnippets where !snippet.text.isEmpty {
                        let displayRect = snippet.rect.applying(geometry.toDisplay).standardized
                        let displayBaseline = snippet.baselineOrigin?.applying(geometry.toDisplay)
                        drawLineInDisplaySpace(
                            snippet.text,
                            inDisplayRect: displayRect,
                            format: snippet.format,
                            displayBaseline: displayBaseline,
                            context: output
                        )
                    }

                    // Burn opaque black vector redaction rectangles.
                    output.saveGState()
                    output.setFillColor(NSColor.black.cgColor)
                    for rect in rects {
                        output.fill(rect.applying(geometry.toDisplay).standardized)
                    }
                    output.restoreGState()

                    output.endPDFPage()
                    output.closePDF()

                    if let candidateDoc = PDFDocument(data: storage as Data),
                       let candidatePage = candidateDoc.page(at: 0),
                       verifyZeroResidualInRedactedRects(page: candidatePage,
                                                         displayRects: rects.map { $0.applying(geometry.toDisplay).standardized },
                                                         expectedTokens: expectedTokens) {
                        return SelectiveRedactionPageResult(page: candidatePage, preservedVectorText: true)
                    }
                }
            }
        }

        // High-DPI 4x sanitized pixel fallback (guaranteed zero residual text/image leakage).
        let fallbackPage = try rasterizedSanitizedPage(page: page, redactionRects: rects, scale: fallbackScale)
        return SelectiveRedactionPageResult(page: fallbackPage, preservedVectorText: false)
    }

    // MARK: - Verification Helper

    private static func verifyZeroResidualInRedactedRects(
        page: PDFPage,
        displayRects: [CGRect],
        expectedTokens: [String]
    ) -> Bool {
        let fullText = page.string ?? ""
        for token in expectedTokens where token.count >= 2 {
            if fullText.localizedCaseInsensitiveContains(token) { return false }
        }
        for rect in displayRects {
            if let hit = page.selection(for: rect)?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
               !hit.isEmpty {
                return false
            }
        }
        if let cgPage = page.pageRef {
            let streams = PDFStreamParser.extractDecodedStreams(from: cgPage)
            let combined = streams.map { String(decoding: $0, as: UTF8.self) }.joined()
            for token in expectedTokens where token.count >= 2 {
                if combined.localizedCaseInsensitiveContains(token) { return false }
            }
        }
        return true
    }

    // MARK: - High-DPI Sanitized Fallback

    private static func rasterizedSanitizedPage(page: PDFPage, redactionRects: [CGRect], scale: CGFloat) throws -> PDFPage {
        let geometry = try PageGeometryEngine(page)
        var box = geometry.displayBounds
        let factor = min(scale, 8192 / max(box.width, box.height),
                         sqrt(24_000_000 / max(1, box.width * box.height)))
        let ctx = try PageRendering.context(width: max(1, Int(ceil(box.width * factor))),
                                            height: max(1, Int(ceil(box.height * factor))))
        ctx.scaleBy(x: CGFloat(ctx.width) / box.width, y: CGFloat(ctx.height) / box.height)
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(box)

        let hiddenRedactions = page.annotations.filter(\.isRedaction)
        let previousFlags = hiddenRedactions.map(\.shouldDisplay)
        for item in hiddenRedactions { item.shouldDisplay = false }
        defer { for (item, flag) in zip(hiddenRedactions, previousFlags) { item.shouldDisplay = flag } }

        ctx.saveGState()
        let rotated = page.bounds(for: .cropBox).applying(page.transform(for: .cropBox)).standardized
        ctx.translateBy(x: -rotated.minX, y: -rotated.minY)
        page.draw(with: .cropBox, to: ctx)
        ctx.restoreGState()

        ctx.saveGState()
        ctx.setFillColor(NSColor.black.cgColor)
        for rect in redactionRects {
            ctx.fill(rect.applying(geometry.toDisplay).standardized)
        }
        ctx.restoreGState()

        guard let bitmap = ctx.makeImage() else { throw WorkspaceError("脱敏页面光栅化失败。") }
        let storage = NSMutableData()
        guard let consumer = CGDataConsumer(data: storage),
              let output = CGContext(consumer: consumer, mediaBox: &box, nil) else {
            throw WorkspaceError("无法创建脱敏输出页面。")
        }
        let boxData = Data(bytes: &box, count: MemoryLayout<CGRect>.size)
        output.beginPDFPage([kCGPDFContextMediaBox: boxData] as CFDictionary)
        output.draw(bitmap, in: box)
        output.endPDFPage()
        output.closePDF()
        guard let result = PDFDocument(data: storage as Data)?.page(at: 0) else {
            throw WorkspaceError("无法读取脱敏结果页面。")
        }
        return result
    }

    // MARK: - Option A: Edge-Feathered Scanned Background Patch

    private static func makeFeatheredBackgroundPatch(on page: PDFPage, rect: CGRect) -> (image: CGImage, drawRect: CGRect)? {
        let pad: CGFloat = 3.0
        let sampleRegion = rect.insetBy(dx: -pad, dy: -pad)
        guard sampleRegion.width > 2, sampleRegion.height > 2 else { return nil }
        let scale: CGFloat = 3.0
        let w = max(12, min(1200, Int(ceil(sampleRegion.width * scale))))
        let h = max(8, min(600, Int(ceil(sampleRegion.height * scale))))
        guard let ctx = try? PageRendering.context(width: w, height: h), let raw = ctx.data else { return nil }

        // Render the source page neighborhood into the buffer.
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.saveGState()
        ctx.scaleBy(x: CGFloat(w) / sampleRegion.width, y: CGFloat(h) / sampleRegion.height)
        ctx.translateBy(x: -sampleRegion.minX, y: -sampleRegion.minY)
        let displays = page.displaysAnnotations
        page.displaysAnnotations = false
        ctx.concatenate(page.transform(for: .cropBox).inverted())
        page.draw(with: .cropBox, to: ctx)
        page.displaysAnnotations = displays
        ctx.restoreGState()

        let bytes = raw.assumingMemoryBound(to: UInt8.self)
        let bpr = ctx.bytesPerRow

        // Extract top, bottom, left, right border color profiles (1px inside boundary).
        func readRGB(_ x: Int, _ y: Int) -> (CGFloat, CGFloat, CGFloat) {
            let cx = max(0, min(w - 1, x))
            let cy = max(0, min(h - 1, y))
            let i = cy * bpr + cx * 4
            return (CGFloat(bytes[i]), CGFloat(bytes[i + 1]), CGFloat(bytes[i + 2]))
        }

        // Compute median border profiles along each side (resistant to stray glyph ink touching edge).
        var topRow = [(CGFloat, CGFloat, CGFloat)](repeating: (255, 255, 255), count: w)
        var bottomRow = [(CGFloat, CGFloat, CGFloat)](repeating: (255, 255, 255), count: w)
        for x in 0..<w {
            topRow[x] = readRGB(x, 1)
            bottomRow[x] = readRGB(x, h - 2)
        }
        var leftCol = [(CGFloat, CGFloat, CGFloat)](repeating: (255, 255, 255), count: h)
        var rightCol = [(CGFloat, CGFloat, CGFloat)](repeating: (255, 255, 255), count: h)
        for y in 0..<h {
            leftCol[y] = readRGB(1, y)
            rightCol[y] = readRGB(w - 2, y)
        }

        guard let outCtx = try? PageRendering.context(width: w, height: h), let outRaw = outCtx.data else { return nil }
        let out = outRaw.assumingMemoryBound(to: UInt8.self)
        let outBpr = outCtx.bytesPerRow
        let featherPx = max(2, min(6, Int(round(pad * scale * 0.65))))

        for y in 0..<h {
            let ty = CGFloat(y) / CGFloat(max(1, h - 1))
            for x in 0..<w {
                let tx = CGFloat(x) / CGFloat(max(1, w - 1))
                // Smooth transfinite (Coons-style) bilinear edge interpolation preserves scan gradients.
                let tbR = topRow[x].0 * (1 - ty) + bottomRow[x].0 * ty
                let tbG = topRow[x].1 * (1 - ty) + bottomRow[x].1 * ty
                let tbB = topRow[x].2 * (1 - ty) + bottomRow[x].2 * ty

                let lrR = leftCol[y].0 * (1 - tx) + rightCol[y].0 * tx
                let lrG = leftCol[y].1 * (1 - tx) + rightCol[y].1 * tx
                let lrB = leftCol[y].2 * (1 - tx) + rightCol[y].2 * tx

                let r = min(255, max(0, (tbR * 0.65 + lrR * 0.35)))
                let g = min(255, max(0, (tbG * 0.65 + lrG * 0.35)))
                let b = min(255, max(0, (tbB * 0.65 + lrB * 0.35)))

                let edgeDist = min(min(x, w - 1 - x), min(y, h - 1 - y))
                let alpha: CGFloat = edgeDist < featherPx ? CGFloat(edgeDist + 1) / CGFloat(featherPx + 1) : 1.0

                let i = y * outBpr + x * 4
                // Premultiplied RGBA8
                out[i] = UInt8(round(r * alpha))
                out[i + 1] = UInt8(round(g * alpha))
                out[i + 2] = UInt8(round(b * alpha))
                out[i + 3] = UInt8(round(255 * alpha))
            }
        }
        guard let img = outCtx.makeImage() else { return nil }
        return (img, sampleRegion)
    }

    // MARK: - CoreText Vector Drawing

    private static func drawSingleLineVectorText(
        _ text: String,
        in pageRect: CGRect,
        format: TextFormat,
        baselineOrigin: CGPoint?,
        geometry: PageGeometryEngine,
        context: CGContext
    ) {
        let displayRect = pageRect.applying(geometry.toDisplay).standardized
        let displayBaseline = baselineOrigin?.applying(geometry.toDisplay)
        context.saveGState()
        context.concatenate(geometry.toDisplay.inverted())
        drawLineInDisplaySpace(text, inDisplayRect: displayRect, format: format,
                               displayBaseline: displayBaseline, context: context)
        context.restoreGState()
    }

    private static func drawLineInDisplaySpace(
        _ text: String,
        inDisplayRect displayRect: CGRect,
        format: TextFormat,
        displayBaseline: CGPoint?,
        context: CGContext
    ) {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let font = format.font
        let ctFont = font as CTFont
        let descent = CTFontGetDescent(ctFont)
        let leading = max(CTFontGetAscent(ctFont) + descent + CTFontGetLeading(ctFont), format.size * 1.2)
        let startX = displayBaseline?.x ?? displayRect.minX
        let startY = displayBaseline?.y ?? (displayRect.minY + max(descent, displayRect.height * 0.16))

        for (index, lineText) in lines.enumerated() where !lineText.isEmpty {
            let attr = NSAttributedString(string: lineText, attributes: [
                .font: font,
                .foregroundColor: format.color,
            ])
            let ctLine = CTLineCreateWithAttributedString(attr)
            context.textMatrix = .identity
            context.textPosition = CGPoint(x: startX, y: startY - CGFloat(index) * leading)
            CTLineDraw(ctLine, context)
        }
    }

    private static func drawParagraphVectorText(
        _ text: String,
        inDisplayRect displayRect: CGRect,
        format: TextFormat,
        lineSpacing: CGFloat,
        geometry: PageGeometryEngine,
        context: CGContext
    ) {
        context.saveGState()
        context.concatenate(geometry.toDisplay.inverted())
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineSpacing = lineSpacing
        let attributed = NSAttributedString(string: text, attributes: [
            .font: format.font,
            .foregroundColor: format.color,
            .paragraphStyle: paragraph,
        ])
        let setter = CTFramesetterCreateWithAttributedString(attributed as CFAttributedString)
        let insetRect = CGRect(
            x: displayRect.minX + 1,
            y: displayRect.minY,
            width: max(1, displayRect.width - 2),
            height: max(1, displayRect.height)
        )
        let path = CGPath(rect: insetRect, transform: nil)
        let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), path, nil)
        context.textMatrix = .identity
        CTFrameDraw(frame, context)
        context.restoreGState()
    }

    // MARK: - Partial-Line Fragment Preservation

    private static func extractPreservedLineFragments(
        on page: PDFPage,
        runBounds: CGRect,
        excluding targetRect: CGRect,
        analysis: PageContentAnalysis
    ) -> [(text: String, rect: CGRect, format: TextFormat, baselineOrigin: CGPoint?)] {
        var result = [(String, CGRect, TextFormat, CGPoint?)]()
        let leftWidth = targetRect.minX - runBounds.minX
        if leftWidth > 4.0 {
            let leftRect = CGRect(x: runBounds.minX, y: runBounds.minY, width: leftWidth - 2.0, height: runBounds.height)
            if let sel = page.selection(for: leftRect),
               let text = sel.string, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let actual = sel.bounds(for: page)
                let overlap = actual.intersection(targetRect)
                if overlap.isEmpty || overlap.width < min(2.0, actual.width * 0.25),
                   actual.maxX <= targetRect.minX + 1.0 {
                    let resolved = PDFFontMatcher.resolveFormat(page: page, selection: sel, rect: actual, analysis: analysis, textHint: text)
                    let baseline = resolved.baselineOrigin.map { CGPoint(x: actual.minX, y: $0.y) }
                    result.append((text, actual, resolved.format, baseline))
                }
            }
        }
        let rightWidth = runBounds.maxX - targetRect.maxX
        if rightWidth > 4.0 {
            let rightRect = CGRect(x: targetRect.maxX + 2.0, y: runBounds.minY, width: rightWidth - 2.0, height: runBounds.height)
            if let sel = page.selection(for: rightRect),
               let text = sel.string, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let actual = sel.bounds(for: page)
                let overlap = actual.intersection(targetRect)
                if overlap.isEmpty || overlap.width < min(2.0, actual.width * 0.25),
                   actual.minX >= targetRect.maxX - 1.0 {
                    let resolved = PDFFontMatcher.resolveFormat(page: page, selection: sel, rect: actual, analysis: analysis, textHint: text)
                    let baseline = resolved.baselineOrigin.map { CGPoint(x: actual.minX, y: $0.y) }
                    result.append((text, actual, resolved.format, baseline))
                }
            }
        }
        return result
    }

    // MARK: - ISO 32000-1 Single-Page Stream Patching & Incremental Update

    private struct PDFObjectRef {
        let number: Int
        let generation: Int
    }

    private static func preparePatchableSinglePagePDF(from page: PDFPage) throws -> (Data, CGPDFPage, [PDFObjectRef]) {
        // Try page.dataRepresentation first (zero re-encoding of untouched page resources).
        if let rawData = page.dataRepresentation,
           let provider = CGDataProvider(data: rawData as CFData),
           let cgDoc = CGPDFDocument(provider),
           let cgPage = cgDoc.page(at: 1),
           hasClassicXRef(rawData),
           let refs = locateContentsRefs(in: rawData),
           refs.count == PDFStreamParser.extractDecodedStreams(from: cgPage).count {
            return (rawData, cgPage, refs)
        }

        // Normalize into a clean PDF 1.4 vector page via CGPDFContext (always classic xref + direct /Contents).
        var mediaBox = page.bounds(for: .mediaBox)
        let storage = NSMutableData()
        guard let consumer = CGDataConsumer(data: storage),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw WorkspaceError("无法标准化 PDF 页面。")
        }
        let boxData = Data(bytes: &mediaBox, count: MemoryLayout<CGRect>.size)
        ctx.beginPDFPage([kCGPDFContextMediaBox: boxData] as CFDictionary)
        ctx.saveGState()
        if let src = page.pageRef {
            ctx.drawPDFPage(src)
        } else {
            let displays = page.displaysAnnotations
            page.displaysAnnotations = false
            ctx.concatenate(page.transform(for: .mediaBox).inverted())
            page.draw(with: .mediaBox, to: ctx)
            page.displaysAnnotations = displays
        }
        ctx.restoreGState()
        ctx.endPDFPage()
        ctx.closePDF()

        let normalized = storage as Data
        guard let provider = CGDataProvider(data: normalized as CFData),
              let cgDoc = CGPDFDocument(provider),
              let cgPage = cgDoc.page(at: 1),
              let refs = locateContentsRefs(in: normalized) else {
            throw WorkspaceError("无法解析页面内容流引用。")
        }
        return (normalized, cgPage, refs)
    }

    private static func patchContentStreams(
        in baseData: Data,
        streams: [Data],
        contentRefs: [PDFObjectRef],
        removing runs: [TextOperatorRun]
    ) throws -> Data {
        let grouped = Dictionary(grouping: runs, by: \.streamIndex)
        var modifiedObjects = [(ref: PDFObjectRef, data: Data)]()

        for (streamIndex, streamRuns) in grouped {
            guard streamIndex < streams.count, streamIndex < contentRefs.count else { continue }
            var patched = streams[streamIndex]
            // Apply replacements in reverse byte order so earlier byte offsets remain exact.
            let sorted = streamRuns.sorted { $0.byteRange.lowerBound > $1.byteRange.lowerBound }
            var lastStart = Int.max
            for run in sorted {
                guard run.byteRange.lowerBound >= 0,
                      run.byteRange.upperBound <= patched.count,
                      run.byteRange.upperBound <= lastStart else { continue }
                lastStart = run.byteRange.lowerBound
                let replacement = silentAdvanceReplacement(for: run)
                patched.replaceSubrange(run.byteRange, with: Data(replacement.utf8))
            }
            modifiedObjects.append((contentRefs[streamIndex], patched))
        }

        guard !modifiedObjects.isEmpty else { return baseData }
        return try appendClassicIncrementalUpdate(to: baseData, updatedStreams: modifiedObjects)
    }

    /// Generates an ISO 32000-1 zero-glyph, zero-secret-bytes replacement that preserves
    /// exact text matrix (`Tm`) and line matrix (`Tlm`) progression for untouched sibling runs.
    private static func silentAdvanceReplacement(for run: TextOperatorRun) -> String {
        let negAdvance = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), -run.advanceThousandths)
        switch run.operatorName {
        case "'":
            return " T* [\(negAdvance)] TJ "
        case "\"":
            let tw = run.wordSpacingPrefix.map { "\($0) Tw " } ?? ""
            let tc = run.charSpacingPrefix.map { "\($0) Tc " } ?? ""
            return " \(tw)\(tc)T* [\(negAdvance)] TJ "
        default:
            if abs(run.advanceThousandths) > 0.01 {
                return " [\(negAdvance)] TJ "
            }
            return " "
        }
    }

    private static func appendClassicIncrementalUpdate(
        to baseData: Data,
        updatedStreams: [(ref: PDFObjectRef, data: Data)]
    ) throws -> Data {
        guard let trailerInfo = parseTrailerInfo(in: baseData) else {
            throw WorkspaceError("无法解析 PDF 交叉引用表。")
        }

        var output = baseData
        if output.last != 0x0A { output.append(0x0A) }

        var newOffsets = [(ref: PDFObjectRef, offset: Int)]()
        var maxObjNum = trailerInfo.size - 1

        for item in updatedStreams {
            let offset = output.count
            newOffsets.append((item.ref, offset))
            maxObjNum = max(maxObjNum, item.ref.number)
            let header = "\(item.ref.number) \(item.ref.generation) obj\n<< /Length \(item.data.count) >>\nstream\n"
            output.append(Data(header.utf8))
            output.append(item.data)
            output.append(Data("\nendstream\nendobj\n".utf8))
        }

        let xrefOffset = output.count
        var xrefText = "xref\n"
        for entry in newOffsets.sorted(by: { $0.ref.number < $1.ref.number }) {
            xrefText += "\(entry.ref.number) 1\n"
            xrefText += String(format: "%010d %05d n \n", entry.offset, entry.ref.generation)
        }
        let newSize = max(trailerInfo.size, maxObjNum + 1)
        xrefText += "trailer\n<< /Size \(newSize) /Root \(trailerInfo.rootRef) /Prev \(trailerInfo.startXRef) >>\n"
        xrefText += "startxref\n\(xrefOffset)\n%%EOF\n"
        output.append(Data(xrefText.utf8))
        return output
    }

    private struct TrailerInfo {
        let startXRef: Int
        let size: Int
        let rootRef: String
    }

    private static func hasClassicXRef(_ data: Data) -> Bool {
        guard let info = parseTrailerInfo(in: data) else { return false }
        let start = info.startXRef
        guard start >= 0, start + 4 <= data.count else { return false }
        return String(decoding: data[start..<(start + 4)], as: UTF8.self) == "xref"
    }

    private static func parseTrailerInfo(in data: Data) -> TrailerInfo? {
        let tailLen = min(data.count, 4096)
        guard let tail = String(data: data[(data.count - tailLen)...], encoding: .isoLatin1) else {
            return nil
        }
        guard let startxrefPattern = try? NSRegularExpression(pattern: #"startxref\s+(\d+)"#),
              let lastStartXRef = startxrefPattern.matches(in: tail, range: NSRange(tail.startIndex..., in: tail)).last,
              let offsetRange = Range(lastStartXRef.range(at: 1), in: tail),
              let startXRef = Int(tail[offsetRange]) else {
            return nil
        }

        // Find the last trailer dictionary before %%EOF.
        guard let sizePattern = try? NSRegularExpression(pattern: #"/Size\s+(\d+)"#),
              let rootPattern = try? NSRegularExpression(pattern: #"/Root\s+(\d+\s+\d+\s+R)"#),
              let sizeMatch = sizePattern.matches(in: tail, range: NSRange(tail.startIndex..., in: tail)).last,
              let rootMatch = rootPattern.matches(in: tail, range: NSRange(tail.startIndex..., in: tail)).last,
              let sizeRange = Range(sizeMatch.range(at: 1), in: tail),
              let rootRange = Range(rootMatch.range(at: 1), in: tail),
              let size = Int(tail[sizeRange]) else {
            return nil
        }
        return TrailerInfo(startXRef: startXRef, size: size, rootRef: String(tail[rootRange]))
    }

    private static func locateContentsRefs(in data: Data) -> [PDFObjectRef]? {
        guard let text = String(data: data, encoding: .isoLatin1),
              let pageMarkerRegex = try? NSRegularExpression(pattern: #"/Type\s*/Page(?![a-zA-Z])"#) else {
            return nil
        }
        let fullRange = NSRange(text.startIndex..., in: text)
        guard let pageMarker = pageMarkerRegex.firstMatch(in: text, range: fullRange),
              let markerRange = Range(pageMarker.range, in: text) else {
            return nil
        }

        // Extract enclosing `obj ... endobj` around `/Type /Page` without scanning binary streams.
        let searchBackStart = text.index(markerRange.lowerBound, offsetBy: -min(4096, text.distance(from: text.startIndex, to: markerRange.lowerBound)))
        let searchForwardEnd = text.index(markerRange.upperBound, offsetBy: min(8192, text.distance(from: markerRange.upperBound, to: text.endIndex)))
        let objStart = text.range(of: "obj", options: .backwards, range: searchBackStart..<markerRange.lowerBound)?.upperBound ?? searchBackStart
        let objEnd = text.range(of: "endobj", range: markerRange.upperBound..<searchForwardEnd)?.lowerBound ?? searchForwardEnd
        let pageBody = String(text[objStart..<objEnd])

        // Case 1: /Contents [ 5 0 R 6 0 R ]
        if let arrRegex = try? NSRegularExpression(pattern: #"(?s)/Contents\s*\[(.*?)\]"#),
           let arrMatch = arrRegex.firstMatch(in: pageBody, range: NSRange(pageBody.startIndex..., in: pageBody)),
           let innerRange = Range(arrMatch.range(at: 1), in: pageBody) {
            let refs = parseIndirectRefs(String(pageBody[innerRange]))
            return refs.isEmpty ? nil : refs
        }

        // Case 2: /Contents 5 0 R (which may be a stream OR an indirect array of stream refs).
        if let singleRegex = try? NSRegularExpression(pattern: #"/Contents\s+(\d+)\s+(\d+)\s+R"#),
           let singleMatch = singleRegex.firstMatch(in: pageBody, range: NSRange(pageBody.startIndex..., in: pageBody)),
           let numRange = Range(singleMatch.range(at: 1), in: pageBody),
           let genRange = Range(singleMatch.range(at: 2), in: pageBody),
           let num = Int(pageBody[numRange]), let gen = Int(pageBody[genRange]) {
            let objHeader = "\(num) \(gen) obj"
            if let headerRange = text.range(of: objHeader) {
                let tailEnd = text.index(headerRange.upperBound, offsetBy: min(2048, text.distance(from: headerRange.upperBound, to: text.endIndex)))
                let slice = String(text[headerRange.upperBound..<tailEnd])
                if let arrObjRegex = try? NSRegularExpression(pattern: #"(?s)^\s*\[(.*?)\]\s*endobj\b"#),
                   let arrObjMatch = arrObjRegex.firstMatch(in: slice, range: NSRange(slice.startIndex..., in: slice)),
                   let innerRange = Range(arrObjMatch.range(at: 1), in: slice) {
                    let refs = parseIndirectRefs(String(slice[innerRange]))
                    if !refs.isEmpty { return refs }
                }
            }
            return [PDFObjectRef(number: num, generation: gen)]
        }
        return nil
    }

    private static func parseIndirectRefs(_ source: String) -> [PDFObjectRef] {
        guard let regex = try? NSRegularExpression(pattern: #"(\d+)\s+(\d+)\s+R"#) else { return [] }
        return regex.matches(in: source, range: NSRange(source.startIndex..., in: source)).compactMap { m in
            guard let nRange = Range(m.range(at: 1), in: source),
                  let gRange = Range(m.range(at: 2), in: source),
                  let n = Int(source[nRange]), let g = Int(source[gRange]) else { return nil }
            return PDFObjectRef(number: n, generation: g)
        }
    }
}
