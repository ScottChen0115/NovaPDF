import PDFKit

/// Quartz reports image placements in unrotated PDF space. Unknown compositing
/// operations deliberately keep the page original, including nested form XObjects.
private final class ImageBoundaries {
    var matrix = CGAffineTransform.identity
    var stack = [CGAffineTransform]()
    var images = [CGRect]()
    var complex = false
    static func scan(_ page: CGPDFPage) -> ImageBoundaries {
        let state = ImageBoundaries()
        guard let table = CGPDFOperatorTableCreate() else { state.complex = true; return state }
        defer { CGPDFOperatorTableRelease(table) }
        CGPDFOperatorTableSetCallback(table, "q") { _, info in
            let s = stateFrom(info); s.stack.append(s.matrix)
        }
        CGPDFOperatorTableSetCallback(table, "Q") { _, info in
            let s = stateFrom(info)
            if let saved = s.stack.popLast() { s.matrix = saved } else { s.complex = true }
        }
        CGPDFOperatorTableSetCallback(table, "cm") { scanner, info in
            let s = stateFrom(info)
            var n = [CGFloat](repeating: 0, count: 6)
            for i in n.indices.reversed() { guard CGPDFScannerPopNumber(scanner, &n[i]) else { s.complex = true; return } }
            s.matrix = CGAffineTransform(a: n[0], b: n[1], c: n[2], d: n[3], tx: n[4], ty: n[5]).concatenating(s.matrix)
        }
        CGPDFOperatorTableSetCallback(table, "Do") { scanner, info in
            let s = stateFrom(info)
            var n: UnsafePointer<CChar>?, stream: CGPDFStreamRef?, type: UnsafePointer<CChar>?
            guard CGPDFScannerPopName(scanner, &n), let n,
                  let object = CGPDFContentStreamGetResource(CGPDFScannerGetContentStream(scanner), "XObject", n),
                  CGPDFObjectGetValue(object, .stream, &stream), let stream,
                  let dictionary = CGPDFStreamGetDictionary(stream),
                  CGPDFDictionaryGetName(dictionary, "Subtype", &type), let type,
                  String(cString: type) == "Image" else { s.complex = true; return }
            s.images.append(CGRect(x: 0, y: 0, width: 1, height: 1).applying(s.matrix))
        }
        for op in ["BI", "EI", "gs", "sh", "scn", "SCN"] {
            CGPDFOperatorTableSetCallback(table, op) { _, info in stateFrom(info).complex = true }
        }
        let stream = CGPDFContentStreamCreateWithPage(page)
        defer { CGPDFContentStreamRelease(stream) }
        let scanner = CGPDFScannerCreate(stream, table, Unmanaged.passUnretained(state).toOpaque())
        defer { CGPDFScannerRelease(scanner) }
        var group: CGPDFDictionaryRef?
        state.complex = page.dictionary.map { CGPDFDictionaryGetDictionary($0, "Group", &group) } ?? true
        if !CGPDFScannerScan(scanner) { state.complex = true }
        return state
    }
}
private func stateFrom(_ info: UnsafeMutableRawPointer?) -> ImageBoundaries {
    Unmanaged<ImageBoundaries>.fromOpaque(info!).takeUnretainedValue()
}

struct ThemeFrame: Sendable {
    let pixels: CGImage?
    let complex: Bool
}

enum PaperThemeRenderer {
    /// Returns true if an annotation should retain its original un-themed appearance
    /// (e.g. colored highlights, stamps, chromatic ink/text) rather than adopting the paper/ink theme.
    static func shouldProtectAnnotation(_ annotation: PDFAnnotation) -> Bool {
        if annotation.novaRole == "mask" { return false }
        if annotation.type == "FreeText" {
            let fg = (annotation.fontColor ?? .black).usingColorSpace(.sRGB) ?? .black
            let chroma = max(fg.redComponent, fg.greenComponent, fg.blueComponent)
                - min(fg.redComponent, fg.greenComponent, fg.blueComponent)
            return chroma > 0.08
        }
        return true
    }

    static func render(_ page: PDFPage, theme: PaperTheme, scale: CGFloat, force: Bool,
                       clipDisplayRect: CGRect? = nil) throws -> ThemeFrame {
        guard theme != .crisp else { return ThemeFrame(pixels: nil, complex: false) }
        let g = try PageGeometryEngine(page)
        let boundaries = page.pageRef.map(ImageBoundaries.scan) ?? ImageBoundaries()
        if page.pageRef == nil { boundaries.complex = true }
        let complex = boundaries.complex || (!boundaries.images.isEmpty && page.numberOfCharacters == 0)
        guard force || !complex else { return ThemeFrame(pixels: nil, complex: true) }

        let targetDisplay = (clipDisplayRect?.intersection(g.displayBounds) ?? g.displayBounds).standardized
        guard !targetDisplay.isEmpty, targetDisplay.width > 0.5, targetDisplay.height > 0.5 else {
            return ThemeFrame(pixels: nil, complex: complex)
        }

        let original: CGImage
        if clipDisplayRect == nil {
            original = try PageRendering.image(page, scale: scale)
        } else {
            original = try renderDisplayRegion(page, geometry: g, region: targetDisplay, scale: scale)
        }

        let w = original.width, h = original.height
        let ctx = try PageRendering.context(width: w, height: h)
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        ctx.draw(original, in: rect)
        guard let buffer = ctx.data else { throw WorkspaceError("无法生成阅读主题。") }
        let bytes = buffer.assumingMemoryBound(to: UInt8.self)
        // A 256-entry LUT maps neutral ink only. Photo regions are restored from
        // the original image below, including grayscale photos on mixed pages.
        let lut: [SIMD3<UInt8>] = (0...255).map { tone in
            func channel(_ shift: Int) -> UInt8 {
                let p = (theme.paper >> shift) & 255, i = (theme.ink >> shift) & 255
                return UInt8(i + (p - i) * tone / 255)
            }
            return SIMD3(channel(16), channel(8), channel(0))
        }
        for y in 0..<h {
            if y & 63 == 0 { try Task.checkCancellation() }
            let rowOffset = y * ctx.bytesPerRow
            for x in 0..<w {
                let i = rowOffset + x * 4
                let r = bytes[i], green = bytes[i + 1], b = bytes[i + 2]
                if max(r, b, green) - min(r, b, green) <= 5 {
                    let c = lut[Int(green)]
                    bytes[i] = c[0]; bytes[i + 1] = c[1]; bytes[i + 2] = c[2]
                }
            }
        }
        var protected = force && complex ? [] : boundaries.images
        protected += page.annotations.filter(shouldProtectAnnotation).map(\.bounds)
        let sx = rect.width / targetDisplay.width
        let sy = rect.height / targetDisplay.height
        let transform = g.toDisplay
            .concatenating(.init(translationX: -targetDisplay.minX, y: -targetDisplay.minY))
            .concatenating(.init(scaleX: sx, y: sy))
        if !protected.isEmpty {
            let clippedRects = protected
                .map { $0.applying(transform).integral.intersection(rect) }
                .filter { !$0.isEmpty }
            if !clippedRects.isEmpty {
                ctx.saveGState()
                ctx.clip(to: clippedRects)
                ctx.draw(original, in: rect)
                ctx.restoreGState()
            }
        }
        return ThemeFrame(pixels: ctx.makeImage(), complex: complex)
    }

    private static func renderDisplayRegion(_ page: PDFPage, geometry: PageGeometryEngine,
                                            region: CGRect, scale: CGFloat) throws -> CGImage {
        let factor = min(
            scale,
            8192 / max(1, max(region.width, region.height)),
            sqrt(16_000_000 / max(1, region.width * region.height))
        )
        let w = max(1, Int(ceil(region.width * factor)))
        let h = max(1, Int(ceil(region.height * factor)))
        let ctx = try PageRendering.context(width: w, height: h)
        ctx.scaleBy(x: CGFloat(w) / region.width, y: CGFloat(h) / region.height)
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(CGRect(origin: .zero, size: region.size))
        ctx.translateBy(x: -region.minX, y: -region.minY)
        let rotated = page.bounds(for: .cropBox).applying(page.transform(for: .cropBox)).standardized
        ctx.translateBy(x: -rotated.minX, y: -rotated.minY)
        page.draw(with: .cropBox, to: ctx)
        guard let img = ctx.makeImage() else { throw WorkspaceError("高倍主题瓦片渲染失败。") }
        return img
    }
}
