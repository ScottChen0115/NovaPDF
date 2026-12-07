import PDFKit
import SwiftUI

struct BatchOCREngine {
    private let worker = PageWorker()

    @MainActor func run(
        numbers: [Int], scansOnly: Bool,
        source: (Int) throws -> PageSource,
        progress: (Int, Int) -> Void
    ) async throws -> [(Int, [OCRLine])] {
        var batches = [(Int, [OCRLine])]()
        for (index, number) in numbers.enumerated() {
            try Task.checkCancellation()
            let lines = try await worker.recognize(source(number), onlyScans: scansOnly)
            try Task.checkCancellation()
            if !lines.isEmpty { batches.append((number, lines)) }
            progress(index + 1, numbers.count)
        }
        return batches
    }
}

extension PDFController {
    func startBatchOCR(_ numbers: [Int], then: ((Int) -> Void)? = nil) {
        guard ocrTask == nil, !sessionClosed else { return }
        attempt {
            guard !isLocked, document.allowsCopying, document.allowsDocumentAssembly, !numbers.isEmpty,
                  numbers.allSatisfy({ $0 > 0 && $0 <= count }) else {
                throw WorkspaceError("请选择有效页码，并确认文档允许 OCR 与编辑。")
            }
            var eligible = [Int]()
            var skippedInteractive = 0
            for number in numbers {
                let p = try page(number)
                if p.annotations.contains(where: { $0.type == "Widget" || $0.type == "Link" }) {
                    skippedInteractive += 1
                } else {
                    eligible.append(number)
                }
            }
            guard !eligible.isEmpty else {
                throw WorkspaceError("所选页面包含链接或表单控件，已保留原页，无法嵌入 OCR 文字层。")
            }
            let revision = self.revision
            let skipped = skippedInteractive
            ocrProgress = (0, eligible.count)
            ocrTask = Task { [weak self] in
                guard let self else { return }
                defer { ocrTask = nil; ocrProgress = nil }
                do {
                    let batches = try await BatchOCREngine().run(numbers: eligible, scansOnly: true) { number in
                        guard !self.sessionClosed, self.revision == revision, let source = self.session.searchSource(at: number - 1) else {
                            throw WorkspaceError("识别期间文档已改变，请重新开始。")
                        }
                        return source
                    } progress: { current, total in
                        self.ocrProgress = (current, total)
                    }
                    try Task.checkCancellation()
                    guard !sessionClosed, self.revision == revision else { throw WorkspaceError("识别期间文档已改变。") }
                    guard !batches.isEmpty else {
                        let suffix = skipped > 0 ? "（已自动跳过 \(skipped) 页含链接或表单控件的页面）" : ""
                        throw WorkspaceError("所选页面已有文字层，或未识别出文字。\(suffix)")
                    }
                    try embedOCRTextLayer(batches.map { (try page($0.0), $0.1) })
                    then?(batches.count)
                } catch {
                    if !Task.isCancelled { self.error = error.localizedDescription }
                }
            }
        }
    }
    func cancelBatchOCR() { ocrTask?.cancel() }
}

struct BatchOCRSheet: View {
    private enum Scope: String, CaseIterable { case current = "当前页", range = "指定范围", all = "全书扫描页" }
    let pdf: PDFController
    @Environment(\.dismiss) private var dismiss
    @State private var scope = Scope.all
    @State private var range = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("批量 OCR").font(.headline)
            Picker("识别范围", selection: $scope) {
                ForEach(Scope.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            if scope == .range { TextField("页码，例如 1-30, 45", text: $range) }
            Text("在本机识别无文字层的页面。完成后一次嵌入文字层，可撤销。").foregroundStyle(.secondary)
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("开始识别") { start() }.keyboardShortcut(.defaultAction)
                    .disabled(pdf.ocrProgress != nil || pdf.count == 0)
            }
        }.padding(20).frame(width: 380)
    }

    private func start() {
        do {
            let numbers: [Int]
            switch scope {
            case .current: numbers = [pdf.pageNumber]
            case .range: numbers = try Set(PageRange.parseGroups(range, limit: pdf.count).flatMap { $0 }).sorted()
            case .all: numbers = Array(1...pdf.count)
            }
            pdf.startBatchOCR(numbers)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
