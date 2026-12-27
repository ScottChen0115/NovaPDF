import SwiftUI
import PDFKit
import UniformTypeIdentifiers

private enum AnnotationFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case markup = "标记"
    case note = "便签"
    case redaction = "脱敏"
    var id: Self { self }

    func matches(_ item: PDFAnnotation) -> Bool {
        switch self {
        case .all: true
        case .markup: item.isMarkup
        case .note: item.type == "Text" || item.type == "FreeText"
        case .redaction: item.isRedaction
        }
    }
}

private struct BookmarkEditorDraft: Identifiable {
    enum Mode {
        case add(parentPath: [Int]?)
        case rename(path: [Int])
    }
    let id = UUID()
    let mode: Mode
    let initialTitle: String
}

struct SidebarView: View {
    @Bindable var pdf: PDFController
    @State private var prefetch = ThumbnailPrefetch()
    @State private var dragScope = UUID().uuidString
    @State private var openHovered = false
    @State private var bookmarkDraft: BookmarkEditorDraft?
    @State private var annotationFilter = AnnotationFilter.all
    @State private var annotationQuery = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Picker("侧边栏", selection: $pdf.sidebar) {
                ForEach(SidebarTab.allCases, id: \.self) { tab in Image(systemName: tab.symbol).tag(tab).help(tab.rawValue).accessibilityLabel(tab.rawValue) }
            }.pickerStyle(.segmented).labelsHidden().padding(.horizontal, 12).padding(.vertical, 11)
            Rectangle().fill(DesignTokens.dividerHairline).frame(height: 1)
            HStack(spacing: 6) {
                Text(pdf.sidebar.rawValue).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(.primary.opacity(0.88))
                Spacer()
                if pdf.sidebar == .project {
                    IconButton("plus", "添加关联 PDF") { pdf.chooseProjectDocuments() }
                } else if pdf.sidebar == .pages {
                    Button { pdf.sheet = .goToPage } label: {
                        Text("\(pdf.activeDisplayPageNumber) / \(pdf.activeDisplayPageCount)")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced)).monospacedDigit()
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7).padding(.vertical, 2.5)
                            .background(DesignTokens.surfaceSubtle, in: Capsule())
                            .overlay(Capsule().stroke(DesignTokens.borderSubtle, lineWidth: 0.5))
                    }.buttonStyle(.plain).help("前往页面（⌥⌘G）")
                } else if pdf.sidebar == .outline, pdf.isPrimaryDocumentActive, pdf.document.allowsDocumentAssembly {
                    IconButton("plus", "将当前页添加为书签…") {
                        bookmarkDraft = BookmarkEditorDraft(mode: .add(parentPath: nil), initialTitle: pdf.suggestedBookmarkTitle())
                    }
                } else if pdf.sidebar == .annotations, pdf.isPrimaryDocumentActive {
                    IconButton("square.and.arrow.up", "导出批注笔记 (.md)") { exportAnnotations() }
                        .disabled(pdf.session.annotations.sections.isEmpty)
                }
            }.padding(.horizontal, 14).padding(.vertical, 9)
            if let linked = pdf.project.activeDocument {
                switch pdf.sidebar {
                case .pages: linkedThumbnails(linked)
                case .outline: linkedOutlineView(linked)
                case .annotations:
                    VStack(spacing: 12) {
                        empty("关联文档为只读视图", symbol: "lock")
                        Button("切回主文档查看批注") { pdf.switchProjectTab(nil) }
                            .buttonStyle(.bordered).controlSize(.small)
                    }
                case .project: projectFiles
                }
            } else { switch pdf.sidebar {
            case .pages:
                if pdf.isLocked { empty("解锁文档后查看页面", symbol: "lock") }
                else { thumbnails }
            case .outline:
                if pdf.outline.isEmpty { empty("暂无目录书签", symbol: "list.bullet.indent") }
                else {
                    List(pdf.outline, children: \.children) { entry in
                        Button {
                            if let page = entry.page { pdf.jump(page) }
                        } label: {
                            HStack(spacing: 6) {
                                Text(entry.title).font(.system(size: 12.5)).lineLimit(2)
                                Spacer(minLength: 4)
                                if let page = entry.page, let n = pdf.number(of: page) {
                                    Text("\(n)").font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            if pdf.document.allowsDocumentAssembly {
                                Button("重命名书签…") {
                                    bookmarkDraft = BookmarkEditorDraft(mode: .rename(path: entry.path), initialTitle: entry.title)
                                }
                                Button("添加子书签…") {
                                    bookmarkDraft = BookmarkEditorDraft(mode: .add(parentPath: entry.path), initialTitle: pdf.suggestedBookmarkTitle())
                                }
                                Divider()
                                Button("删除书签", role: .destructive) {
                                    pdf.attempt { try pdf.removeBookmark(path: entry.path) }
                                }
                            }
                        }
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
        }
        .background(.ultraThinMaterial)
        .sheet(item: $bookmarkDraft) { draft in
            BookmarkEditorSheet(draft: draft, pdf: pdf)
        }
    }

    private func linkedThumbnails(_ source: ProjectDocument) -> some View {
        let current = pdf.project.pageNumber(for: source.id)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 14) {
                    ForEach(0..<source.pageCount, id: \.self) { index in
                        let n = index + 1
                        let selected = current == n
                        Button { _ = pdf.project.navigate(to: source.id, pageNumber: n) } label: {
                            VStack(spacing: 7) {
                                LinkedThumbnail(project: pdf.project, source: source, pageIndex: index, selected: selected)
                                Text("\(n)")
                                    .font(.system(size: 10.5, weight: selected ? .semibold : .medium, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(selected ? .white : .secondary)
                                    .padding(.horizontal, selected ? 8 : 5).padding(.vertical, 1.5)
                                    .background(selected ? DesignTokens.accentPrimary : .clear, in: Capsule())
                            }.frame(maxWidth: .infinity).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityLabel("关联文档第 \(n) 页").id(n)
                    }
                }.padding(.vertical, 10)
            }.onChange(of: current) { _, page in
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(page, anchor: .center) }
            }
        }
    }

    private func linkedOutlineView(_ source: ProjectDocument) -> some View {
        Group {
            if pdf.project.activeLinkedOutline.isEmpty {
                empty("此关联文档暂无目录", symbol: "list.bullet.indent")
            } else {
                List(pdf.project.activeLinkedOutline, children: \.children) { entry in
                    Button {
                        if let pageNum = entry.pageNumber {
                            _ = pdf.project.navigate(to: source.id, pageNumber: pageNum)
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text(entry.title).font(.system(size: 12.5)).lineLimit(2)
                            Spacer(minLength: 4)
                            if let pageNum = entry.pageNumber {
                                Text("\(pageNum)").font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
                            }
                        }
                    }.buttonStyle(.plain)
                }.listStyle(.sidebar)
            }
        }
    }

    private func exportAnnotations() {
        let content = pdf.exportAnnotationsMarkdown()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.init(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = (pdf.name as NSString).deletingPathExtension + " 批注笔记.md"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        pdf.attempt {
            try content.write(to: url, atomically: true, encoding: .utf8)
            pdf.notify("已导出批注笔记", symbol: "checkmark.circle")
        }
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
        let needle = annotationQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered: [(page: PDFPage, rows: [PDFAnnotation])] = registry.sections.compactMap { section in
            let kept = section.rows.filter { item in
                guard annotationFilter.matches(item) else { return false }
                guard !needle.isEmpty else { return true }
                let text = [item.caption, item.contents, item.popup?.contents,
                            section.page.selection(for: item.bounds)?.string]
                    .compactMap { $0 }.joined(separator: " ")
                return text.localizedCaseInsensitiveContains(needle)
            }
            return kept.isEmpty ? nil : (section.page, kept)
        }
        return VStack(spacing: 8) {
            if !registry.sections.isEmpty {
                VStack(spacing: 6) {
                    HStack(spacing: 4) {
                        ForEach(AnnotationFilter.allCases) { choice in
                            Button(choice.rawValue) { annotationFilter = choice }
                                .font(.system(size: 10.5, weight: annotationFilter == choice ? .semibold : .regular))
                                .foregroundStyle(annotationFilter == choice ? DesignTokens.accentPrimary : .secondary)
                                .padding(.horizontal, 7).padding(.vertical, 3)
                                .background(annotationFilter == choice ? DesignTokens.accentSoft : DesignTokens.surfaceSubtle,
                                            in: Capsule())
                                .buttonStyle(.plain)
                        }
                    }
                    HStack(spacing: 5) {
                        Image(systemName: "magnifyingglass").font(.system(size: 10.5)).foregroundStyle(.secondary)
                        TextField("筛选批注…", text: $annotationQuery)
                            .font(.system(size: 11.5)).textFieldStyle(.plain)
                        if !annotationQuery.isEmpty {
                            Button { annotationQuery = "" } label: {
                                Image(systemName: "xmark.circle.fill").font(.system(size: 10.5)).foregroundStyle(.secondary)
                            }.buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 7).padding(.vertical, 4)
                    .background(DesignTokens.surfaceSubtle, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .padding(.horizontal, 10)
            }
            if registry.sections.isEmpty {
                empty("暂无批注", symbol: "text.bubble")
            } else if filtered.isEmpty {
                empty("无匹配的批注", symbol: "line.3.horizontal.decrease.circle")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(filtered.enumerated()), id: \.offset) { _, section in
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

private struct LinkedThumbnail: View {
    let project: ProjectContext
    let source: ProjectDocument
    let pageIndex: Int
    let selected: Bool
    @State private var image: NSImage?
    @State private var hovered = false

    var body: some View {
        Group {
            if let display = project.cachedLinkedThumbnail(source: source, pageIndex: pageIndex) ?? image {
                Image(nsImage: display).resizable().aspectRatio(contentMode: .fit)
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
        .task(id: "\(source.id.uuidString)-\(pageIndex)") {
            let rendered = await project.linkedThumbnail(source: source, pageIndex: pageIndex)
            guard !Task.isCancelled else { return }
            if let rendered { image = rendered }
        }
    }
}

private struct BookmarkEditorSheet: View {
    let draft: BookmarkEditorDraft
    let pdf: PDFController
    @State private var title = ""
    @Environment(\.dismiss) private var dismiss

    private var heading: String {
        switch draft.mode {
        case .add(nil): "添加书签（第 \(pdf.pageNumber) 页）"
        case .add: "添加子书签（第 \(pdf.pageNumber) 页）"
        case .rename: "重命名书签"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(heading).font(.title3.bold())
            TextField("输入书签标题", text: $title)
                .textFieldStyle(.roundedBorder)
                .onSubmit { commit() }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") { commit() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(22).frame(width: 340)
        .onAppear { title = draft.initialTitle }
    }

    private func commit() {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        pdf.attempt {
            switch draft.mode {
            case let .add(parentPath):
                try pdf.addBookmark(title: trimmed, parentPath: parentPath)
            case let .rename(path):
                try pdf.renameBookmark(path: path, to: trimmed)
            }
        }
        dismiss()
    }
}
