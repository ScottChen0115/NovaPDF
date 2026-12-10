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
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 5) {
                        reject(store); accept(store); acceptAll(store); discard(store)
                    }.fixedSize()
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 5) { reject(store); accept(store) }
                        HStack(spacing: 5) { acceptAll(store); discard(store) }
                    }
                }.controlSize(.small)
            }
            .frame(maxWidth: 348)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .modifier(StudioFloatingSurface(cornerRadius: 14))
            .accessibilityElement(children: .contain)
        }
    }
    private func keyLabel(_ title: String, _ shortcut: String) -> some View {
        HStack(spacing: 4) {
            Text(title).fixedSize()
            StudioKeycap(text: shortcut).fixedSize()
        }.fixedSize()
    }

    private func reject(_ store: StagedDiffStore) -> some View {
        Button { store.rejectCurrent() } label: { keyLabel("拒绝", "⌘⌫") }
    }

    private func accept(_ store: StagedDiffStore) -> some View {
        Button { pdf.attempt { try store.acceptCurrent(in: pdf) } } label: { keyLabel("接受", "⌘Y") }
            .buttonStyle(.borderedProminent)
    }

    private func acceptAll(_ store: StagedDiffStore) -> some View {
        Button { pdf.attempt { try store.acceptAll(in: pdf) } } label: { keyLabel("全部接受", "⇧⌘Y") }
            .help("一次采纳；可整体撤销")
    }

    private func discard(_ store: StagedDiffStore) -> some View {
        Button("全部放弃") { store.rejectAll() }.fixedSize()
    }

}
