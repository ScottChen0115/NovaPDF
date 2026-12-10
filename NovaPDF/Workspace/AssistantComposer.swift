import SwiftUI

final class ComposerTextView: NSTextView {
    var submit: (() -> Void)?
    var mentionKey: ((UInt16) -> Bool)?
    var mentionOpen = false
    override func keyDown(with event: NSEvent) {
        if !hasMarkedText(), event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
           mentionKey?(event.keyCode) == true { return }
        if [36, 76].contains(event.keyCode) {
            if hasMarkedText() { super.keyDown(with: event); return }
            if event.modifierFlags.contains(.shift) { insertNewline(nil); return }
            submit?(); return
        }
        super.keyDown(with: event)
    }
}
@MainActor struct AssistantComposer: NSViewRepresentable {
    @Binding var text: String
    let insertion: ComposerInsertion?
    let mentionOpen: Bool
    let onCaret: @MainActor (MentionDraft?, MentionPlacement) -> Void
    let onKey: (UInt16) -> Bool
    var send: () -> Void
    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: AssistantComposer
        var appliedInsertion: UUID?
        init(_ parent: AssistantComposer) { self.parent = parent }
        func textDidChange(_ note: Notification) {
            guard let view = note.object as? NSTextView else { return }
            parent.text = view.string
            updateCaret(view)
        }
        func textViewDidChangeSelection(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            updateCaret(view)
        }
        private func updateCaret(_ view: NSTextView) {
            let selection = view.selectedRange()
            let token = view.hasMarkedText() ? nil : MentionDraft.parse(view.string, at: selection)
            var point = MentionPlacement(x: 0, y: 0)
            if token != nil, let window = view.window, let scroll = view.enclosingScrollView {
                let screen = view.firstRect(forCharacterRange: selection, actualRange: nil)
                let rect = scroll.convert(window.convertFromScreen(screen), from: nil)
                point = .init(x: rect.minX, y: scroll.isFlipped ? rect.minY : scroll.bounds.height - rect.maxY)
            }
            // Programmatic selection restoration may also post the delegate event
            // during updateNSView; defer SwiftUI state changes until after update.
            let position = point
            let publish = parent.onCaret
            Task { @MainActor in publish(token, position) }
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
        view.mentionKey = onKey
        view.mentionOpen = mentionOpen
        if !view.hasMarkedText(), view.string != text { view.string = text }
        if let insertion, context.coordinator.appliedInsertion != insertion.id, !view.hasMarkedText() {
            context.coordinator.appliedInsertion = insertion.id
            view.setSelectedRange(.init(location: min(insertion.caret, (view.string as NSString).length), length: 0))
            view.window?.makeFirstResponder(view)
        }
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        let width = proposal.width ?? 260
        let font = NSFont.systemFont(ofSize: 13)
        let height = ((text + " ") as NSString).boundingRect(with: CGSize(width: max(1,width-16), height: 1000),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font]).height
        return CGSize(width: width, height: min(106, max(26, ceil(height)+8)))
    }
}
