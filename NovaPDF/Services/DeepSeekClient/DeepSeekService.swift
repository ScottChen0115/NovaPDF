import Foundation

struct FunctionCall: Codable, Equatable, Sendable {
    var name = ""
    var arguments = ""
}
struct ToolCall: Codable, Equatable, Sendable {
    var id = ""
    var type = "function"
    var function = FunctionCall()
}
struct ChatMessage: Codable, Sendable {
    var role: String
    var content: String
    var reasoning_content: String?
    var tool_calls: [ToolCall]?
    var tool_call_id: String?
    var jpeg: Data?
    var anthropicBlocks: Data?
    // Completed turns can omit reasoning in text-only requests. A later tool
    // request still needs the provider's exact bytes, including whitespace.
    private(set) var completedReasoning: String?
    enum CodingKeys: String, CodingKey { case role, content, reasoning_content, tool_calls, tool_call_id }

    mutating func finishReasoningTurn() {
        if let reasoning_content { completedReasoning = reasoning_content; self.reasoning_content = nil }
    }
    func forToolReplay() -> Self {
        guard role == "assistant", reasoning_content == nil else { return self }
        var copy = self
        copy.reasoning_content = completedReasoning ?? ""
        return copy
    }

    static func assistant(_ content: String, thinking: String, calls: [ToolCall]) -> Self {
        .init(role: "assistant", content: content, reasoning_content: thinking, tool_calls: calls.isEmpty ? nil : calls)
    }
}
struct StreamEvent: Decodable {
    struct Choice: Decodable {
        struct Delta: Decodable {
            struct Fragment: Decodable {
                struct Function: Decodable { let name: String?; let arguments: String? }
                let index: Int
                let id: String?
                let function: Function?
            }
            let content: String?
            let reasoning_content: String?
            let tool_calls: [Fragment]?
        }
        let delta: Delta
        let finish_reason: String?
    }
    let choices: [Choice]
}
struct StreamAssembly {
    var answer = ""
    var reasoning = ""
    private var pending: [Int: ToolCall] = [:]
    private(set) var finished = false

    // AsyncBytes.lines handles fragmented UTF-8 and network packet boundaries before this step.
    mutating func accept(_ line: String) throws -> (String, String)? {
        guard line.hasPrefix("data:"), !finished else { return nil }
        let data = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        if data == "[DONE]" { finished = true; return nil }
        guard let choice = try JSONDecoder().decode(StreamEvent.self, from: Data(data.utf8)).choices.first else { return nil }
        let text = choice.delta.content ?? ""
        let thought = choice.delta.reasoning_content ?? ""
        answer += text
        reasoning += thought
        for fragment in choice.delta.tool_calls ?? [] {
            guard fragment.index >= 0 else { throw WorkspaceError("工具调用索引无效。") }
            var call = pending[fragment.index, default: ToolCall()]
            call.id += fragment.id ?? ""
            call.function.name += fragment.function?.name ?? ""
            call.function.arguments += fragment.function?.arguments ?? ""
            pending[fragment.index] = call
        }
        if let reason = choice.finish_reason {
            guard ["stop", "tool_calls"].contains(reason) else { throw WorkspaceError("响应提前结束（\(reason)）。") }
            finished = true
        }
        return (text, thought)
    }
    func message() throws -> ChatMessage {
        guard finished else { throw WorkspaceError("连接在响应完成前中断。") }
        let calls = pending.sorted { $0.key < $1.key }.map(\.value)
        guard Set(calls.map(\.id)).count == calls.count, calls.allSatisfy({ !$0.id.isEmpty && !$0.function.name.isEmpty })
        else { throw WorkspaceError("收到不完整的工具调用。") }
        return .assistant(answer, thinking: reasoning, calls: calls)
    }
}

struct APIConfiguration: Sendable {
    let endpoint: URL
    let model: String
    let key: String
    let provider: LLMProviderKind
    let supportsVision: Bool
    var supportsThinking: Bool {
        provider.supportsThinkingField && (!providerExplicit || provider.models.contains(model))
    }
    private let providerExplicit: Bool

    init(base: String, model: String, key: String, provider: LLMProviderKind? = nil, vision: Bool = false) throws {
        let kind = provider ?? .deepSeek
        guard let url = URL(string: base.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(),
              scheme == "https" || (scheme == "http" && ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)),
              url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else {
            throw WorkspaceError("请输入有效的 HTTPS 接口地址（本地服务可使用 http://localhost）。")
        }
        guard !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw WorkspaceError("请输入模型标识。") }
        let local = ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
        guard !key.isEmpty || (!kind.requiresAPIKey && local) else { throw WorkspaceError("请在设置（⌘,）中添加 API 密钥。") }
        let trimmedPath = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let path = kind == .anthropic ? (trimmedPath.isEmpty ? "v1/messages" : "messages") : "chat/completions"
        self.endpoint = trimmedPath.hasSuffix(path) ? url : url.appendingPathComponent(path)
        self.provider = kind
        self.providerExplicit = provider != nil
        self.supportsVision = kind.supportsVision && vision
        self.key = key
        self.model = model
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct DeepSeekService {
    static func request(config: APIConfiguration, history: [ChatMessage], thinking: Bool, tools: [ToolSchema]?) throws -> URLRequest {
        var request = URLRequest(url: config.endpoint)
        request.httpMethod = "POST"
        if config.provider == .anthropic {
            request.setValue(config.key, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        } else if !config.key.isEmpty {
            request.setValue("Bearer \(config.key)", forHTTPHeaderField: "Authorization")
        }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 120
        request.httpBody = try ProviderPayload.encode(config, history: history, tools: tools, thinking: thinking)
        return request
    }
    static func stream(config: APIConfiguration, history: [ChatMessage], thinking: Bool, tools: [ToolSchema]?,
                       update: @MainActor @Sendable (String, String) -> Void) async throws -> ChatMessage {
        let request = try request(config: config, history: history, thinking: thinking, tools: tools)
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        return try await withTaskCancellationHandler {
            guard let http = response as? HTTPURLResponse else { throw WorkspaceError("服务器响应无效。") }
            guard (200..<300).contains(http.statusCode) else {
                var prefix = Data()
                for try await byte in bytes { prefix.append(byte); if prefix.count >= 2048 { break } }
                struct APIError: Decodable { struct Detail: Decodable { let message: String }; let error: Detail }
                let detail = (try? JSONDecoder().decode(APIError.self, from: prefix))?.error.message ?? "请求失败。"
                throw WorkspaceError("HTTP \(http.statusCode) · \(config.key.isEmpty ? detail : detail.replacingOccurrences(of: config.key, with: "••••"))")
            }
            var assembly = StreamAssembly()
            var anthropic = AnthropicStream()
            for try await line in bytes.lines {
                try Task.checkCancellation()
                let delta = try config.provider == .anthropic ? anthropic.accept(line) : assembly.accept(line)
                if let (text, thought) = delta, !text.isEmpty || !thought.isEmpty { await update(text, thought) }
                if assembly.finished || anthropic.finished { break }
            }
            try Task.checkCancellation()
            return try config.provider == .anthropic ? anthropic.message() : assembly.message()
        } onCancel: { session.invalidateAndCancel() }
    }
}

