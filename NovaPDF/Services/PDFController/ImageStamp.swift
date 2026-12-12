import AppKit
import PDFKit

// PDFKit generates the standard /AP appearance for this newly created stamp
// when writing the document. A reopened PDF can display and transform the stamp
// without loading a NovaPDF-specific annotation class.
private final class GraphicStamp: PDFAnnotation {
    let pixels: CGImage
    init(pixels: CGImage, bounds: CGRect) {
        self.pixels = pixels
        super.init(bounds: bounds, forType: .stamp, withProperties: nil)
        shouldDisplay = true
        shouldPrint = true
        tag("image")
    }
    required init?(coder: NSCoder) {
        guard let data = coder.decodeObject(of: NSData.self, forKey: "NovaStampPNG") as Data?,
            let pixels = NSBitmapImageRep(data: data)?.cgImage
        else { return nil }
        self.pixels = pixels
        super.init(coder: coder)
    }
    override func encode(with coder: NSCoder) {
        super.encode(with: coder)
        let data = NSBitmapImageRep(cgImage: pixels).representation(using: .png, properties: [:])
        coder.encode(data, forKey: "NovaStampPNG")
    }
    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        context.saveGState()
        context.interpolationQuality = .high
        context.draw(pixels, in: bounds)
        context.restoreGState()
    }
}
enum ImageStamp {
    static func make(_ image: CGImage, bounds: CGRect) throws -> PDFAnnotation {
        guard !bounds.isEmpty else { throw WorkspaceError("图片尺寸无效。") }
        return GraphicStamp(pixels: image, bounds: bounds)
    }

    static func makeVector(bounds: CGRect, role: String = "image", payload: VectorStampPayload) throws -> PDFAnnotation {
        guard !bounds.isEmpty else { throw WorkspaceError("印章尺寸无效。") }
        return VectorStampAnnotation(bounds: bounds, role: role, payload: payload)
    }

    @MainActor static func artwork(size: CGSize, draw: () -> Void) throws -> CGImage {
        let scale = min(3, 3600 / max(1, max(size.width, size.height)))
        let ctx = try PageRendering.context(
            width: max(1, Int(ceil(size.width * scale))), height: max(1, Int(ceil(size.height * scale))))
        ctx.scaleBy(x: scale, y: scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        draw()
        NSGraphicsContext.restoreGraphicsState()
        guard let image = ctx.makeImage() else { throw WorkspaceError("无法生成图像。") }
        return image
    }
}
