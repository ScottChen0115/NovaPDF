import Foundation

/// Lazy sidebar rows report visibility without invalidating their SwiftUI parent.
@MainActor final class ThumbnailPrefetch {
    private var visible = IndexSet()
    private var forward = true
    private var pending: Task<Void, Never>?

    func update(_ number: Int, visible appears: Bool, session: DocumentSession) {
        if appears {
            if let first = visible.first, number < first { forward = false }
            if let last = visible.last, number > last { forward = true }
            visible.insert(number)
        } else { visible.remove(number) }
        pending?.cancel()
        guard let edge = forward ? visible.last : visible.first else { return }
        let step = forward ? 1 : -1
        let depth = min(16, visible.count * 2)
        pending = Task(priority: .utility) {
            // Briefly debounce rapid fling/reversal. Visible requests always
            // take the next free worker ahead of speculative ones.
            do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
            for distance in 1...depth {
                let index = edge - 1 + step * distance
                guard !Task.isCancelled, (0..<session.document.pageCount).contains(index),
                      let page = session.document.page(at: index) else { return }
                _ = await session.previews.image(for: page, session: session, prefetch: true)
            }
        }
    }
}
