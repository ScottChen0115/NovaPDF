import AppKit
import Observation
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

/// The analyzer owns normalized, rotated layout coordinates; the canvas
/// keeps PDF coordinates for hit testing and asks PDFView for display geometry.
struct HoveredTable: Equatable {
    let pageNumber: Int
    let revision: Int
    let number: Int
    let bounds: CGRect
    let grid: TableGrid

    static func entries(in layout: PageLayoutAST, geometry: PageGeometryEngine, revision: Int) -> [Self] {
        layout.blocks.filter { $0.table != nil }.enumerated().compactMap { offset, block in
            guard let grid = block.table else { return nil }
            let rect = block.bounds.applying(geometry.visualToPage).standardized
            guard !rect.isEmpty, !rect.isNull, !rect.isInfinite else { return nil }
            return .init(pageNumber: layout.pageNumber, revision: revision, number: offset + 1, bounds: rect, grid: grid)
        }
    }
}

@MainActor @Observable final class SmartTableHover {
    private struct Key: Equatable { let page: Int; let revision: Int }

    private(set) var visible: HoveredTable?
    @ObservationIgnored private var analyzed: (key: Key, entries: [HoveredTable])?
    @ObservationIgnored private var waitingFor: Key?
    @ObservationIgnored private var location: CGPoint?
    @ObservationIgnored private var hoverTask: Task<Void, Never>?
    @ObservationIgnored private var hideTask: Task<Void, Never>?
    @ObservationIgnored private var overPill = false

    func track(_ point: CGPoint, in reader: ReadingView, pdf: PDFController) {
        guard reader === pdf.view, pdf.tool == .pointer, pdf.inline == nil, !pdf.sessionClosed, !pdf.isLocked,
              pdf.document.allowsCopying, (reader.currentSelection?.string?.isEmpty ?? true), pdf.presentation.inlineEdit == nil,
              pdf.presentation.boxedRegion == nil, reader.bounds.contains(point),
              let page = reader.page(for: point, nearest: false), let number = pdf.number(of: page),
              let geometry = try? PageGeometryEngine(page) else {
            leave()
            return
        }
        let key = Key(page: number, revision: pdf.revision)
        location = reader.convert(point, to: page)
        if let analyzed, analyzed.key == key {
            if waitingFor != nil {
                hoverTask?.cancel()
                waitingFor = nil
            }
            showAtPointer(in: analyzed.entries)
            return
        }
        guard waitingFor != key else { return }
        hoverTask?.cancel()
        hideIfOutsidePill()
        waitingFor = key
        hoverTask = Task { [weak self, weak pdf] in
            // Let a fast cursor crossing skip unnecessary PDF decoding/OCR.
            do {
                try await Task.sleep(for: .milliseconds(320))
                guard let self, let pdf, self.waitingFor == key, !pdf.sessionClosed else { return }
                let ast = try await pdf.pageLayout(key.page)
                try Task.checkCancellation()
                guard pdf.revision == key.revision, self.waitingFor == key else { return }
                let entries = HoveredTable.entries(in: ast, geometry: geometry, revision: key.revision)
                self.waitingFor = nil
                self.analyzed = (key, entries)
                self.showAtPointer(in: entries)
            } catch {
                guard let self, !Task.isCancelled, self.waitingFor == key else { return }
                self.waitingFor = nil
                self.analyzed = (key, [])
                self.hideIfOutsidePill()
            }
        }
    }

    private func showAtPointer(in entries: [HoveredTable]) {
        guard let location, let match = entries.first(where: { $0.bounds.contains(location) }) else {
            hideIfOutsidePill()
            return
        }
        hideTask?.cancel()
        hideTask = nil
        if visible != match { visible = match }
    }

    func leave() {
        location = nil
        hoverTask?.cancel()
        waitingFor = nil
        if !overPill { hideIfOutsidePill() }
    }

    func mouseOverPill(_ flag: Bool) {
        overPill = flag
        if flag {
            hideTask?.cancel()
            hideTask = nil
        } else { hideIfOutsidePill() }
    }

    private func hideIfOutsidePill() {
        guard visible != nil, !overPill, hideTask == nil else { return }
        hideTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(190)) } catch { return }
            guard let self else { return }
            self.hideTask = nil
            if !self.overPill { self.visible = nil }
        }
    }
}

struct SmartTableOverlay: View {
    let pdf: PDFController
    let reader: ReadingView
    let agent: AgentSession

    var body: some View {
        GeometryReader { geometry in
            if let table = pdf.presentation.smartTable.visible,
               table.revision == pdf.revision, pdf.document.allowsCopying, pdf.tool == .pointer,
               pdf.presentation.inlineEdit == nil, pdf.presentation.boxedRegion == nil,
               pdf.presentation.selectedRegion == nil, !pdf.presentation.palette,
               let page = try? pdf.page(table.pageNumber), reader.visiblePages.contains(page) {
                let rect = reader.convert(table.bounds, from: page)
                let width = max(1, min(296, geometry.size.width))
                let top = reader.isFlipped ? rect.minY : reader.bounds.height - rect.maxY
                let x = min(max(width / 2 + 5, rect.maxX - width / 2), max(width / 2, geometry.size.width - width / 2 - 5))
                let y = min(max(18, top + 16), max(18, geometry.size.height - 18))
                SmartTablePill(table: table, pdf: pdf, agent: agent)
                    .frame(width: width)
                    .modifier(StudioFloatingSurface(cornerRadius: 12))
                    .position(x: x, y: y)
                    .onHover { pdf.presentation.smartTable.mouseOverPill($0) }
                    .onDisappear { pdf.presentation.smartTable.mouseOverPill(false) }
            }
        }
    }
}

private struct SmartTablePill: View {
    let table: HoveredTable
    let pdf: PDFController
    let agent: AgentSession
    @State private var copied = false

    var body: some View {
        HStack(spacing: 2) {
            Image(systemName: "tablecells").foregroundStyle(DesignTokens.accentPrimary)
                .accessibilityHidden(true)
            Button(copied ? "✓ 已复制" : "复制 Markdown", action: copyMarkdown)
            Button("导出 CSV…", action: exportCSV)
            Button("AI 解读") { explain() }.disabled(agent.busy)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .font(.caption)
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("第 \(table.pageNumber) 页表格 \(table.number)")
    }

    private var stillCurrent: Bool {
        table.revision == pdf.revision && !pdf.sessionClosed && !pdf.isLocked && pdf.document.allowsCopying
    }

    private func copyMarkdown() {
        guard stillCurrent else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(table.grid.toMarkdown(), forType: .string)
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(1.4))
            copied = false
        }
    }

    private func exportCSV() {
        guard stillCurrent else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "NovaPDF-p\(table.pageNumber)-table\(table.number).csv"
        panel.message = "CSV 保留表格原始文字；在电子表格软件中请按文本导入。"
        guard panel.runModal() == .OK, stillCurrent, let url = panel.url else { return }
        pdf.attempt { try table.grid.toCSV().write(to: url, atomically: true, encoding: .utf8) }
    }

    private func explain() {
        guard stillCurrent, !agent.busy else { return }
        pdf.inspectorVisible = true
        // No table text leaves at click time. The normal read-only extraction
        // path rechecks document identity/revision when the provider calls it.
        agent.send("请调用 extract_tables_from_pages，使用 page_range=\"\(table.pageNumber)\"、table_number=\(table.number)，"
                   + "只解读该表格。注明单位、列和明显限制，按 [p.\(table.pageNumber)] 引用；不要猜测缺失数值。")
    }
}
