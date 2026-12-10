import AppKit
import PDFKit
import XCTest
@testable import NovaPDF

final class OnboardingTests: XCTestCase {
    @MainActor func testHostBuildAndFieldGuideMatchFlagshipEdition() throws {
        let app = Bundle(for: ApplicationDelegate.self)
        XCTAssertEqual(app.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String, "4.0.0")
        XCTAssertEqual(app.object(forInfoDictionaryKey: "CFBundleVersion") as? String, "20")

        // Round-trip the actual generated PDF, including bookmarks; never open a user document.
        let file = try XCTUnwrap(FieldGuide.make().dataRepresentation())
        let guide = try XCTUnwrap(PDFDocument(data: file))
        XCTAssertEqual(guide.pageCount, 3)
        let outline = try XCTUnwrap(guide.outlineRoot)
        XCTAssertEqual(outline.numberOfChildren, 3)
        XCTAssertEqual(outline.child(at: 0)?.label, "纸上阅读 与编辑")
        let markers = ["原位AI", "画布Diff", "双文档语义比对"]
        for (index, marker) in markers.enumerated() {
            let page = try XCTUnwrap(guide.page(at: index))
            let extracted = try XCTUnwrap(page.string)
            let text = extracted.filter { !$0.isWhitespace }
            if !text.contains(marker) {
                // Store only the synthetic guide, with the exact native text for cross-OS diagnosis.
                let artifact = XCTAttachment(data: file, uniformTypeIdentifier: "com.adobe.pdf")
                artifact.name = "Generated field guide – missing workflow on page \(index + 1)"
                artifact.lifetime = .keepAlways
                add(artifact)
            }
            XCTAssertTrue(text.contains("4.0旗舰版"), "Missing edition on page \(index + 1)")
            XCTAssertTrue(text.contains(marker),
                          "Missing searchable workflow ‘\(marker)’ on page \(index + 1). PDFKit extracted: \(extracted)")
            XCTAssertTrue(page.annotations.isEmpty)
            XCTAssertTrue(outline.child(at: index)?.destination?.page === page)
        }
    }

    @MainActor func testCommandSlashOpensAndReusesTheActualHelpPanel() throws {
        let previous = (NSApp.mainMenu, NSApp.helpMenu, NSApp.windowsMenu)
        let delegate = ApplicationDelegate()
        delegate.installMenus()
        defer {
            NSApp.mainMenu = previous.0
            NSApp.helpMenu = previous.1
            NSApp.windowsMenu = previous.2
        }

        let help = try XCTUnwrap(NSApp.helpMenu)
        let item = try XCTUnwrap(help.item(withTitle: "快捷键列表"))
        XCTAssertTrue(NSApp.mainMenu?.items.contains { $0.submenu === help } == true)
        XCTAssertTrue(item.target === delegate)
        XCTAssertEqual(item.keyEquivalent, "/")
        XCTAssertEqual(item.keyEquivalentModifierMask, [.command])
        let trigger = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: 0, context: nil, characters: "/", charactersIgnoringModifiers: "/",
            isARepeat: false, keyCode: 44))
        XCTAssertTrue(help.performKeyEquivalent(with: trigger))
        let panel = try XCTUnwrap(NSApp.windows.first { $0.identifier == ShortcutReferenceController.panelID } as? NSPanel)
        defer { panel.close() }
        XCTAssertTrue(panel.isVisible)
        let surface = try XCTUnwrap(panel.contentView)
        surface.layoutSubtreeIfNeeded()
        panel.display()
        let bitmap = try XCTUnwrap(surface.bitmapImageRepForCachingDisplay(in: surface.bounds))
        surface.cacheDisplay(in: surface.bounds, to: bitmap)
        let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                      uniformTypeIdentifier: "public.png")
        attachment.name = "NovaPDF 4 – built-in keyboard reference"
        attachment.lifetime = .keepAlways
        add(attachment)

        panel.cancelOperation(nil)
        XCTAssertFalse(panel.isVisible)
        help.performActionForItem(at: help.index(of: item))
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(NSApp.windows.filter { $0.identifier == ShortcutReferenceController.panelID && $0.isVisible }.count, 1)
    }

    func testReferenceDistinguishesReviewFromEditAndMultiDocumentKeys() {
        let required: [(ShortcutChapter, Set<String>)] = [
            (.reading, ["⌘/", "⌃⌘D"]), (.editing, ["⌘S", "⌘Z"]),
            (.review, ["⌘Y", "⌘N", "⇧⌘Y", "⌥↑", "⌥↓"]),
            (.inline, ["⌘K", "⌘I", "⇧⌘P"]), (.project, ["⇧⌘O", "⌥⌘D", "@"])
        ]
        XCTAssertEqual(Set(required.map { $0.0 }), Set(ShortcutChapter.allCases))
        for (chapter, keys) in required {
            XCTAssertTrue(keys.isSubset(of: Set(chapter.rows.flatMap { $0.keys })), chapter.rawValue)
        }
    }
}
