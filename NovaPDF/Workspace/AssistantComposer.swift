import SwiftUI

final class ComposerTextView: NSTextView {
    var submit: (() -> Void)?
    override func keyDown(with event: NSEvent) {
        if [36, 76].contains(event.keyCode) {
            if hasMarkedText() { super.keyDown(with: event); return }
            if event.modifierFlags.contains(.shift) { insertNewline(nil); return }
            submit?(); return
        }
        super.keyDown(with: event)
    }
}
struct AssistantComposer: NSViewRepresentable {
    @Binding var text: String
    var send: () -> Void
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: AssistantComposer
        init(_ parent: AssistantComposer) { self.parent = parent }
        func textDidChange(_ note: Notification) {
            guard let view = note.object as? NSTextView else { return }
            parent.text = view.string
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        let view = ComposerTextView(frame: .zero)
        view.isRichText = false; view.drawsBackground = false; view.font = .systemFont(ofSize: 13)
        view.textContainerInset = NSSize(width: 1, height: 4)
        view.isVerticallyResizable = true; view.isHorizontallyResizable = false; view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true; view.delegate = context.coordinator
        view.setAccessibilityLabel("询问这份文档")
        scroll.documentView = view
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let view = scroll.documentView as? ComposerTextView else { return }
        view.submit = send
        if !view.hasMarkedText(), view.string != text { view.string = text }
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        let width = proposal.width ?? 260
        let font = NSFont.systemFont(ofSize: 13)
        let height = ((text + " ") as NSString).boundingRect(with: CGSize(width: max(1,width-16), height: 1000),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font]).height
        return CGSize(width: width, height: min(106, max(26, ceil(height)+8)))
    }
}
