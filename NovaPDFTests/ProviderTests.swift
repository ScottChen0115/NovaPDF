import XCTest
@testable import NovaPDF

final class ProviderTests: XCTestCase {
    private func payload(_ config: APIConfiguration, _ history: [ChatMessage]) throws -> [String: Any] {
        let request = try DeepSeekService.request(config: config, history: history, thinking: true, tools: ToolSchema.available(for: config))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
    }

    func testProviderSpecificEnvelopesAndLocalAnonymousConnection() throws {
        for kind in LLMProviderKind.allCases {
            let config = try APIConfiguration(base: kind.base, model: kind.models[0], key: kind == .ollama ? "" : "test", provider: kind)
            let body = try payload(config, [.init(role: "user", content: "question"), .assistant("answer", thinking: " exact\n", calls: [])])
            let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
            XCTAssertEqual(messages.last?["reasoning_content"] as? String, kind == .deepSeek ? " exact\n" : nil)
            if kind != .anthropic { XCTAssertEqual(body["thinking"] != nil, kind == .deepSeek) }
            let request = try DeepSeekService.request(config: config, history: [], thinking: false, tools: nil)
            if kind == .ollama { XCTAssertNil(request.value(forHTTPHeaderField: "Authorization")) }
            if kind == .anthropic {
                XCTAssertEqual(config.endpoint.path, "/v1/messages")
                XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "test")
            }
        }
        XCTAssertThrowsError(try APIConfiguration(base: "https://example.invalid", model: "qwen3", key: "", provider: .ollama))
        XCTAssertNoThrow(try APIConfiguration(base: "http://[::1]:11434/v1", model: "qwen3", key: "", provider: .ollama))
        let legacy = try APIConfiguration(base: LLMProviderKind.deepSeek.base, model: "legacy-model", key: "test", provider: .deepSeek)
        XCTAssertNil(try payload(legacy, [])["thinking"])
    }

    func testAnthropicStreamingReplaysSignatureAndToolResultImage() throws {
        var stream = AnthropicStream()
        for line in [
            #"data: {"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}"#,
            #"data: {"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"  thought\n"}}"#,
            #"data: {"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"signed"}}"#,
            #"data: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"t1","name":"inspect_page_visual","input":{}}}"#,
            #"data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"page_"}}"#,
            #"data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"number\":2}"}}"#,
            #"data: {"type":"message_stop"}"#
        ] { _ = try stream.accept(line) }
        let response = try stream.message()
        XCTAssertEqual(response.tool_calls?.first?.function.arguments, #"{"page_number":2}"#)
        let config = try APIConfiguration(base: "https://api.anthropic.com", model: "claude-sonnet-4-6", key: "test", provider: .anthropic, vision: true)
        let history: [ChatMessage] = [.init(role: "user", content: "question"), response,
            .init(role: "tool", content: "Page 2", tool_call_id: "t1", jpeg: Data([1, 2]))]
        let messages = try XCTUnwrap(try payload(config, history)["messages"] as? [[String: Any]])
        XCTAssertEqual(config.endpoint.path, "/v1/messages")
        let assistant = try XCTUnwrap(messages[1]["content"] as? [[String: Any]])
        XCTAssertEqual(assistant.first?["signature"] as? String, "signed")
        XCTAssertEqual(assistant.first?["thinking"] as? String, "  thought\n")
        let result = try XCTUnwrap((messages[2]["content"] as? [[String: Any]])?.first)
        XCTAssertEqual(result["tool_use_id"] as? String, "t1")
        XCTAssertEqual((result["content"] as? [[String: Any]])?.last?["type"] as? String, "image")
    }

    func testDefaultVisionAndApprovalSemantics() {
        XCTAssertTrue(LLMProviderKind.openAI.defaultVision(for: "gpt-4o"))
        XCTAssertTrue(LLMProviderKind.anthropic.defaultVision(for: "claude-sonnet-4-6"))
        XCTAssertTrue(LLMProviderKind.ollama.defaultVision(for: "qwen3-vl"))
        XCTAssertFalse(LLMProviderKind.ollama.defaultVision(for: "qwen3"))
        XCTAssertFalse(LLMProviderKind.deepSeek.defaultVision(for: "deepseek-chat"))

        XCTAssertTrue(PendingApproval.deletePages([1]).isDestructive)
        XCTAssertFalse(PendingApproval.sharePageImage(page: 1, region: false, host: "api.openai.com").isDestructive)
        XCTAssertFalse(PendingApproval.markRedactions(pattern: "secret", matchCount: 2).isDestructive)
        XCTAssertFalse(PendingApproval.cropPages(pages: [1, 2], insets: nil).isDestructive)
    }
}
