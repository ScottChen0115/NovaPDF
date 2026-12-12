import AppKit
import PDFKit
import UniformTypeIdentifiers

enum CropScope: String, CaseIterable, Identifiable {
    case current = "当前页"
    case selected = "选中页"
    case odd = "奇数页"
    case even = "偶数页"
    case all = "全部页面"
    var id: Self { self }
}

struct CropInsets: Equatable, Sendable {
    var top: Double = 0
    var bottom: Double = 0
    var left: Double = 0
    var right: Double = 0
}

enum PageRange {
    /// Parses expressions like "1-3, 5, 8-10" into sorted 1-based page index groups.
    static func parseGroups(_ expression: String, limit: Int) throws -> [[Int]] {
        guard limit > 0 else { throw WorkspaceError("文档没有可拆分的页面。") }
        let tokens = expression.split(whereSeparator: { $0 == "," || $0 == "，" || $0 == ";" || $0 == "；" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { throw WorkspaceError("请输入有效的页码范围，例如 1-3, 4-6。") }
        var groups = [[Int]]()
        for token in tokens {
            let parts = token.split(separator: "-", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 1, let n = Int(parts[0]), (1...limit).contains(n) {
                groups.append([n])
            } else if parts.count == 2, let a = Int(parts[0]), let b = Int(parts[1]),
                      (1...limit).contains(a), (1...limit).contains(b), a <= b {
                groups.append(Array(a...b))
            } else {
                throw WorkspaceError("页码范围「\(token)」无效（有效范围 1–\(limit)）。")
            }
        }
        return groups
    }
}

extension PDFController {
    func targetPages(for scope: CropScope) -> [Int] {
        switch scope {
        case .current: [pageNumber]
        case .selected: selectedNumbers
        case .odd: (1...count).filter { $0 % 2 == 1 }
        case .even: (1...count).filter { $0 % 2 == 0 }
        case .all: Array(1...count)
        }
    }

    func applyCrop(_ insets: CropInsets, scope: CropScope) throws {
        try applyCrop(insets, numbers: targetPages(for: scope))
    }
    func applyCrop(_ insets: CropInsets, numbers: [Int]) throws {
        guard document.allowsDocumentAssembly else { throw WorkspaceError("此文档限制页面裁剪。") }
        guard !numbers.isEmpty else { throw WorkspaceError("没有可裁剪的目标页面。") }
        var changes = [(page: PDFPage, before: CGRect, after: CGRect)]()
        for n in numbers {
            let page = try self.page(n)
            let newCrop = try proposedCropBounds(insets, page: page, number: n)
            changes.append((page, page.bounds(for: .cropBox), newCrop))
        }
        edit("裁剪页面", pages: changes.map(\.page)) {
            for item in changes { item.page.setBounds(item.after, for: .cropBox) }
        } revert: {
            for item in changes { item.page.setBounds(item.before, for: .cropBox) }
        }
    }

    func proposedCropBounds(_ insets: CropInsets, page: PDFPage, number: Int) throws -> CGRect {
        let geometry = try PageGeometryEngine(page)
        let display = geometry.displayBounds
        let croppedDisplay = CGRect(
            x: display.minX + CGFloat(insets.left),
            y: display.minY + CGFloat(insets.bottom),
            width: display.width - CGFloat(insets.left + insets.right),
            height: display.height - CGFloat(insets.top + insets.bottom)
        )
        guard croppedDisplay.width >= 36, croppedDisplay.height >= 36 else {
            throw WorkspaceError("第 \(number) 页裁剪后尺寸过小（至少需保留 36×36 点）。")
        }
        let newCrop = croppedDisplay.applying(geometry.toDisplay.inverted()).standardized
            .intersection(page.bounds(for: .mediaBox))
        guard !newCrop.isEmpty else { throw WorkspaceError("第 \(number) 页裁剪框无效。") }
        return newCrop
    }

    func resetCrop(scope: CropScope) throws {
        try resetCrop(numbers: targetPages(for: scope))
    }
    func resetCrop(numbers: [Int]) throws {
        guard document.allowsDocumentAssembly else { throw WorkspaceError("此文档限制页面裁剪。") }
        let changes = try numbers.map { n -> (page: PDFPage, before: CGRect, after: CGRect) in
            let p = try self.page(n)
            return (p, p.bounds(for: .cropBox), p.bounds(for: .mediaBox))
        }
        edit("恢复原始页面边界", pages: changes.map(\.page)) {
            for item in changes { item.page.setBounds(item.after, for: .cropBox) }
        } revert: {
            for item in changes { item.page.setBounds(item.before, for: .cropBox) }
        }
    }

    func outlineSplitGroups() -> [(title: String, pages: [Int])] {
        let starts: [(String, Int)] = outline.compactMap { entry in
            guard let page = entry.page, let n = number(of: page) else { return nil }
            return (entry.title, n)
        }.sorted { $0.1 < $1.1 }
        guard !starts.isEmpty else { return [] }
        var groups = [(String, [Int])]()
        for i in starts.indices {
            let from = starts[i].1
            let to = i + 1 < starts.count ? max(from, starts[i + 1].1 - 1) : count
            if from <= to {
                groups.append((starts[i].0, Array(from...to)))
            }
        }
        return groups
    }

    @discardableResult
    func splitDocument(groups: [(title: String, pages: [Int])], into directory: URL) throws -> [URL] {
        guard document.allowsDocumentAssembly else { throw WorkspaceError("此文档限制页面拆分。") }
        guard !groups.isEmpty else { throw WorkspaceError("没有可拆分的页码分组。") }
        let fm = FileManager.default
        var written = [URL]()
        let baseName = (name as NSString).deletingPathExtension
        let sourceOutline = OutlineSnapshot.capture(document.outlineRoot)
        for (index, group) in groups.enumerated() {
            let outputDoc = PDFDocument()
            var pageMap = [ObjectIdentifier: PDFPage]()
            for n in group.pages {
                let source = try page(n)
                guard let copy = source.copy() as? PDFPage else { throw WorkspaceError("无法复制第 \(n) 页。") }
                outputDoc.insert(copy, at: outputDoc.pageCount)
                pageMap[ObjectIdentifier(source)] = copy
            }
            outputDoc.outlineRoot = sourceOutline.filtered(for: pageMap).buildOutline()
            let safeTitle = group.title.replacingOccurrences(of: "/", with: "-")
                .replacingOccurrences(of: ":", with: "-")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let fileName = String(format: "%@_%02d_%@.pdf", baseName, index + 1, safeTitle.isEmpty ? "部分" : safeTitle)
            let target = directory.appendingPathComponent(fileName)
            let tempDir = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: target, create: true)
            let tempFile = tempDir.appendingPathComponent("split.pdf")
            defer {
                try? fm.removeItem(at: tempFile)
                try? fm.removeItem(at: tempDir)
            }
            guard outputDoc.write(to: tempFile),
                  let verified = PDFDocument(url: tempFile),
                  verified.pageCount == group.pages.count else {
                throw WorkspaceError("无法完整写出拆分文件「\(fileName)」。")
            }
            if fm.fileExists(atPath: target.path) {
                _ = try fm.replaceItemAt(target, withItemAt: tempFile)
            } else {
                try fm.moveItem(at: tempFile, to: target)
            }
            written.append(target)
        }
        return written
    }
}
