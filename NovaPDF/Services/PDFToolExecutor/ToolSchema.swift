import Foundation

struct ToolSchema: Encodable, Sendable {
    struct ItemType: Encodable {
        let type: String
        var properties: [String: ItemProperty]?
        var required: [String]?
        var additionalProperties: Bool?
    }
    struct ItemProperty: Encodable {
        let type: String
        let description: String
        var values: [String]?
        enum CodingKeys: String, CodingKey { case type, description, values = "enum" }
    }
    struct Property: Encodable {
        let type: String
        let description: String
        var values: [String]?
        var items: ItemType?
        enum CodingKeys: String, CodingKey { case type, description, values = "enum", items }
        init(_ type: String, _ description: String, values: [String]? = nil, items: ItemType? = nil) {
            self.type = type; self.description = description; self.values = values; self.items = items
        }
    }
    struct Parameters: Encodable {
        let type = "object"
        let properties: [String: Property]
        let required: [String]
        let additionalProperties = false
    }
    struct Function: Encodable { let name: String; let description: String; let parameters: Parameters }
    let type = "function"
    let function: Function
    init(_ name: String, _ purpose: String, _ properties: [String: Property] = [:], optional: Set<String> = []) {
        function = .init(name: name, description: purpose, parameters: .init(properties: properties,
            required: properties.keys.filter { !optional.contains($0) }.sorted()))
    }
    static let catalog: [Self] = [
        .init("remove_annotations", "Propose removing matching PDF comments/markups requested by the user.", [
            "page_number": .init("integer", "One-based page, or 0 for the entire document."),
            "filter_type_or_text": .init("string", "all, a markup type, a color and type such as yellow highlight, or literal comment/passage text.")]),
        .init("replace_pdf_text", "Propose replacing visible text. The user must accept the resulting staged canvas changes.", [
            "page_number": .init("integer", "One-based page when searching one page."), "target_text": .init("string","Exact phrase to replace."),
            "new_text": .init("string","Replacement text."), "apply_all_pages": .init("boolean","Search the entire document.")]),
        .init("apply_watermark", "Propose setting or removing the document watermark on every page.", [
            "text": .init("string","Watermark text."), "opacity": .init("number","Opacity from 0 through 1."),
            "rotation": .init("number","Counterclockwise angle in degrees."), "remove": .init("boolean","True to remove the watermark.")]),
        .init("set_header_footer", "Propose setting or removing editable page headers and footers.", [
            "header": .init("string","Header template. Supports {page} and {total}."), "footer": .init("string","Footer template."),
            "remove": .init("boolean","True to remove the headers and footers.")]),
        .init("run_ocr_on_pages", "Recognize scanned page text locally with Apple Vision.", [
            "start_page": .init("integer","First page, one-based."), "end_page": .init("integer","Inclusive last page; at most five consecutive pages.")]),
        .init("get_pdf_overview", "Get the filename, visible page, page count and outline tree."),
        .init("read_page_text", "Read text with paragraph breaks from up to five consecutive pages.", [
            "start_page": .init("integer", "First page, numbered from 1."),
            "end_page": .init("integer", "Last page, inclusive, at most start_page + 4.")]),
        .init("search_in_pdf", "Find a literal phrase across the document and return pages and snippets.", [
            "query": .init("string", "Nonempty search text.")]),
        .init("jump_to_page", "Navigate to a page.", ["page_number": .init("integer", "One-based page number.")]),
        .init("highlight_passage", "Propose a highlight and optional comment for the user to review.", [
            "page_number": .init("integer", "One-based page number."), "exact_quote": .init("string", "Verbatim text from the page."),
            "color": .init("string", "Highlight color.", values: ["yellow", "mint", "sky", "rose", "lavender"]),
            "comment": .init("string", "Optional annotation comment.")], optional: ["comment"]),
        .init("add_page_note", "Propose a sticky note. Use visual_crop for the visible rotated page; omitting coordinate_space preserves legacy media-box ratios.", [
            "page_number": .init("integer", "One-based page number."), "x_ratio": .init("number", "0 at left, 1 at right."),
            "y_ratio": .init("number", "visual_crop: 0 at top, 1 at bottom. Legacy: 0 at bottom."),
            "coordinate_space": .init("string", "Choose visual_crop for new notes.", values: ["visual_crop", "legacy_media"]),
            "note_text": .init("string", "Text to put in the note.")], optional: ["coordinate_space"]),
        .init("organize_pages", "Stage rotation, movement, or deletion of specified pages. Deletion requires additional user confirmation.", [
            "operation": .init("string", "Page operation.", values: ["rotate_cw", "rotate_ccw", "move", "delete"]),
            "page_numbers": .init("array", "Distinct one-based page numbers, kept in document order.", items: .init(type: "integer")),
            "destination_page": .init("integer", "For move only: final one-based index of the first moved page.")], optional: ["destination_page"])
    ]

    func decode(_ arguments: String) throws -> ToolArguments {
        let data = Data(arguments.utf8)
        let rules = function.parameters
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys).isSubset(of: rules.properties.keys), Set(rules.required).isSubset(of: object.keys) else {
            throw WorkspaceError("\(function.name) 的参数缺失或不受支持。")
        }
        for (key, value) in object {
            guard !(value is NSNull) else { throw WorkspaceError("参数 \(key) 不能为空。") }
            if let options = rules.properties[key]?.values, !options.contains(value as? String ?? "") {
                throw WorkspaceError("参数 \(key) 的值无效。")
            }
        }
        return try JSONDecoder().decode(ToolArguments.self, from: data)
    }
}
struct ProposedDocumentEdit: Decodable {
    let kind: String
    let page_number: Int
    let exact_quote: String
    let new_text: String?
    let comment: String?
    let color: String?
    let rationale: String?
}
struct ToolArguments: Decodable {
    var format: String?
    var table_number: Int?
    var document_names: [String]?
    var row_offset: Int?
    var edits: [ProposedDocumentEdit]?
    var top_k: Int?
    var page_range: String?
    var visual_crop: [Double]?
    var path: [Int]?
    var regex: Bool?
    var insets: [Double]?
    var filter_type_or_text: String?
    var target_text: String?
    var new_text: String?
    var apply_all_pages: Bool?
    var text: String?
    var opacity: Double?
    var rotation: Double?
    var remove: Bool?
    var header: String?
    var footer: String?
    var page_number: Int?
    var start_page: Int?
    var end_page: Int?
    var query: String?
    var exact_quote: String?
    var color: String?
    var comment: String?
    var coordinate_space: String?
    var x_ratio: Double?
    var y_ratio: Double?
    var note_text: String?
    var operation: String?
    var page_numbers: [Int]?
    var destination_page: Int?
}

