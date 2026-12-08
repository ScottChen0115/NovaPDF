# NovaPDF 3.0

[简体中文](README.md)

NovaPDF is a native macOS PDF reader and editor built with Swift 6, AppKit, SwiftUI, and PDFKit. Its Editorial Studio design brings reading, annotation, object editing, a page light table, permanent redaction, and offline batch OCR into one workspace. Connect DeepSeek, OpenAI, Anthropic, or a local Ollama model to use the document assistant with local hybrid search, clickable page citations, and approval for sharing page images.

## Install and run

NovaPDF requires **macOS 14.0 or later** and supports Apple Silicon and Intel Macs.

- **Install the app.** Download `NovaPDF-v3.0.0-macOS-Universal.dmg`, open it, and drag `NovaPDF.app` into Applications. If macOS blocks the first launch, check the download against the release checksum before approving it in System Settings → Privacy & Security. [GitHub Releases](https://github.com/ScottChen0115/NovaPDF/releases)
- **Build from source.** Open `NovaPDF.xcodeproj` in an Xcode version that supports Swift 6. Select the `NovaPDF` scheme and your Mac, then press ⌘R. The NovaPDF 3.0 guide opens on first launch.

```sh
xcodebuild -scheme NovaPDF -destination 'platform=macOS' build
xcodebuild -scheme NovaPDF -destination 'platform=macOS' test
```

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
| Command palette, including page jumps | ⌘K |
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
- The assistant can edit outlines, crop a range of pages, and preview text matches for redaction. Batch cropping and redaction marks require approval. Export the redacted copy manually from the canvas.

See the implementation and verification details in the [Phase 4 report](docs/architecture/phase4-status.md).

## License

NovaPDF is available under the [MIT License](LICENSE).
