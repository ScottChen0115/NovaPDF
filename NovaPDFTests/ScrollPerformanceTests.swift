import PDFKit
import QuartzCore
import XCTest
@testable import NovaPDF

/// Reports timing diagnostics separately from deterministic state assertions.
final class ScrollPerformanceTests: XCTestCase {
    @MainActor func testLargeWindowScrollAtDisplayCadence() async throws { try await measure(.crisp) }
    @MainActor func testSmartDarkLargeWindowScrollAtDisplayCadence() async throws { try await measure(.smart) }

    @MainActor private func measure(_ theme: PaperTheme) async throws {
        let source = DocumentFixture.url()
        defer { try? FileManager.default.removeItem(at: source) }
        try DocumentFixture.write(to: source, pages: 1500)
        let document = WorkspaceDocument()
        defer { document.close() }
        document.fileURL = source
        try document.read(from: source, ofType: "PDF 文档")
        document.makeWindowControllers()
        let workspace = try XCTUnwrap(document.windowControllers.first as? WorkspaceWindow)
        let window = try XCTUnwrap(workspace.window)
        let view = workspace.pdf.view
        let old = workspace.pdf.presentation.theme
        defer { workspace.pdf.presentation.theme = old }
        workspace.pdf.presentation.theme = theme
        window.makeKeyAndOrderFront(nil)
        window.display()
        try await Task.sleep(for: .milliseconds(120))
        let scroll = try XCTUnwrap(view.documentView?.enclosingScrollView)
        if theme != .crisp {
            let id = workspace.pdf.session.record(for: try workspace.pdf.page(1)).id
            let deadline = Date().addingTimeInterval(12)
            while !view.themeLayer.hasFrame(for: id), Date() < deadline {
                try await Task.sleep(for: .milliseconds(20))
                window.displayIfNeeded()
            }
            XCTAssertTrue(view.themeLayer.hasFrame(for: id), "首个可见页应实际完成调色")
        }
        let maximum = window.screen?.maximumFramesPerSecond ?? 0
        guard maximum > 0 else { throw XCTSkip("需要连接屏幕以测量刷新回调") }
        for rate in Set([min(maximum, 60), min(maximum, 120)]).sorted() {
            view.go(to: try workspace.pdf.page(1))
            let first = try workspace.pdf.page(1), second = try workspace.pdf.page(2)
            func clipY(_ page: PDFPage) -> CGFloat {
                let box = view.convert(page.bounds(for: .cropBox), from: page)
                return scroll.contentView.convert(box, from: view).midY
            }
            let direction: CGFloat = clipY(second) > clipY(first) ? 1 : -1
            let sample = ScrollSample(scroll, window: window, rate: rate, direction: direction)
            let link = view.displayLink(target: sample, selector: #selector(ScrollSample.advance(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: Float(rate), maximum: Float(rate), preferred: Float(rate))
            link.add(to: .main, forMode: .common)
            let frameCount = rate * 3
            let deadline = Date().addingTimeInterval(8)
            while sample.times.count < frameCount && Date() < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            link.invalidate()
            guard sample.times.count >= frameCount else { throw XCTSkip("当前窗口没有持续收到屏幕刷新回调") }
            let center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
            let page = try XCTUnwrap(view.page(for: center, nearest: true))
            XCTAssertGreaterThan(try XCTUnwrap(workspace.pdf.number(of: page)), 1)
            print(theme.rawValue, sample.report)
        }
    }
}

@MainActor private final class ScrollSample: NSObject {
    let scroll: NSScrollView
    let window: NSWindow
    let direction: CGFloat
    let rate: Int
    var times = [Double]()
    var gaps = [Double]()
    private var previous: Double?

    init(_ scroll: NSScrollView, window: NSWindow, rate: Int, direction: CGFloat) {
        self.direction = direction
        self.scroll = scroll
        self.window = window
        self.rate = rate
    }

    @objc func advance(_ link: CADisplayLink) {
        let start = CACurrentMediaTime()
        if let previous { gaps.append((start - previous) * 1000) }
        previous = start
        let clip = scroll.contentView
        var target = clip.bounds
        target.origin.y += direction * 2400 / CGFloat(rate)
        clip.scroll(to: clip.constrainBoundsRect(target).origin)
        scroll.reflectScrolledClipView(clip)
        window.displayIfNeeded()
        times.append((CACurrentMediaTime() - start) * 1000)
    }

    var report: String {
        func percentile(_ values: [Double], _ fraction: Double) -> Double {
            values.sorted()[Int(ceil(Double(values.count) * fraction)) - 1]
        }
        let budget = 1000 / Double(rate)
        let missed = gaps.reduce(0) { $0 + max(0, Int(($1 / budget).rounded()) - 1) }
        let percent = 100 * Double(missed) / Double(gaps.count + missed)
        return String(format: "NovaPDF scroll %d Hz: work p95 %.2f ms, callback p50 %.2f / p95 %.2f ms, missed slots %.2f%%",
                      rate, percentile(times, 0.95), percentile(gaps, 0.50), percentile(gaps, 0.95), percent)
    }
}
