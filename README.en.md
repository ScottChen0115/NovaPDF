# NovaPDF 4.0

[简体中文](README.md)

NovaPDF is a native macOS PDF reader and editor built with Swift 6, AppKit, SwiftUI, and PDFKit. Its Editorial Studio design brings reading, annotation, object editing, a page light table, permanent redaction, and offline batch OCR into one workspace. Connect DeepSeek, OpenAI, Anthropic, or a local Ollama model to use the document assistant with local hybrid search, clickable page citations, and approval for sharing page images.

## Install and run

NovaPDF requires **macOS 14.0 or later** and supports Apple Silicon and Intel Macs.

- **This branch is source-only.** Check out `phase-v4/cursor-for-pdf` for 4.0. The branch does not publish a 4.0 DMG or tag. [Existing releases](https://github.com/ScottChen0115/NovaPDF/releases) are separate.
- **Build from source.** Open `NovaPDF.xcodeproj` in an Xcode version that supports Swift 6. Select the `NovaPDF` scheme and your Mac, then press ⌘R. The NovaPDF 4.0 guide opens on first launch.

```sh
xcodebuild -scheme NovaPDF -destination 'platform=macOS' build
xcodebuild -scheme NovaPDF -destination 'platform=macOS' test
```

## Start with a real edit

Select text and press **⌘K** (or **⌘I**) to request a rewrite from your configured provider. The red line and green preview belong to the view, not the PDF. **⌘Y** accepts one proposal, **⌘⌫** rejects it (the earlier ⌘N shortcut also works during review), and **⇧⌘Y** accepts a batch in one undo transaction. With no selection, ⌘K opens the command palette; ⇧⌘P opens it directly. Double-click with the original-text tool to edit a whole paragraph.

- **Read together:** ⇧⌘O attaches read-only PDFs; tabs and a second pane preserve the original document's edit and save target. Each tab keeps its own conversation in memory. Switch back to pick up where you left off, or use @ to select documents, page ranges, sections, tables or annotations. Document-qualified citations open the named source.
- **Compare revisions:** ⌥⌘D opens a two-reader view with paragraph and word differences, source locations, filters, and explicit Markdown export.
- **Extract evidence:** hover over a detected table for Markdown, CSV or interpretation. The assistant offers academic, contract, financial cross-check and privacy review workflows. Layout, extraction, comparison and candidate detection work locally. A configured provider is necessary for model-generated prose.
- **Protect the original:** applying a privacy mark clears earlier model context across the workspace. The local scan report, which describes findings without their raw values, stays visible for review and export. Marks do not destroy source text: use the separate verified redacted-copy export before sharing. Settings can clear the local SQLite index and stored conversation history.

See the [4.0 architecture and measurement report](docs/architecture/phase5-novapdf-4.0-status.md) for benchmark scope, limits and security boundaries.

## Read and edit

- Choose Read, Edit, Annotate, or Pages in the window toolbar. Editing tools float above the active canvas. Preview watermarks, headers, and footers as you adjust them. Press Esc to discard the preview or apply the change and use ⌘Z to undo it in one step.
- Click the zoom percentage to choose a reading layout and paper appearance. Themes include Original, Sepia, Dusk, and Smart Dark. Photos and color annotations retain their original colors. Scans and pages with complex transparency may display in their original colors, with a manual option to apply the theme. Printing, saving, OCR, and flattened export use the document's original colors.
- Use split view to see two locations in the same document. Switch between side-by-side and stacked panes from the command palette. Each pane has independent navigation, zoom, and search. Both panes share annotations and undo history.
- Drag either sidebar divider to resize its pane or double-click to restore its default width. Editable objects such as text boxes, shapes, lines, arrows, ink, stamps, and notes support dragging, snapping guides, Option-drag duplication, copy and paste, and stacking controls in the context menu. Objects have eight resize handles, except for fixed-size note icons. Click a highlighted link to open it or Option-click to select the highlight.
- Open the page light table from the grid button in the Pages toolbar. Crop the current page, selected pages, odd or even pages, or the whole document. Split a PDF by page range or top-level outline section, and add bookmarks from the outline sidebar. The signature panel includes a local AES-GCM encrypted library and square and round stamp templates.
- Choose **File → Open in Compatibility Reading Mode** to view a file on disk in a separate PDFKit window.
- A normal save preserves editable overlays, so the original text may still be extractable. To permanently remove sensitive content, mark redactions on the canvas or in Find, then export a redacted copy. NovaPDF rasterizes and verifies marked pages through a separate reading path. Unmarked pages retain vector content and selectable text. You can also flatten the entire document when needed.

## Keyboard shortcuts

| Action | Shortcut |
|---|---|
| Open, save, save as | ⌘O, ⌘S, ⇧⌘S |
| Command palette, including page jumps | ⇧⌘P (also ⌘K without a text selection) |
| Inline rewrite / shortcut guide | ⌘K or ⌘I with a text selection / ⌘/ |
| Link a reference PDF / compare versions | ⇧⌘O / ⌥⌘D |
| Find, next match, previous match | ⌘F, ⌘G, ⇧⌘G |
| Toggle split view, full screen | ⌃⌘D, ⌃⌘F |
| Zoom in, zoom out, actual size, fit page | ⌘+, ⌘−, ⌘0, ⌘9 |
| Navigation sidebar, document assistant | ⌃⌘S, ⇧⌘A |
| Pointer, highlight, underline, text, note | V, H, U, T, N |
| Rectangle, pen, annotation eraser | R, P, E |
| Pan the canvas | Hold Space and drag |
| Export a flattened copy | ⇧⌥⌘S |

Single-key tool shortcuts work when the canvas has focus. Find supports whole words, case sensitivity, and regular expressions. The command palette accepts Chinese, English, and common pinyin abbreviations, such as `sy` for watermarks and `ah` for the Dusk theme.

## Document assistant

Open Settings with ⌘, and enter an endpoint, model, and API key. macOS Keychain stores credentials by endpoint. Select a passage to explain, translate, summarize, or ask a question about it. The answer appears next to the selection. Pin it as a note to add it to the PDF with undo support, or continue the conversation in the assistant sidebar with the passage and exchange attached.

The sidebar shows the current model. Press Return to send or ⇧Return for a new line. While composing with an input method, Return confirms the candidate. The selection card sends the selected text and question to your configured endpoint. The sidebar assistant can also call document tools in response to your requests.

The project reports cover [the editing workbench and redaction](docs/architecture/phase3-status.md), [the native workspace](docs/architecture/phase2-status.md), and [document handling](docs/architecture/phase1-status.md).

## AI integration

- In Settings, choose DeepSeek, OpenAI, Anthropic, an OpenAI-compatible endpoint, or Ollama, then test the connection. A local Ollama server can use an empty API key.
- The assistant can retrieve passages locally using keyword and semantic search. Click a page citation in a response to find the source on the canvas. Export the conversation as Markdown.
- With an image-capable model enabled, the assistant can request a full page or a cropped region. NovaPDF shows the destination and asks for confirmation before sending each image.
- Choose **Edit → Batch OCR** to recognize the current page, a page range, or scanned pages across the document. Recognition runs locally, can be canceled, and adds an undoable text layer.
- The assistant proposes outline, annotation, crop, and redaction changes. Review them on the canvas before accepting. Exporting a truly redacted copy is a separate manual action.

See the implementation and verification details in the [Phase 4 report](docs/architecture/phase4-status.md).

## License

NovaPDF is available under the [MIT License](LICENSE).
