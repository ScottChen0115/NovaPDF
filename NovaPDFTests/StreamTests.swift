import XCTest
@testable import NovaPDF

final class StreamTests: XCTestCase {
    func testInterleavedCallsPreserveArgumentsAndThinking() throws {
        var stream = StreamAssembly()
        let lines = [
            #": keepalive"#,
            #"data: {"choices":[{"delta":{"reasoning_content":"  first\n"}}]}"#,
            #"data: {"choices":[{"delta":{"content":"Looking","tool_calls":[{"index":1,"id":"two","function":{"name":"jump_","arguments":"{\"page_"}},{"index":0,"id":"one","function":{"name":"get_pdf_overview","arguments":"{"}}]}}]}"#,
            #"data: {"choices":[{"delta":{"reasoning_content":"第二 ","tool_calls":[{"index":0,"function":{"arguments":"}"}},{"index":1,"function":{"name":"to_page","arguments":"number\":2}"}}]},"finish_reason":"tool_calls"}]}"#
        ]
        for line in lines { _ = try stream.accept(line) }
        let message = try stream.message()
        XCTAssertEqual(message.content, "Looking")
        XCTAssertEqual(message.reasoning_content, "  first\n第二 ")
        XCTAssertEqual(message.tool_calls?.map(\.id), ["one", "two"])
        XCTAssertEqual(message.tool_calls?.last?.function, FunctionCall(name: "jump_to_page", arguments: #"{"page_number":2}"#))
    }
    func testDoneAndTruncatedStreams() throws {
        var stream = StreamAssembly()
        _ = try stream.accept(#"data: {"choices":[{"delta":{"content":"done"}}]}"#)
        XCTAssertThrowsError(try stream.message())
        _ = try stream.accept("data: [DONE]")
        XCTAssertEqual(try stream.message().reasoning_content, "")
        var truncated = StreamAssembly()
        XCTAssertThrowsError(try truncated.accept(#"data: {"choices":[{"delta":{},"finish_reason":"length"}]}"#))
    }
    func testRequestReplaysEveryAssistantIncludingPlainAnswers() throws {
        let calls = [ToolCall(id: "abc", function: .init(name: "get_pdf_overview", arguments: "{}"))]
        let history: [ChatMessage] = [.assistant("Answer", thinking: " first\n", calls: []),
                                      .assistant("", thinking: "第二 ", calls: calls),
                                      .init(role: "tool", content: "3 pages", tool_call_id: "abc")]
        let config = try APIConfiguration(base: "https://example.invalid/v1", model: "custom", key: UUID().uuidString)
        for thinking in [true, false] {
            let request = try DeepSeekService.request(config: config, history: history, thinking: thinking, tools: ToolSchema.catalog)
            XCTAssertEqual(request.url?.path, "/v1/chat/completions")
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
            let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
            XCTAssertEqual(messages.compactMap { $0["reasoning_content"] as? String }, [" first\n", "第二 "])
            XCTAssertEqual((body["thinking"] as? [String: String])?["type"], thinking ? "enabled" : "disabled")
            XCTAssertEqual(messages.last?["tool_call_id"] as? String, "abc")
            for key in ["temperature", "top_p", "presence_penalty", "frequency_penalty"] { XCTAssertNil(body[key]) }
            XCTAssertEqual((body["tools"] as? [Any])?.count, 12)
        }
    }
    func testSchemaRejectsExtraAndMistypedParameters() throws {
        let tool = try XCTUnwrap(ToolSchema.catalog.first { $0.function.name == "jump_to_page" })
        for json in ["{}",#"{"page_number":true}"#,#"{"page_number":1,"path":"unexpected"}"#,#"{"page_number":null}"#] {
            XCTAssertThrowsError(try tool.decode(json))
        }
    }
    func testAPIConfigurationLoopbackAndEndpointNormalization() throws {
        let local = try APIConfiguration(base: "http://127.0.0.1:11434/v1", model: "qwen", key: "local")
        XCTAssertEqual(local.endpoint.absoluteString, "http://127.0.0.1:11434/v1/chat/completions")
        let full = try APIConfiguration(base: "https://api.deepseek.com/chat/completions", model: "deepseek-chat", key: "k")
        XCTAssertEqual(full.endpoint.absoluteString, "https://api.deepseek.com/chat/completions")
        XCTAssertThrowsError(try APIConfiguration(base: "http://example.invalid/v1", model: "m", key: "k"))
    }
}

