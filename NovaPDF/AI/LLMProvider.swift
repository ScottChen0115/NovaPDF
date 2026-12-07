import Foundation

enum LLMProviderKind: String, CaseIterable, Identifiable, Sendable {
    case deepSeek, openAI, anthropic, openAICompatible, ollama
    var id: Self { self }
    var title: String {
        switch self {
        case .deepSeek: "DeepSeek"
        case .openAI: "OpenAI"
        case .anthropic: "Anthropic"
        case .openAICompatible: "OpenAI 兼容"
        case .ollama: "Ollama"
        }
    }
    var base: String {
        switch self {
        case .deepSeek: "https://api.deepseek.com"
        case .openAI: "https://api.openai.com/v1"
        case .anthropic: "https://api.anthropic.com/v1"
        case .openAICompatible: "https://openrouter.ai/api/v1"
        case .ollama: "http://localhost:11434/v1"
        }
    }
    var models: [String] {
        switch self {
        case .deepSeek: ["deepseek-flash", "deepseek-v4-pro", "deepseek-chat", "deepseek-reasoner"]
        case .openAI: ["gpt-4o", "gpt-4o-mini", "gpt-5"]
        case .anthropic: ["claude-sonnet-4-6", "claude-opus-4-6"]
        case .openAICompatible: ["openai/gpt-4o"]
        case .ollama: ["qwen3", "qwen3-vl", "llava"]
        }
    }
    var supportsThinkingField: Bool { self == .deepSeek }
    var supportsVision: Bool { self != .deepSeek }
    var requiresAPIKey: Bool { self != .ollama }
    func defaultVision(for model: String) -> Bool {
        guard supportsVision else { return false }
        let lower = model.lowercased()
        switch self {
        case .deepSeek: return false
        case .openAI: return lower.contains("gpt-4o") || lower.contains("gpt-5") || lower.contains("vision")
        case .anthropic: return lower.contains("claude-")
        case .openAICompatible: return lower.contains("gpt-4o") || lower.contains("gpt-5") || lower.contains("claude-") || lower.contains("gemini") || lower.contains("vision") || lower.contains("-vl")
        case .ollama: return lower.contains("-vl") || lower.contains("llava") || lower.contains("vision") || lower.contains("minicpm-v")
        }
    }
}

enum ProviderPayload {
    static func text(_ text: String) -> [String: Any] { ["type": "text", "text": text] }

    static func encode(_ config: APIConfiguration, history: [ChatMessage], tools: [ToolSchema]?, thinking: Bool) throws -> Data {
        let encoded = try JSONEncoder().encode(history)
        var messages = try JSONSerialization.jsonObject(with: encoded) as? [[String: Any]] ?? []
        var payload: [String: Any] = ["model": config.model, "stream": true]
        let schemas = try tools.map { try JSONSerialization.jsonObject(with: JSONEncoder().encode($0)) as? [[String: Any]] ?? [] }
        if config.provider == .anthropic {
            let system = history.filter { $0.role == "system" }.map(\.content).joined(separator: "\n\n")
            if !system.isEmpty { payload["system"] = system }
            payload["max_tokens"] = thinking ? 8192 : 4096
            if thinking && config.model.hasPrefix("claude-") {
                payload["thinking"] = config.model.contains("4-6") || config.model.contains("4.6")
                    ? ["type": "adaptive"] : ["type": "enabled", "budget_tokens": 2048]
            }
            payload["messages"] = try AnthropicPayload.messages(history, vision: config.supportsVision)
            if let schemas {
                payload["tools"] = schemas.compactMap { entry -> [String: Any]? in
                    guard var function = entry["function"] as? [String: Any] else { return nil }
                    function["input_schema"] = function.removeValue(forKey: "parameters")
                    return function
                }
            }
        } else {
            let deep = config.supportsThinking
            for i in messages.indices {
                messages[i].removeValue(forKey: "reasoning_content")
                if deep, tools != nil, history[i].role == "assistant" {
                    messages[i]["reasoning_content"] = history[i].forToolReplay().reasoning_content
                }
                if history[i].role == "assistant", !deep, history[i].content.isEmpty, history[i].tool_calls != nil {
                    messages[i]["content"] = NSNull()
                }
            }
            if deep { payload["thinking"] = ["type": thinking ? "enabled" : "disabled"] }
            if let schemas { payload["tools"] = schemas }
            if config.supportsVision {
                var expanded = [[String: Any]](), images = [[String: Any]]()
                func flush() {
                    if !images.isEmpty { expanded.append(["role": "user", "content": images]); images.removeAll() }
                }
                for (message, original) in zip(messages, history) {
                    if original.role != "tool" { flush() }
                    expanded.append(message)
                    if let jpeg = original.jpeg {
                        images.append(text(original.content))
                        images.append(["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + jpeg.base64EncodedString()]])
                    }
                }
                flush()
                messages = expanded
            }
            payload["messages"] = messages
        }
        return try JSONSerialization.data(withJSONObject: payload)
    }
}
