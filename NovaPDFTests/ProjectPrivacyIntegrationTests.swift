import PDFKit
import SwiftUI
import XCTest
@testable import NovaPDF

final class ProjectPrivacyIntegrationTests: XCTestCase {
    @MainActor private func open(_ url: URL) throws -> PDFController {
        let (doc, lease) = try DocumentFileStore.open(url)
        let pdf = PDFController(document: doc, name: url.lastPathComponent, undo: UndoManager(), lease: lease)
        pdf.sourceURL = { url }
        pdf.session.workspaceStore = WorkspaceStore(url: nil)
        return pdf
    }

    @MainActor func testCannotRemountPrimaryOriginalToBypassAnUnsavedPrivacyMark() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let rootURL = folder.appendingPathComponent("Active.pdf")
        let cloneURL = folder.appendingPathComponent("Copy of active.pdf")
        let data = RawLayoutFixture.data(streams: [RawLayoutFixture.textPage([(55, 620, 15, "Synthetic personal value")])])
        try data.write(to: rootURL)
        try data.write(to: cloneURL)
        let pdf = try open(rootURL)
        defer { pdf.closeSession() }
        _ = try pdf.markRedactions(matching: "Synthetic personal value")
        for candidate in [rootURL, cloneURL] {
            do {
                _ = try await pdf.project.attach(candidate)
                XCTFail("An original source of the active redacted PDF was remounted")
            } catch { XCTAssertTrue(pdf.project.documents.isEmpty) }
        }
    }

    @MainActor func testLinkedAnnotationMentionUsesOnlyVisibleSafeValuesAndPublicAlias() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("unshared-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let primaryURL = folder.appendingPathComponent("Study.pdf")
        try RawLayoutFixture.data(streams: [RawLayoutFixture.textPage([(55, 620, 14, "The primary document")])]).write(to: primaryURL)
        let associatedURL = folder.appendingPathComponent("Related [p.9].pdf")
        let annotations = """
        /Annots [
          << /Type /Annot /Subtype /Text /Rect [88 410 110 432] /Contents (VISIBLE_NOTE_271) >>
          << /Type /Annot /Subtype /Text /Rect [250 390 272 412] /Contents (MASKED_NOTE_419) >>
          << /Type /Annot /Subtype /Square /Rect [245 375 280 427] /NovaRole (redaction) >>
          << /Type /Annot /Subtype /Text /Rect [570 385 592 407] /Contents (OUTSIDE_NOTE_817) >>
        ]
        """
        try RawLayoutFixture.data(streams: [RawLayoutFixture.textPage([(55, 620, 14, "The associated document")])],
                                  boxes: "/MediaBox [0 0 612 792] /CropBox [30 30 580 760]",
                                  annotations: [0: annotations]).write(to: associatedURL)
        let pdf = try open(primaryURL)
        defer { pdf.closeSession() }
        let link = try await pdf.project.attach(associatedURL)
        pdf.project.select(link.id)
        let mention = WorkspaceMention(documentID: link.id, scope: .annotations, title: "全部批注")
        let payload = try await ContextGraph(pdf: pdf).message(mentions: [mention], activeID: link.id)
        let text = try XCTUnwrap(payload)
        XCTAssertTrue(text.contains("VISIBLE_NOTE_271"))
        XCTAssertTrue(text.contains("已脱敏"))
        XCTAssertFalse(text.contains("MASKED_NOTE_419"))
        XCTAssertFalse(text.contains("OUTSIDE_NOTE_817"))
        XCTAssertFalse(text.contains(folder.lastPathComponent))
        XCTAssertFalse(text.contains("[p.9]"))
        XCTAssertTrue(text.contains(link.displayName))
    }
    @MainActor func testCompareEntryShowsTwoDistinctReadersAndLosesAuthorizationOnDetach() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let base = folder.appendingPathComponent("Original.pdf")
        let revision = folder.appendingPathComponent("Revised.pdf")
        try RawLayoutFixture.data(streams: [RawLayoutFixture.textPage([(54, 600, 14, "Payment must be made within five days.")])]).write(to: base)
        try RawLayoutFixture.data(streams: [RawLayoutFixture.textPage([(54, 600, 14, "Payment must be made within ten days.")])]).write(to: revision)
        let pdf = try open(base)
        defer { pdf.closeSession() }
        let linked = try await pdf.project.attach(revision)
        pdf.beginComparison(with: linked)
        let comparison = try XCTUnwrap(pdf.comparison)
        await comparison.start()
        let result = try XCTUnwrap(comparison.result, comparison.failure ?? "No comparison result")
        XCTAssertEqual(result.count(.modified), 1)
        XCTAssertNotNil(comparison.riskPrompt())

        let host = NSHostingController(rootView: DocumentCompareView(comparison: comparison) { _ in
            XCTFail("A model should not be contacted when displaying the comparison")
        })
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1040, height: 710),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.close() }
        host.view.layoutSubtreeIfNeeded()
        window.display()
        func readers(_ node: NSView) -> [PDFView] {
            (node as? PDFView).map { [$0] } ?? node.subviews.flatMap(readers)
        }
        let displayed = readers(host.view).compactMap(\.document)
        XCTAssertEqual(displayed.count, 2)
        XCTAssertTrue(displayed.contains { $0 === comparison.left.document })
        XCTAssertTrue(displayed.contains { $0 === comparison.right.document })
        let bitmap = try XCTUnwrap(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
        host.view.cacheDisplay(in: host.view.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let artifact = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        artifact.name = "Synthetic contract – dual native PDF readers"
        artifact.lifetime = .keepAlways
        add(artifact)

        pdf.project.remove(linked.id)
        XCTAssertFalse(comparison.isCurrent)
        XCTAssertNil(comparison.riskPrompt())
    }

}
