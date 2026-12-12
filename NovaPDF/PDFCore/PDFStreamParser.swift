import AppKit
import CoreGraphics
import Foundation
import PDFKit

struct PDFColorValue: Equatable, Sendable {
    var red: CGFloat
    var green: CGFloat
    var blue: CGFloat
    var alpha: CGFloat = 1

    static let black = PDFColorValue(red: 0, green: 0, blue: 0, alpha: 1)
    static let white = PDFColorValue(red: 1, green: 1, blue: 1, alpha: 1)

    var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }

    init(red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat = 1) {
        self.red = min(1, max(0, red))
        self.green = min(1, max(0, green))
        self.blue = min(1, max(0, blue))
        self.alpha = min(1, max(0, alpha))
    }

    init(_ color: NSColor) {
        let srgb = color.usingColorSpace(.sRGB) ?? color
        self.red = srgb.redComponent
        self.green = srgb.greenComponent
        self.blue = srgb.blueComponent
        self.alpha = srgb.alphaComponent
    }
}

struct TextOperatorRun: Sendable {
    let streamIndex: Int
    let byteRange: Range<Int>
    let operatorName: String
    let bounds: CGRect
    let baselineOrigin: CGPoint
    let advanceThousandths: CGFloat
    let fontResourceName: String
    let baseFontName: String?
    let fontSize: CGFloat
    let fillColor: PDFColorValue
    let textAngle: CGFloat
    let rawLiteralText: String?
    let isCIDFont: Bool
    let leading: CGFloat
    let wordSpacingPrefix: String?
    let charSpacingPrefix: String?
}

struct ImageXObjectPlacement: Sendable {
    let name: String
    let bounds: CGRect
    let streamIndex: Int
    let byteRange: Range<Int>
}

struct PageContentAnalysis: Sendable {
    let streams: [Data]
    let textRuns: [TextOperatorRun]
    let images: [ImageXObjectPlacement]
    let hasFormXObjects: Bool
    let hasInlineImages: Bool
    let hasTransparencyGroup: Bool

    var hasTextOperators: Bool { !textRuns.isEmpty }

    func textRuns(intersecting rect: CGRect, tolerance: CGFloat = 1.5) -> [TextOperatorRun] {
        let target = rect.insetBy(dx: -tolerance, dy: -max(tolerance, 2.0))
        return textRuns.filter { run in
            let center = CGPoint(x: run.bounds.midX, y: run.bounds.midY)
            if target.contains(center) { return true }
            let hit = run.bounds.intersection(target)
            guard !hit.isEmpty else { return false }
            let minH = min(run.bounds.height, rect.height)
            let minW = min(run.bounds.width, rect.width)
            return hit.height >= max(1.0, minH * 0.25) && hit.width >= max(1.0, minW * 0.15)
        }
    }

    func dominantStyle(in rect: CGRect) -> (baseFontName: String?, fontSize: CGFloat, color: PDFColorValue, baselineOrigin: CGPoint)? {
        let hits = textRuns(intersecting: rect, tolerance: 2.0)
        guard !hits.isEmpty else { return nil }
        let best = hits.max { a, b in
            let ia = a.bounds.intersection(rect)
            let ib = b.bounds.intersection(rect)
            let areaA = ia.isEmpty ? 0 : ia.width * ia.height
            let areaB = ib.isEmpty ? 0 : ib.width * ib.height
            return areaA < areaB
        } ?? hits[0]
        return (best.baseFontName, best.fontSize, best.fillColor, best.baselineOrigin)
    }
}

private struct PDFFontMetricsInfo {
    struct CIDWidthRange {
        let start: Int
        let end: Int
        let width: CGFloat
    }
    let baseFontName: String?
    let isCID: Bool
    let firstChar: Int
    let widths: [CGFloat]
    let cidWidths: [Int: CGFloat]
    let cidRanges: [CIDWidthRange]
    let defaultWidth: CGFloat

    func advanceThousandths(for bytes: [UInt8]) -> CGFloat {
        guard !bytes.isEmpty else { return 0 }
        if isCID {
            // Type0 / Identity-H encodes 2-byte big-endian CIDs per glyph.
            var total: CGFloat = 0
            var i = 0
            while i < bytes.count {
                let hi = Int(bytes[i])
                let lo = (i + 1 < bytes.count) ? Int(bytes[i + 1]) : 0
                let cid = (hi << 8) | lo
                if let exact = cidWidths[cid] {
                    total += exact
                } else if let range = cidRanges.first(where: { cid >= $0.start && cid <= $0.end }) {
                    total += range.width
                } else {
                    total += defaultWidth
                }
                i += 2
            }
            return total
        }
        var total: CGFloat = 0
        for b in bytes {
            let idx = Int(b) - firstChar
            if idx >= 0, idx < widths.count {
                total += widths[idx]
            } else {
                total += defaultWidth
            }
        }
        return total
    }
}

enum PDFStreamParser {
    static func analyze(_ page: PDFPage) -> PageContentAnalysis {
        guard let cgPage = page.pageRef else {
            return PageContentAnalysis(streams: [], textRuns: [], images: [],
                                       hasFormXObjects: false, hasInlineImages: false, hasTransparencyGroup: false)
        }
        return analyze(cgPage)
    }

    static func analyze(_ cgPage: CGPDFPage) -> PageContentAnalysis {
        let streams = extractDecodedStreams(from: cgPage)
        let fonts = extractFonts(from: cgPage)
        let xobjectSubtypes = extractXObjectSubtypes(from: cgPage)
        var hasTransparencyGroup = false
        if let dict = cgPage.dictionary {
            var group: CGPDFDictionaryRef?
            hasTransparencyGroup = CGPDFDictionaryGetDictionary(dict, "Group", &group)
        }

        var state = GraphicsAndTextState()
        var textRuns = [TextOperatorRun]()
        var images = [ImageXObjectPlacement]()
        var hasFormXObjects = false
        var hasInlineImages = false

        for (streamIndex, data) in streams.enumerated() {
            let parser = StreamTokenizer(data: data)
            var operands = [PDFToken]()

            while let token = parser.nextToken() {
                switch token.kind {
                case .inlineImage:
                    hasInlineImages = true
                    operands.removeAll(keepingCapacity: true)
                case .operatorWord(let op):
                    let startOffset = operands.first?.range.lowerBound ?? token.range.lowerBound
                    let statementRange = startOffset..<token.range.upperBound
                    processOperator(
                        op,
                        operands: operands,
                        statementRange: statementRange,
                        streamIndex: streamIndex,
                        fonts: fonts,
                        xobjectSubtypes: xobjectSubtypes,
                        state: &state,
                        textRuns: &textRuns,
                        images: &images,
                        hasFormXObjects: &hasFormXObjects
                    )
                    operands.removeAll(keepingCapacity: true)
                default:
                    operands.append(token)
                }
            }
        }

        return PageContentAnalysis(
            streams: streams,
            textRuns: textRuns,
            images: images,
            hasFormXObjects: hasFormXObjects,
            hasInlineImages: hasInlineImages,
            hasTransparencyGroup: hasTransparencyGroup
        )
    }

    static func extractDecodedStreams(from cgPage: CGPDFPage) -> [Data] {
        guard let dict = cgPage.dictionary else { return [] }
        var single: CGPDFStreamRef?
        if CGPDFDictionaryGetStream(dict, "Contents", &single), let single {
            var format: CGPDFDataFormat = .raw
            if let data = CGPDFStreamCopyData(single, &format) as Data? {
                return [data]
            }
            return []
        }
        var array: CGPDFArrayRef?
        if CGPDFDictionaryGetArray(dict, "Contents", &array), let array {
            let count = CGPDFArrayGetCount(array)
            var result = [Data]()
            result.reserveCapacity(count)
            for i in 0..<count {
                var stream: CGPDFStreamRef?
                if CGPDFArrayGetStream(array, i, &stream), let stream {
                    var format: CGPDFDataFormat = .raw
                    if let data = CGPDFStreamCopyData(stream, &format) as Data? {
                        result.append(data)
                    } else {
                        result.append(Data())
                    }
                }
            }
            return result
        }
        return []
    }

    private static func extractFonts(from cgPage: CGPDFPage) -> [String: PDFFontMetricsInfo] {
        guard let pageDict = cgPage.dictionary else { return [:] }
        var resources: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(pageDict, "Resources", &resources), let resources else { return [:] }
        var fontDict: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(resources, "Font", &fontDict), let fontDict else { return [:] }

        final class Collector {
            var map = [String: PDFFontMetricsInfo]()
        }
        let collector = Collector()
        CGPDFDictionaryApplyFunction(fontDict, { key, object, info in
            guard let info else { return }
            let target = Unmanaged<Collector>.fromOpaque(info).takeUnretainedValue()
            let resourceName = String(cString: key)
            var dict: CGPDFDictionaryRef?
            guard CGPDFObjectGetValue(object, .dictionary, &dict), let dict else { return }
            var baseFontPtr: UnsafePointer<CChar>?
            let baseFont = CGPDFDictionaryGetName(dict, "BaseFont", &baseFontPtr) && baseFontPtr != nil
                ? String(cString: baseFontPtr!) : nil
            var subtypePtr: UnsafePointer<CChar>?
            let subtype = CGPDFDictionaryGetName(dict, "Subtype", &subtypePtr) && subtypePtr != nil
                ? String(cString: subtypePtr!) : ""
            let isCID = subtype == "Type0"

            var firstChar: CGPDFInteger = 0
            _ = CGPDFDictionaryGetInteger(dict, "FirstChar", &firstChar)
            var widths = [CGFloat]()
            var widthArray: CGPDFArrayRef?
            if CGPDFDictionaryGetArray(dict, "Widths", &widthArray), let widthArray {
                let count = CGPDFArrayGetCount(widthArray)
                widths.reserveCapacity(count)
                for i in 0..<count {
                    var w: CGPDFReal = 550
                    if CGPDFArrayGetNumber(widthArray, i, &w) {
                        widths.append(CGFloat(w))
                    } else {
                        widths.append(550)
                    }
                }
            }

            var defaultWidth: CGFloat = isCID ? 1000 : 550
            var cidWidths = [Int: CGFloat]()
            var cidRanges = [PDFFontMetricsInfo.CIDWidthRange]()
            if isCID {
                var descendants: CGPDFArrayRef?
                if CGPDFDictionaryGetArray(dict, "DescendantFonts", &descendants), let descendants,
                   CGPDFArrayGetCount(descendants) > 0 {
                    var cidDict: CGPDFDictionaryRef?
                    if CGPDFArrayGetDictionary(descendants, 0, &cidDict), let cidDict {
                        var dw: CGPDFReal = 1000
                        if CGPDFDictionaryGetNumber(cidDict, "DW", &dw), dw > 0 {
                            defaultWidth = CGFloat(dw)
                        }
                        var wArray: CGPDFArrayRef?
                        if CGPDFDictionaryGetArray(cidDict, "W", &wArray), let wArray {
                            let wCount = CGPDFArrayGetCount(wArray)
                            var idx = 0
                            while idx < wCount {
                                var cFirst: CGPDFInteger = 0
                                guard CGPDFArrayGetInteger(wArray, idx, &cFirst) else {
                                    idx += 1
                                    continue
                                }
                                idx += 1
                                guard idx < wCount else { break }
                                var subArray: CGPDFArrayRef?
                                if CGPDFArrayGetArray(wArray, idx, &subArray), let subArray {
                                    let subCount = CGPDFArrayGetCount(subArray)
                                    for k in 0..<subCount {
                                        var w: CGPDFReal = 0
                                        if CGPDFArrayGetNumber(subArray, k, &w) {
                                            cidWidths[Int(cFirst) + k] = CGFloat(w)
                                        }
                                    }
                                    idx += 1
                                } else {
                                    var cLast: CGPDFInteger = 0
                                    var w: CGPDFReal = 0
                                    if idx + 1 < wCount,
                                       CGPDFArrayGetInteger(wArray, idx, &cLast),
                                       CGPDFArrayGetNumber(wArray, idx + 1, &w) {
                                        cidRanges.append(.init(start: Int(cFirst), end: Int(cLast), width: CGFloat(w)))
                                        idx += 2
                                    } else {
                                        idx += 1
                                    }
                                }
                            }
                        }
                    }
                }
            } else if !widths.isEmpty {
                let nonZero = widths.filter { $0 > 0 }
                if !nonZero.isEmpty {
                    defaultWidth = nonZero.reduce(0, +) / CGFloat(nonZero.count)
                }
            }
            target.map[resourceName] = PDFFontMetricsInfo(
                baseFontName: baseFont,
                isCID: isCID,
                firstChar: Int(firstChar),
                widths: widths,
                cidWidths: cidWidths,
                cidRanges: cidRanges,
                defaultWidth: defaultWidth
            )
        }, Unmanaged.passUnretained(collector).toOpaque())
        return collector.map
    }

    private static func extractXObjectSubtypes(from cgPage: CGPDFPage) -> [String: String] {
        guard let pageDict = cgPage.dictionary else { return [:] }
        var resources: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(pageDict, "Resources", &resources), let resources else { return [:] }
        var xobjDict: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(resources, "XObject", &xobjDict), let xobjDict else { return [:] }

        final class Collector {
            var map = [String: String]()
        }
        let collector = Collector()
        CGPDFDictionaryApplyFunction(xobjDict, { key, object, info in
            guard let info else { return }
            let target = Unmanaged<Collector>.fromOpaque(info).takeUnretainedValue()
            let name = String(cString: key)
            var stream: CGPDFStreamRef?
            guard CGPDFObjectGetValue(object, .stream, &stream), let stream,
                  let dict = CGPDFStreamGetDictionary(stream) else { return }
            var subtypePtr: UnsafePointer<CChar>?
            if CGPDFDictionaryGetName(dict, "Subtype", &subtypePtr), let subtypePtr {
                target.map[name] = String(cString: subtypePtr)
            }
        }, Unmanaged.passUnretained(collector).toOpaque())
        return collector.map
    }

    private struct GraphicsState {
        var ctm: CGAffineTransform = .identity
        var fillColor: PDFColorValue = .black
        var fontResourceName: String = ""
        var fontSize: CGFloat = 12
        var charSpace: CGFloat = 0
        var wordSpace: CGFloat = 0
        var horizontalScale: CGFloat = 1
        var leading: CGFloat = 0
        var rise: CGFloat = 0
    }

    private struct GraphicsAndTextState {
        var current = GraphicsState()
        var stack = [GraphicsState]()
        var textMatrix: CGAffineTransform = .identity
        var textLineMatrix: CGAffineTransform = .identity
    }

    private static func processOperator(
        _ op: String,
        operands: [PDFToken],
        statementRange: Range<Int>,
        streamIndex: Int,
        fonts: [String: PDFFontMetricsInfo],
        xobjectSubtypes: [String: String],
        state: inout GraphicsAndTextState,
        textRuns: inout [TextOperatorRun],
        images: inout [ImageXObjectPlacement],
        hasFormXObjects: inout Bool
    ) {
        switch op {
        case "q":
            state.stack.append(state.current)
        case "Q":
            if let popped = state.stack.popLast() { state.current = popped }
        case "cm":
            if operands.count >= 6,
               let a = operands[operands.count - 6].number,
               let b = operands[operands.count - 5].number,
               let c = operands[operands.count - 4].number,
               let d = operands[operands.count - 3].number,
               let e = operands[operands.count - 2].number,
               let f = operands[operands.count - 1].number {
                let m = CGAffineTransform(a: a, b: b, c: c, d: d, tx: e, ty: f)
                state.current.ctm = m.concatenating(state.current.ctm)
            }
        case "g":
            if let gray = operands.last?.number {
                state.current.fillColor = PDFColorValue(red: gray, green: gray, blue: gray)
            }
        case "rg":
            if operands.count >= 3,
               let r = operands[operands.count - 3].number,
               let g = operands[operands.count - 2].number,
               let b = operands[operands.count - 1].number {
                state.current.fillColor = PDFColorValue(red: r, green: g, blue: b)
            }
        case "k":
            if operands.count >= 4,
               let c = operands[operands.count - 4].number,
               let m = operands[operands.count - 3].number,
               let y = operands[operands.count - 2].number,
               let k = operands[operands.count - 1].number {
                let r = (1 - c) * (1 - k)
                let g = (1 - m) * (1 - k)
                let b = (1 - y) * (1 - k)
                state.current.fillColor = PDFColorValue(red: r, green: g, blue: b)
            }
        case "sc", "scn":
            let nums = operands.compactMap(\.number)
            if nums.count == 1 {
                state.current.fillColor = PDFColorValue(red: nums[0], green: nums[0], blue: nums[0])
            } else if nums.count == 3 {
                state.current.fillColor = PDFColorValue(red: nums[0], green: nums[1], blue: nums[2])
            } else if nums.count == 4 {
                let r = (1 - nums[0]) * (1 - nums[3])
                let g = (1 - nums[1]) * (1 - nums[3])
                let b = (1 - nums[2]) * (1 - nums[3])
                state.current.fillColor = PDFColorValue(red: r, green: g, blue: b)
            }
        case "BT":
            state.textMatrix = .identity
            state.textLineMatrix = .identity
        case "ET":
            break
        case "Tf":
            if operands.count >= 2,
               let name = operands[operands.count - 2].name,
               let size = operands[operands.count - 1].number {
                state.current.fontResourceName = name
                state.current.fontSize = size
            }
        case "Tc":
            if let v = operands.last?.number { state.current.charSpace = v }
        case "Tw":
            if let v = operands.last?.number { state.current.wordSpace = v }
        case "Tz":
            if let v = operands.last?.number, v != 0 { state.current.horizontalScale = v / 100.0 }
        case "TL":
            if let v = operands.last?.number { state.current.leading = v }
        case "Ts":
            if let v = operands.last?.number { state.current.rise = v }
        case "Td":
            if operands.count >= 2,
               let tx = operands[operands.count - 2].number,
               let ty = operands[operands.count - 1].number {
                let t = CGAffineTransform(translationX: tx, y: ty)
                state.textLineMatrix = t.concatenating(state.textLineMatrix)
                state.textMatrix = state.textLineMatrix
            }
        case "TD":
            if operands.count >= 2,
               let tx = operands[operands.count - 2].number,
               let ty = operands[operands.count - 1].number {
                state.current.leading = -ty
                let t = CGAffineTransform(translationX: tx, y: ty)
                state.textLineMatrix = t.concatenating(state.textLineMatrix)
                state.textMatrix = state.textLineMatrix
            }
        case "T*":
            let t = CGAffineTransform(translationX: 0, y: -state.current.leading)
            state.textLineMatrix = t.concatenating(state.textLineMatrix)
            state.textMatrix = state.textLineMatrix
        case "Tm":
            if operands.count >= 6,
               let a = operands[operands.count - 6].number,
               let b = operands[operands.count - 5].number,
               let c = operands[operands.count - 4].number,
               let d = operands[operands.count - 3].number,
               let e = operands[operands.count - 2].number,
               let f = operands[operands.count - 1].number {
                let m = CGAffineTransform(a: a, b: b, c: c, d: d, tx: e, ty: f)
                state.textMatrix = m
                state.textLineMatrix = m
            }
        case "Tj", "TJ", "'", "\"":
            var wordPrefix: String?
            var charPrefix: String?
            if op == "'" {
                let t = CGAffineTransform(translationX: 0, y: -state.current.leading)
                state.textLineMatrix = t.concatenating(state.textLineMatrix)
                state.textMatrix = state.textLineMatrix
            } else if op == "\"", operands.count >= 3 {
                if let aw = operands[operands.count - 3].number {
                    state.current.wordSpace = aw
                    wordPrefix = String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), aw)
                }
                if let ac = operands[operands.count - 2].number {
                    state.current.charSpace = ac
                    charPrefix = String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), ac)
                }
                let t = CGAffineTransform(translationX: 0, y: -state.current.leading)
                state.textLineMatrix = t.concatenating(state.textLineMatrix)
                state.textMatrix = state.textLineMatrix
            }
            let fontInfo = fonts[state.current.fontResourceName]
            let isCID = fontInfo?.isCID ?? false
            let (advanceThousandths, literalText) = measureTextOperands(
                op: op,
                operands: operands,
                fontInfo: fontInfo,
                state: state.current
            )
            let tfs = abs(state.current.fontSize) > 0.01 ? state.current.fontSize : 12
            let th = state.current.horizontalScale
            let trm = CGAffineTransform(a: tfs * th, b: 0, c: 0, d: tfs, tx: 0, ty: state.current.rise)
                .concatenating(state.textMatrix)
                .concatenating(state.current.ctm)
            let widthEm = advanceThousandths / 1000.0
            let p0 = CGPoint(x: 0, y: -0.25).applying(trm)
            let p1 = CGPoint(x: max(0.05, widthEm), y: -0.25).applying(trm)
            let p2 = CGPoint(x: 0, y: 0.92).applying(trm)
            let p3 = CGPoint(x: max(0.05, widthEm), y: 0.92).applying(trm)
            let xs = [p0.x, p1.x, p2.x, p3.x]
            let ys = [p0.y, p1.y, p2.y, p3.y]
            let bounds = CGRect(
                x: xs.min() ?? 0,
                y: ys.min() ?? 0,
                width: max(0.5, (xs.max() ?? 0) - (xs.min() ?? 0)),
                height: max(0.5, (ys.max() ?? 0) - (ys.min() ?? 0))
            )
            let baselineOrigin = CGPoint.zero.applying(trm)
            let effectiveFontSize = max(1, hypot(trm.c, trm.d))
            let angle = atan2(trm.b, trm.a)
            textRuns.append(TextOperatorRun(
                streamIndex: streamIndex,
                byteRange: statementRange,
                operatorName: op,
                bounds: bounds,
                baselineOrigin: baselineOrigin,
                advanceThousandths: advanceThousandths,
                fontResourceName: state.current.fontResourceName,
                baseFontName: fontInfo?.baseFontName,
                fontSize: effectiveFontSize,
                fillColor: state.current.fillColor,
                textAngle: angle,
                rawLiteralText: literalText,
                isCIDFont: isCID,
                leading: state.current.leading,
                wordSpacingPrefix: wordPrefix,
                charSpacingPrefix: charPrefix
            ))
            let dx = (advanceThousandths / 1000.0) * tfs * th
            state.textMatrix = CGAffineTransform(translationX: dx, y: 0).concatenating(state.textMatrix)
        case "Do":
            if let name = operands.last?.name {
                let subtype = xobjectSubtypes[name]
                if subtype == "Image" {
                    let rect = CGRect(x: 0, y: 0, width: 1, height: 1).applying(state.current.ctm).standardized
                    images.append(ImageXObjectPlacement(name: name, bounds: rect,
                                                        streamIndex: streamIndex, byteRange: statementRange))
                } else if subtype == "Form" {
                    hasFormXObjects = true
                }
            }
        default:
            break
        }
    }

    private static func measureTextOperands(
        op: String,
        operands: [PDFToken],
        fontInfo: PDFFontMetricsInfo?,
        state: GraphicsState
    ) -> (CGFloat, String?) {
        let isCID = fontInfo?.isCID ?? false
        let tfs = max(0.01, abs(state.fontSize))
        func measureBytes(_ bytes: [UInt8]) -> (CGFloat, String?) {
            let base: CGFloat
            if let fontInfo {
                base = fontInfo.advanceThousandths(for: bytes)
            } else {
                base = CGFloat(bytes.count) * 550
            }
            let glyphCount = isCID ? max(1, (bytes.count + 1) / 2) : bytes.count
            let spaceCount = isCID ? 0 : bytes.filter { $0 == 0x20 }.count
            let extra = (CGFloat(glyphCount) * state.charSpace + CGFloat(spaceCount) * state.wordSpace) * 1000.0 / tfs
            let ascii: String? = (!isCID && !bytes.isEmpty && bytes.allSatisfy { $0 >= 0x20 && $0 <= 0x7E })
                ? String(bytes: bytes, encoding: .ascii) : nil
            return (base + extra, ascii)
        }

        if op == "TJ", let array = operands.last?.arrayElements {
            var total: CGFloat = 0
            var asciiParts = [String]()
            var allASCII = true
            for element in array {
                switch element {
                case .string(let bytes):
                    let (w, text) = measureBytes(bytes)
                    total += w
                    if let text { asciiParts.append(text) } else { allASCII = false }
                case .number(let adjust):
                    total -= adjust
                    if adjust <= -180, allASCII, !asciiParts.isEmpty { asciiParts.append(" ") }
                default:
                    break
                }
            }
            return (total, allASCII && !asciiParts.isEmpty ? asciiParts.joined() : nil)
        }
        if let bytes = operands.last?.stringBytes {
            return measureBytes(bytes)
        }
        return (0, nil)
    }
}

// MARK: - ISO 32000-1 Content Stream Tokenizer

private struct PDFToken {
    enum Element {
        case string([UInt8])
        case number(CGFloat)
        case name(String)
        case other
    }
    enum Kind {
        case number(CGFloat)
        case name(String)
        case string([UInt8])
        case array([Element])
        case dictionary
        case operatorWord(String)
        case inlineImage
    }
    let kind: Kind
    let range: Range<Int>

    var number: CGFloat? { if case .number(let n) = kind { return n }; return nil }
    var name: String? { if case .name(let s) = kind { return s }; return nil }
    var stringBytes: [UInt8]? { if case .string(let b) = kind { return b }; return nil }
    var arrayElements: [Element]? { if case .array(let a) = kind { return a }; return nil }
}

private final class StreamTokenizer {
    private let bytes: [UInt8]
    private var cursor: Int = 0

    init(data: Data) {
        self.bytes = Array(data)
    }

    func nextToken() -> PDFToken? {
        skipWhitespaceAndComments()
        guard cursor < bytes.count else { return nil }
        let start = cursor
        let ch = bytes[cursor]

        if ch == 0x28 { // '(' literal string
            let decoded = readLiteralString()
            return PDFToken(kind: .string(decoded), range: start..<cursor)
        }
        if ch == 0x3C { // '<' hex string or '<<' dict
            if cursor + 1 < bytes.count, bytes[cursor + 1] == 0x3C {
                skipDictionary()
                return PDFToken(kind: .dictionary, range: start..<cursor)
            }
            let decoded = readHexString()
            return PDFToken(kind: .string(decoded), range: start..<cursor)
        }
        if ch == 0x5B { // '[' array
            let elements = readArray()
            return PDFToken(kind: .array(elements), range: start..<cursor)
        }
        if ch == 0x2F { // '/' name
            let name = readName()
            return PDFToken(kind: .name(name), range: start..<cursor)
        }
        if isDelimiter(ch) {
            cursor += 1
            return nextToken()
        }

        let word = readRegularWord()
        if word == "BI" {
            skipInlineImageBody()
            return PDFToken(kind: .inlineImage, range: start..<cursor)
        }
        if let value = parsePDFNumber(word) {
            return PDFToken(kind: .number(value), range: start..<cursor)
        }
        return PDFToken(kind: .operatorWord(word), range: start..<cursor)
    }

    private func skipWhitespaceAndComments() {
        while cursor < bytes.count {
            let b = bytes[cursor]
            if isWhitespace(b) {
                cursor += 1
            } else if b == 0x25 { // '%'
                while cursor < bytes.count && bytes[cursor] != 0x0A && bytes[cursor] != 0x0D {
                    cursor += 1
                }
            } else {
                break
            }
        }
    }

    private func readLiteralString() -> [UInt8] {
        cursor += 1 // skip '('
        var depth = 1
        var out = [UInt8]()
        while cursor < bytes.count && depth > 0 {
            let b = bytes[cursor]
            cursor += 1
            if b == 0x5C { // '\'
                guard cursor < bytes.count else { break }
                let esc = bytes[cursor]
                cursor += 1
                switch esc {
                case 0x6E: out.append(0x0A) // \n
                case 0x72: out.append(0x0D) // \r
                case 0x74: out.append(0x09) // \t
                case 0x62: out.append(0x08) // \b
                case 0x66: out.append(0x0C) // \f
                case 0x28, 0x29, 0x5C: out.append(esc)
                case 0x0D:
                    if cursor < bytes.count && bytes[cursor] == 0x0A { cursor += 1 }
                case 0x0A:
                    break
                case 0x30...0x37:
                    var val = Int(esc - 0x30)
                    for _ in 0..<2 {
                        if cursor < bytes.count, bytes[cursor] >= 0x30, bytes[cursor] <= 0x37 {
                            val = val * 8 + Int(bytes[cursor] - 0x30)
                            cursor += 1
                        } else {
                            break
                        }
                    }
                    out.append(UInt8(val & 0xFF))
                default:
                    out.append(esc)
                }
            } else if b == 0x28 {
                depth += 1
                out.append(b)
            } else if b == 0x29 {
                depth -= 1
                if depth > 0 { out.append(b) }
            } else {
                out.append(b)
            }
        }
        return out
    }

    private func readHexString() -> [UInt8] {
        cursor += 1 // skip '<'
        var nibbles = [UInt8]()
        while cursor < bytes.count {
            let b = bytes[cursor]
            cursor += 1
            if b == 0x3E { break } // '>'
            if let v = hexValue(b) { nibbles.append(v) }
        }
        var out = [UInt8]()
        out.reserveCapacity((nibbles.count + 1) / 2)
        var i = 0
        while i < nibbles.count {
            let hi = nibbles[i]
            let lo = (i + 1 < nibbles.count) ? nibbles[i + 1] : 0
            out.append((hi << 4) | lo)
            i += 2
        }
        return out
    }

    private func readArray() -> [PDFToken.Element] {
        cursor += 1 // skip '['
        var elements = [PDFToken.Element]()
        while cursor < bytes.count {
            skipWhitespaceAndComments()
            guard cursor < bytes.count else { break }
            let ch = bytes[cursor]
            if ch == 0x5D { // ']'
                cursor += 1
                break
            }
            if ch == 0x28 {
                elements.append(.string(readLiteralString()))
            } else if ch == 0x3C {
                if cursor + 1 < bytes.count && bytes[cursor + 1] == 0x3C {
                    skipDictionary()
                    elements.append(.other)
                } else {
                    elements.append(.string(readHexString()))
                }
            } else if ch == 0x5B {
                _ = readArray()
                elements.append(.other)
            } else if ch == 0x2F {
                elements.append(.name(readName()))
            } else if isDelimiter(ch) {
                cursor += 1
            } else {
                let word = readRegularWord()
                if let n = parsePDFNumber(word) {
                    elements.append(.number(n))
                } else {
                    elements.append(.other)
                }
            }
        }
        return elements
    }

    private func skipDictionary() {
        cursor += 2 // skip '<<'
        var depth = 1
        while cursor < bytes.count && depth > 0 {
            skipWhitespaceAndComments()
            guard cursor < bytes.count else { break }
            let ch = bytes[cursor]
            if ch == 0x28 {
                _ = readLiteralString()
            } else if ch == 0x3C && cursor + 1 < bytes.count && bytes[cursor + 1] == 0x3C {
                depth += 1
                cursor += 2
            } else if ch == 0x3E && cursor + 1 < bytes.count && bytes[cursor + 1] == 0x3E {
                depth -= 1
                cursor += 2
            } else {
                cursor += 1
            }
        }
    }

    private func readName() -> String {
        cursor += 1 // skip '/'
        var out = [UInt8]()
        while cursor < bytes.count {
            let b = bytes[cursor]
            if isWhitespace(b) || isDelimiter(b) { break }
            if b == 0x23, cursor + 2 < bytes.count,
               let hi = hexValue(bytes[cursor + 1]), let lo = hexValue(bytes[cursor + 2]) {
                out.append((hi << 4) | lo)
                cursor += 3
            } else {
                out.append(b)
                cursor += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private func readRegularWord() -> String {
        let start = cursor
        while cursor < bytes.count {
            let b = bytes[cursor]
            if isWhitespace(b) || isDelimiter(b) { break }
            cursor += 1
        }
        return String(decoding: bytes[start..<cursor], as: UTF8.self)
    }

    private func skipInlineImageBody() {
        // Advance past BI dictionary until 'ID' followed by a single whitespace byte.
        while cursor < bytes.count {
            skipWhitespaceAndComments()
            guard cursor < bytes.count else { return }
            let ch = bytes[cursor]
            if ch == 0x28 { _ = readLiteralString(); continue }
            if ch == 0x2F { _ = readName(); continue }
            if ch == 0x5B { _ = readArray(); continue }
            let word = readRegularWord()
            if word == "ID" {
                if cursor < bytes.count && isWhitespace(bytes[cursor]) { cursor += 1 }
                break
            }
            if word.isEmpty { cursor += 1 }
        }
        // Scan binary image payload for whitespace + "EI" + (whitespace/delimiter/EOF).
        while cursor + 2 < bytes.count {
            if isWhitespace(bytes[cursor]) && bytes[cursor + 1] == 0x45 && bytes[cursor + 2] == 0x49 {
                let after = cursor + 3
                if after >= bytes.count || isWhitespace(bytes[after]) || isDelimiter(bytes[after]) {
                    cursor = after
                    return
                }
            }
            cursor += 1
        }
        cursor = bytes.count
    }

    private func isWhitespace(_ b: UInt8) -> Bool {
        b == 0x00 || b == 0x09 || b == 0x0A || b == 0x0C || b == 0x0D || b == 0x20
    }

    private func isDelimiter(_ b: UInt8) -> Bool {
        b == 0x28 || b == 0x29 || b == 0x3C || b == 0x3E || b == 0x5B || b == 0x5D
            || b == 0x7B || b == 0x7D || b == 0x2F || b == 0x25
    }

    private func hexValue(_ b: UInt8) -> UInt8? {
        switch b {
        case 0x30...0x39: return b - 0x30
        case 0x41...0x46: return b - 0x41 + 10
        case 0x61...0x66: return b - 0x61 + 10
        default: return nil
        }
    }

    private func parsePDFNumber(_ word: String) -> CGFloat? {
        guard !word.isEmpty else { return nil }
        let first = word.utf8.first!
        guard (first >= 0x30 && first <= 0x39) || first == 0x2B || first == 0x2D || first == 0x2E else {
            return nil
        }
        guard let d = Double(word), d.isFinite else { return nil }
        return CGFloat(d)
    }
}
