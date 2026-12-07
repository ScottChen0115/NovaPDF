import Foundation

extension ToolSchema {
    static let vision = Self("inspect_page_visual", "Inspect a page or diagram as an image after user approval. Crop ratios are relative to visible page, top-left origin.", [
        "page_number": .init("integer", "One-based page."),
        "visual_crop": .init("array", "Optional x, y, width, height ratios in 0...1.", items: .init(type: "number"))
    ], optional: ["visual_crop"])

    static let knowledgeTools: [Self] = [
        .init("semantic_search_pdf", "Find relevant passages using local lexical and semantic search.", [
            "query": .init("string", "Search question or terms."), "top_k": .init("integer", "1–12, defaults to 6."),
            "page_range": .init("string", "Optional one-based range, e.g. 1-30, 45.")
        ], optional: ["top_k", "page_range"]),
        .init("mark_redactions", "Preview and request approval to mark sensitive text. Does not export.", [
            "query": .init("string", "Literal text or regular expression."),
            "regex": .init("boolean", "Treat query as a regular expression.")
        ], optional: ["regex"]),
        .init("edit_outline", "Change bookmarks. Get the outline first for zero-based path indices.", [
            "operation": .init("string", "Bookmark operation.", values: ["add", "rename", "delete"]),
            "path": .init("array", "Zero-based nested indices; for add, indicates optional parent.", items: .init(type: "integer")),
            "text": .init("string", "New bookmark title."), "page_number": .init("integer", "Destination page for add.")
        ], optional: ["path", "text", "page_number"]),
        .init("crop_pages", "Crop pages by points from visual edges or reset the visible page bounds.", [
            "page_range": .init("string", "One-based page range."),
            "operation": .init("string", "Apply insets or reset.", values: ["apply", "reset"]),
            "insets": .init("array", "Points from top, bottom, left, right (for apply).", items: .init(type: "number"))
        ], optional: ["insets"])
    ]

    static func available(for configuration: APIConfiguration) -> [Self] {
        catalog + knowledgeTools + (configuration.supportsVision ? [vision] : [])
    }
}
