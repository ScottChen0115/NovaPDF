import SwiftUI

/// A review control, not an editing command: the only mutations are the explicit
/// accept actions. Its ghost layer never participates in PDFKit output.
struct StagedDiffReviewBar: View {
    let pdf: PDFController

    var body: some View {
        let store = pdf.stagedDiff
        if let active = store.activeHunk {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles").foregroundStyle(DesignTokens.accentPrimary)
                    Text("AI 建议变更").font(.caption.bold())
                    Text("\(store.activeIndex + 1)/\(store.hunks.count)")
                        .font(DesignTokens.metric)
                    Text("· 第 \(active.pageNumber) 页").font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    IconButton("chevron.up", "上一处建议") { store.step(-1) }
                    IconButton("chevron.down", "下一处建议") { store.step(1) }
                }
                if let rationale = active.rationale, !rationale.isEmpty {
                    Text(rationale).lineLimit(2).font(.caption).foregroundStyle(.secondary)
                        .help(rationale)
                }
                HStack(spacing: 6) {
                    Button { store.rejectCurrent() } label: {
                        HStack(spacing: 4) { Text("拒绝"); StudioKeycap(text: "⌘N") }
                    }
                    Button { pdf.attempt { try store.acceptCurrent(in: pdf) } } label: {
                        HStack(spacing: 4) { Text("接受"); StudioKeycap(text: "⌘Y") }
                    }.buttonStyle(.borderedProminent)
                    Button("全部接受") { pdf.attempt { try store.acceptAll(in: pdf) } }
                        .help("全部接受（⇧⌘Y），可一次撤销")
                    Button("全部放弃") { store.rejectAll() }
                }.controlSize(.small)
            }
            .frame(maxWidth: 348)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .modifier(StudioFloatingSurface(cornerRadius: 14))
            .accessibilityElement(children: .contain)
        }
    }
}
