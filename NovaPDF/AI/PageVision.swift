import ImageIO
import PDFKit
import UniformTypeIdentifiers

enum PageVision {
    static func jpeg(_ page: PDFPage, crop: CGRect?) throws -> Data {
        let geometry = try PageGeometryEngine(page)
        let size = geometry.displayedSize
        let image = try PageRendering.sanitizedImage(page, scale: 1536 / max(size.width, size.height))
        try Task.checkCancellation()
        let visible: CGImage
        if let crop {
            let pixels = crop.applying(CGAffineTransform(scaleX: CGFloat(image.width), y: CGFloat(image.height))).integral
            guard let slice = image.cropping(to: pixels) else { throw WorkspaceError("视觉裁片无效。") }
            visible = slice
        } else { visible = image }
        let bytes = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw WorkspaceError("无法编码页面图像。")
        }
        CGImageDestinationAddImage(destination, visible, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw WorkspaceError("无法编码页面图像。") }
        return bytes as Data
    }
}
