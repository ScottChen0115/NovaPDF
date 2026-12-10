import SwiftUI
import PDFKit

struct SidebarView: View {
    @Bindable var pdf: PDFController
    @State private var prefetch = ThumbnailPrefetch()
    @State private var dragScope = UUID().uuidString
    @State private var openHovered = false
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Picker("侧边栏", selection: $pdf.sidebar) {
                ForEach(SidebarTab.allCases, id: \.self) { tab in Image(systemName: tab.symbol).tag(tab).help(tab.rawValue).accessibilityLabel(tab.rawValue) }
            }.pickerStyle(.segmented).labelsHidden().padding(.horizontal, 12).padding(.vertical, 11)
            Rectangle().fill(DesignTokens.dividerHairline).frame(height: 1)
            HStack(spacing: 6) {
                Text(pdf.sidebar.rawValue).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(.primary.opacity(0.88))
                Spacer()
                if pdf.sidebar == .project || !pdf.isPrimaryDocumentActive {
                    IconButton("plus", "添加关联 PDF") { pdf.chooseProjectDocuments() }
                } else if pdf.sidebar == .pages {
                    Button { pdf.sheet = .goToPage } label: {
                        Text("\(pdf.pageNumber) / \(pdf.count)")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced)).monospacedDigit()
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7).padding(.vertical, 2.5)
                            .background(DesignTokens.surfaceSubtle, in: Capsule())
                            .overlay(Capsule().stroke(DesignTokens.borderSubtle, lineWidth: 0.5))
                    }.buttonStyle(.plain).help("前往页面（⌥⌘G）")
                } else if pdf.sidebar == .outline, pdf.document.allowsDocumentAssembly {
                    IconButton("plus", "将当前页添加为书签") {
                        pdf.attempt { try pdf.addBookmark(title: "第 \(pdf.pageNumber) 页") }
                    }
                }
            }.padding(.horizontal, 14).padding(.vertical, 9)
            if !pdf.isPrimaryDocumentActive {
                projectFiles
            } else { switch pdf.sidebar {
            case .pages: thumbnails
            case .outline:
                if pdf.outline.isEmpty { empty("暂无目录书签", symbol: "list.bullet.indent") }
                else {
                    List(pdf.outline, children: \.children) { entry in
                        Button {
                            if let page = entry.page { pdf.jump(page) }
                        } label: {
                            Text(entry.title).font(.system(size: 12.5)).lineLimit(2)
                        }.buttonStyle(.plain)
                    }.listStyle(.sidebar)
                }
            case .annotations: annotations
            case .project: projectFiles
            } }
            Spacer(minLength: 0)
            Rectangle().fill(DesignTokens.dividerHairline).frame(height: 1)
            Button { NSDocumentController.shared.openDocument(nil) } label: {
                HStack(spacing: 7) {
                    Image(systemName: "folder").font(.system(size: 12.5, weight: .medium)).foregroundStyle(.secondary)
                    Text("打开文件…").font(.system(size: 12, weight: .medium)).foregroundStyle(.primary.opacity(0.85))
                    Spacer()
                    StudioKeycap(text: "⌘O")
                }
                .padding(.horizontal, 12).padding(.vertical, 9)
                .background(openHovered ? DesignTokens.surfaceHover : .clear)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { openHovered = $0 }
            .animation(.easeOut(duration: 0.12), value: openHovered)
            .help("打开文件（⌘O）")
        }.background(.ultraThinMaterial)
    }
    private var projectFiles: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 7) {
                projectRow(name: pdf.name, detail: "主文档", selected: pdf.isPrimaryDocumentActive, symbol: "doc.text") {
                    pdf.switchProjectTab(nil)
                }
                ForEach(pdf.project.documents) { source in
                    projectRow(name: source.displayName, detail: "只读 · \(source.pageCount) 页",
                               selected: pdf.project.activeDocumentID == source.id, symbol: "doc.badge.ellipsis") {
                        pdf.switchProjectTab(source.id)
                    }.contextMenu {
                        Button("在右侧分屏打开") { pdf.displayProjectSplit(source.id) }
                        Button("与当前文档对比") { pdf.beginComparison(with: source) }
                        Button("移除关联") { pdf.project.remove(source.id) }
                    }
                }
                if pdf.project.loadingCount > 0 { ProgressView().controlSize(.small).padding(.vertical, 6) }
                if pdf.project.documents.isEmpty {
                    Text("拖入 PDF，或点击 + 添加只读关联文档。").font(.caption).foregroundStyle(.secondary)
                        .padding(7)
                }
            }.padding(9).frame(maxWidth: .infinity, alignment: .leading)
        }
        .dropDestination(for: URL.self) { urls, _ in
            let pdfs = urls.filter { $0.pathExtension.lowercased() == "pdf" }
            guard !pdfs.isEmpty else { return false }
            pdf.attachProjectDocuments(pdfs)
            return true
        }
    }

    private func projectRow(name: String, detail: String, selected: Bool, symbol: String,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: symbol).foregroundStyle(selected ? DesignTokens.accentPrimary : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).lineLimit(1).font(.caption.weight(.medium))
                    Text(detail).font(.caption2).foregroundStyle(.secondary)
                }
                Spacer(minLength: 1)
            }.padding(6).contentShape(Rectangle())
                .background(selected ? DesignTokens.accentPrimary.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 6))
        }.buttonStyle(.plain).help(name)
    }

    private var thumbnails: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 14) {
                    ForEach(0..<pdf.count, id: \.self) { index in
                        if let page = pdf.document.page(at: index) {
                            let n = index + 1
                            let selected = pdf.mode == .pages && !pdf.chosen.isEmpty ? pdf.chosen.contains(n) : pdf.pageNumber == n
                            let cell = Button { select(page, n) } label: {
                                VStack(spacing: 7) {
                                    Thumbnail(pdf: pdf, page: page, revision: pdf.session.record(for: page).revision, selected: selected)
                                    Text("\(n)")
                                        .font(.system(size: 10.5, weight: selected ? .semibold : .medium, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(selected ? .white : .secondary)
                                        .padding(.horizontal, selected ? 8 : 5).padding(.vertical, 1.5)
                                        .background(selected ? DesignTokens.accentPrimary : .clear, in: Capsule())
                                }.frame(maxWidth: .infinity).contentShape(Rectangle())
                            }.buttonStyle(.plain).accessibilityLabel("第 \(n) 页").id(n)
                                .onAppear { prefetch.update(n, visible: true, session: pdf.session) }
                                .onDisappear { prefetch.update(n, visible: false, session: pdf.session) }
                            if pdf.mode == .pages {
                                cell.draggable("\(dragScope)/\(n)").dropDestination(for: String.self) { items, _ in
                                    guard let item = items.first, item.hasPrefix(dragScope + "/"), let from = Int(item.dropFirst(dragScope.count + 1)) else { return false }
                                    let numbers = pdf.chosen.contains(from) ? pdf.chosen.sorted() : [from]
                                    let dest = min(n, pdf.count - numbers.count + 1)
                                    pdf.attempt { try pdf.organize("move", numbers: numbers, destination: dest) }
                                    return true
                                }
                            } else { cell }
                        }
                    }
                }.padding(.vertical, 10)
            }.onChange(of: pdf.pageNumber) { _, page in
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(page, anchor: .center) }
            }
        }
    }
    private func select(_ page: PDFPage, _ number: Int) {
        if pdf.mode == .pages {
            let flags = NSApp.currentEvent?.modifierFlags ?? []
            if flags.contains(.command) {
                if pdf.chosen.isEmpty { pdf.chosen.insert(pdf.pageNumber) }
                if pdf.chosen.contains(number) { pdf.chosen.remove(number) } else { pdf.chosen.insert(number) }
            } else if flags.contains(.shift) {
                let anchor = pdf.chosen.min() ?? pdf.pageNumber
                pdf.chosen = Set(min(anchor, number)...max(anchor, number))
            } else { pdf.chosen = [number] }
        }
        pdf.jump(page)
    }
    private var annotations: some View {
        let registry = pdf.session.annotations
        let sections = registry.sections
        return Group {
            if sections.isEmpty { empty("暂无批注", symbol: "text.bubble") }
            else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(sections) { section in
                            let n = pdf.number(of: section.page) ?? 1
                            Text("第 \(n) 页")
                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4).padding(.top, 4)
                            ForEach(section.rows, id: \.self) { annotation in
                                AnnotationRow(item: AnnotationEntry(page: section.page, n: n, annotation: annotation), pdf: pdf)
                            }
                        }
                    }.padding(.horizontal, 10).padding(.bottom, 12)
                }
            }
        }
        .task(id: pdf.session.orderRevision) {
            if !pdf.document.isEncrypted { await registry.prepare(pdf.session.lease) }
            while !Task.isCancelled, registry.scanNext(in: pdf.document) { await Task.yield() }
        }
    }
    private func empty(_ title: String, symbol: String) -> some View {
        VStack(spacing: 10) {
            ZStack {
                Circle().fill(DesignTokens.surfaceSubtle).frame(width: 40, height: 40)
                Image(systemName: symbol).font(.system(size: 16, weight: .medium)).foregroundStyle(.secondary)
            }
            Text(title).font(.system(size: 12)).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity).padding(.top, 48).padding(.horizontal, 16)
    }
}
private struct AnnotationEntry: Identifiable {
    let page: PDFPage
    let n: Int
    let annotation: PDFAnnotation
    var id: ObjectIdentifier { ObjectIdentifier(annotation) }
}
private struct AnnotationRow: View {
    let item: AnnotationEntry
    let pdf: PDFController
    @State private var hover = false
    private var barColor: Color {
        if item.annotation.isRedaction { return DesignTokens.deletion }
        return Color(nsColor: item.annotation.color)
    }
    var body: some View {
        HStack(spacing: 8) {
            Capsule().fill(barColor.opacity(0.85)).frame(width: 3).padding(.vertical, 2)
            Button {
                pdf.jump(item.page, rect: item.annotation.bounds); pdf.select(item.annotation)
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.annotation.caption).font(.system(size: 12, weight: .semibold)).foregroundStyle(.primary)
                    let snippet = item.annotation.contents ?? item.page.selection(for: item.annotation.bounds)?.string ?? ""
                    if !snippet.isEmpty {
                        Text(snippet).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(2)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.buttonStyle(.plain)
            Button { pdf.attempt { try pdf.delete(item.annotation) } } label: {
                Image(systemName: "trash").font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain).opacity(hover ? 1 : 0).help("删除批注").accessibilityLabel("删除批注")
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .background(hover ? DesignTokens.surfaceHover : DesignTokens.surfaceSubtle,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(DesignTokens.borderSubtle, lineWidth: 0.5))
        .contentShape(Rectangle()).onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: hover)
    }
}
private struct Thumbnail: View {
    let pdf: PDFController
    let page: PDFPage
    let revision: Int
    let selected: Bool
    @State private var frame = ThumbnailFrame()
    @State private var hovered = false
    private struct Key: Hashable { let page: ObjectIdentifier; let revision: Int }
    var body: some View {
        let record = pdf.session.record(for: page)
        Group {
            if let image = pdf.session.previews.cachedImage(for: record) ?? frame.image(for: record.id) {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
            } else {
                Rectangle().fill(.white)
            }
        }
        .frame(width: 114, height: 140)
        .background(.white)
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .stroke(Color.black.opacity(0.08), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(hovered || selected ? 0.18 : 0.11), radius: hovered || selected ? 7 : 4, y: 2)
        .padding(3)
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(selected ? DesignTokens.accentPrimary : (hovered ? DesignTokens.borderStrong : .clear),
                        lineWidth: selected ? 2 : 1)
        )
        .onHover { hovered = $0 }
        .animation(.easeOut(duration: 0.14), value: hovered)
        .task(id: Key(page: ObjectIdentifier(page), revision: revision)) {
            let id = pdf.session.record(for: page).id
            let result = await pdf.session.previews.image(for: page, session: pdf.session)
            guard !Task.isCancelled else { return }
            if let result { frame = ThumbnailFrame(id: id, pixels: result) }
        }
    }
}


struct ThumbnailFrame {
    var id: UUID?
    var pixels: NSImage?
    func image(for pageID: UUID) -> NSImage? { id == pageID ? pixels : nil }
}
