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
            let rawText = extracted.filter { !$0.isWhitespace }
            // PDFKit can encode the same visible CJK glyph as a Kangxi radical on macOS 15.
            // Compare all characters by their compatibility forms; never discard a non-space glyph.
            let text = rawText.precomposedStringWithCompatibilityMapping
            let query = marker.filter { !$0.isWhitespace }.precomposedStringWithCompatibilityMapping
            if !text.contains(query) {
                // Store only the synthetic guide, with the exact native text for cross-OS diagnosis.
                let artifact = XCTAttachment(data: file, uniformTypeIdentifier: "com.adobe.pdf")
                artifact.name = "Generated field guide – missing workflow on page \(index + 1)"
                artifact.lifetime = .keepAlways
                add(artifact)
            }
            XCTAssertTrue(rawText.contains("4.0旗舰版"), "Missing edition on page \(index + 1)")
            if index < 2 { XCTAssertTrue(rawText.contains(marker), "Ordinary workflow text on page \(index + 1)") }
            XCTAssertTrue(text.contains(query),
                          "Missing searchable workflow ‘\(marker)’ on page \(index + 1). PDFKit extracted: \(extracted)")
            XCTAssertTrue(page.annotations.isEmpty)
            XCTAssertTrue(outline.child(at: index)?.destination?.page === page)
        }
    }

    @MainActor func testTypingUnifiedChineseInFindSelectsTheOriginalThirdPageHeading() async throws {
        let file = try XCTUnwrap(FieldGuide.make().dataRepresentation())
        let document = try XCTUnwrap(PDFDocument(data: file))
        let pdf = PDFController(document: document, name: "Synthetic guide", undo: UndoManager())
        defer { pdf.closeSession() }
        let typed = "双文档语义比对"
        let page = try XCTUnwrap(document.page(at: 2))
        let pageText = try XCTUnwrap(page.string) as NSString

        // This is the same binding and task as the visible Find field, not PDFDocument.findString.
        pdf.openFind()
        pdf.query = typed
        await pdf.searchTask?.value
        XCTAssertNil(pdf.searchMessage)
        XCTAssertEqual(pdf.matches.count, 1, "Expected one literal heading; extracted page: \(pageText)")
        let selection = try XCTUnwrap(pdf.matches.first)
        pdf.revealMatch(0)
        XCTAssertEqual(selection.pages.count, 1)
        XCTAssertTrue(selection.pages.first === page)
        let selected = try XCTUnwrap(selection.string)
        XCTAssertEqual(selected.precomposedStringWithCompatibilityMapping, typed)
        var original = ""
        for index in 0..<selection.numberOfTextRanges(on: page) {
            let span = selection.range(at: index, on: page)
            guard span.location != NSNotFound, NSMaxRange(span) <= pageText.length else {
                return XCTFail("Find result was not in the original PDFKit page's UTF-16 coordinate space")
            }
            original += pageText.substring(with: span)
        }
        // PDFKit may include the synthetic end-of-line in range(at:on:)
        // even when selection.string and our literal regex match end at the last glyph.
        // Accept at most one line terminator, never whitespace inside/preceding the title.
        let native = original.precomposedStringWithCompatibilityMapping
        XCTAssertTrue([typed, typed + "\n", typed + "\r", typed + "\r\n"].contains(native),
                      "Unexpected native PDFKit selection boundary: \(String(reflecting: native))")
    }

    func testLiteralFindPreservesOriginalUTF16OffsetsAndExplicitRegexStaysExact() throws {
        let canonical = "双文档语义比对"
        let legacy = "双\u{2F42}档语义\u{2F50}对" // PDFKit on macOS 15: ⽂ (radical), ⽐ (radical)
        let prefix = "🧭："
        let text = prefix + legacy + "\n" + canonical + "\n双文档语义比队"
        let full = NSRange(text.startIndex..., in: text)
        let raw = text as NSString
        let size = (canonical as NSString).length
        let first = NSRange(location: (prefix as NSString).length, length: size)
        let second = NSRange(location: NSMaxRange(first) + 1, length: size)
        XCTAssertEqual(first.location, 3, "The compass is two UTF-16 code units")
        XCTAssertEqual(legacy.precomposedStringWithCompatibilityMapping, canonical)
        let literal = try SearchOptions().expression(canonical)
        let found = literal.matches(in: text, range: full).map(\.range)
        XCTAssertEqual(found, [first, second])
        XCTAssertEqual(found.map { raw.substring(with: $0) }, [legacy, canonical])

        let regex = SearchOptions(caseSensitive: true, wholeWord: false, regex: true)
        let exact = try regex.expression(NSRegularExpression.escapedPattern(for: canonical))
        XCTAssertEqual(exact.matches(in: text, range: full).map(\.range), [second])
        let exactLegacy = try regex.expression(NSRegularExpression.escapedPattern(for: legacy))
        XCTAssertEqual(exactLegacy.matches(in: text, range: full).map(\.range), [first])
        // Literal CJK search must not expand unrelated Unicode compatibility characters.
        let digit = try SearchOptions().expression("1")
        XCTAssertNil(digit.firstMatch(in: "①", range: NSRange(location: 0, length: 1)))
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
            (.review, ["⌘Y", "⌘⌫", "⌘N", "⇧⌘Y", "⌥↑", "⌥↓"]),
            (.inline, ["⌘K", "⌘I", "⇧⌘P"]), (.project, ["⇧⌘O", "⌥⌘D", "@"])
        ]
        XCTAssertEqual(Set(required.map { $0.0 }), Set(ShortcutChapter.allCases))
        for (chapter, keys) in required {
            XCTAssertTrue(keys.isSubset(of: Set(chapter.rows.flatMap { $0.keys })), chapter.rawValue)
        }
    }
}
