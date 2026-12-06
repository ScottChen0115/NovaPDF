import SwiftUI
import PDFKit

struct SidebarView: View {
    @Bindable var pdf: PDFController
    @State private var prefetch = ThumbnailPrefetch()
    @State private var dragScope = UUID().uuidString
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Picker("侧边栏", selection: $pdf.sidebar) {
                ForEach(SidebarTab.allCases, id: \.self) { tab in Image(systemName: tab.symbol).tag(tab).help(tab.rawValue).accessibilityLabel(tab.rawValue) }
            }.pickerStyle(.segmented).labelsHidden().padding(16)
            Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1)
            HStack {
                Text(pdf.sidebar.rawValue).font(.headline)
                Spacer()
                if pdf.sidebar == .pages {
                    Button { pdf.sheet = .goToPage } label: {
                        Text("\(pdf.pageNumber) / \(pdf.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }.buttonStyle(.plain).help("前往页面（⌥⌘G）")
                } else if pdf.sidebar == .outline, pdf.document.allowsDocumentAssembly {
                    IconButton("plus", "将当前页添加为书签") {
                        pdf.attempt { try pdf.addBookmark(title: "第 \(pdf.pageNumber) 页") }
                    }
                }
            }.padding(.horizontal, 16).padding(.vertical, 12)
            switch pdf.sidebar {
            case .pages: thumbnails
            case .outline:
                if pdf.outline.isEmpty { empty("没有目录", symbol: "list.bullet.indent") }
                else {
                    List(pdf.outline, children: \.children) { entry in
                        Button(entry.title) { if let page = entry.page { pdf.jump(page) } }.buttonStyle(.plain)
                    }.listStyle(.sidebar)
                }
            case .annotations: annotations
            }
            Spacer(minLength: 0)
            Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1)
            Button { NSDocumentController.shared.openDocument(nil) } label: {
                Label("打开文件…", systemImage: "folder").font(.system(size: 12, weight: .medium))
            }.buttonStyle(.plain).padding(16).help("打开文件（⌘O）")
        }.background(.ultraThinMaterial)
    }
    private var thumbnails: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 16) {
                    ForEach(0..<pdf.count, id: \.self) { index in
                        if let page = pdf.document.page(at: index) {
                            let n = index + 1
                            let selected = pdf.mode == .pages && !pdf.chosen.isEmpty ? pdf.chosen.contains(n) : pdf.pageNumber == n
                            let cell = Button { select(page, n) } label: {
                                VStack(spacing: 8) {
                                    Thumbnail(pdf: pdf, page: page, revision: pdf.session.record(for: page).revision)
                                        .clipShape(RoundedRectangle(cornerRadius: 6)).padding(3)
                                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(selected ? Color.indigo : .clear, lineWidth: 1.5))
                                    Text("\(n)").font(.system(size: 11, weight: selected ? .semibold : .regular, design: .monospaced))
                                        .foregroundStyle(selected ? Color.indigo : Color.secondary)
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
                }.padding(.vertical, 8)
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
            if sections.isEmpty { empty("暂无批注",symbol:"text.bubble") }
            else {
                ScrollView {
                    LazyVStack(alignment:.leading,spacing:8) {
                        ForEach(sections) { section in
                            let n = pdf.number(of: section.page) ?? 1
                            Text("第 \(n) 页").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            ForEach(section.rows, id: \.self) { annotation in
                                AnnotationRow(item: AnnotationEntry(page: section.page, n: n, annotation: annotation), pdf: pdf)
                            }
                            Divider()
                        }
                    }.padding(.horizontal,12)
                }
            }
        }
        .task(id: pdf.session.orderRevision) {
            if !pdf.document.isEncrypted { await registry.prepare(pdf.session.lease) }
            while !Task.isCancelled, registry.scanNext(in: pdf.document) { await Task.yield() }
        }
    }
    private func empty(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol).font(.callout).foregroundStyle(.secondary).padding(16)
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
    var body: some View {
        HStack(spacing:4) {
            Button {
                pdf.jump(item.page,rect:item.annotation.bounds); pdf.select(item.annotation)
            } label: {
                VStack(alignment:.leading,spacing:3) {
                    Text(item.annotation.caption).font(.callout.weight(.medium))
                    Text(item.annotation.contents ?? item.page.selection(for:item.annotation.bounds)?.string ?? "").font(.caption)
                        .foregroundStyle(.secondary).lineLimit(2)
                }.frame(maxWidth:.infinity,alignment:.leading)
            }.buttonStyle(.plain)
            Button { pdf.attempt { try pdf.delete(item.annotation) } } label: { Image(systemName:"trash") }
                .buttonStyle(.plain).opacity(hover ? 1 : 0).help("删除批注").accessibilityLabel("删除批注")
        }.contentShape(Rectangle()).onHover { hover=$0 }.padding(.vertical,3)
    }
}
private struct Thumbnail: View {
    let pdf: PDFController
    let page: PDFPage
    let revision: Int
    @State private var frame = ThumbnailFrame()
    private struct Key: Hashable { let page: ObjectIdentifier; let revision: Int }
    var body: some View {
        let record = pdf.session.record(for: page)
        Group {
            if let image = pdf.session.previews.cachedImage(for: record) ?? frame.image(for: record.id) { Image(nsImage: image).resizable().aspectRatio(contentMode: .fit) }
            else { Rectangle().fill(.white) }
        }
        .frame(width: 112, height: 138)
        .shadow(color: .black.opacity(0.12), radius: 4, y: 2)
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
