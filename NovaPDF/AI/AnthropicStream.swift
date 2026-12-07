import Foundation

enum AnthropicPayload {
    static func messages(_ history: [ChatMessage], vision: Bool) throws -> [[String: Any]] {
        var messages = [[String: Any]](), results = [[String: Any]]()
        func flush() {
            if !results.isEmpty { messages.append(["role": "user", "content": results]); results.removeAll() }
        }
        for message in history where message.role != "system" {
            if message.role == "tool" {
                var content = [ProviderPayload.text(message.content)]
                if vision, let jpeg = message.jpeg {
                    content.append(["type": "image", "source": ["type": "base64", "media_type": "image/jpeg",
                                                                  "data": jpeg.base64EncodedString()]])
                }
                results.append(["type": "tool_result", "tool_use_id": message.tool_call_id ?? "", "content": content])
                continue
            }
            flush()
            if let raw = message.anthropicBlocks {
                messages.append(["role": message.role, "content": try JSONSerialization.jsonObject(with: raw)])
                continue
            }
            var blocks = message.content.isEmpty ? [] : [ProviderPayload.text(message.content)]
            for call in message.tool_calls ?? [] {
                let input = try JSONSerialization.jsonObject(with: Data(call.function.arguments.utf8))
                blocks.append(["type": "tool_use", "id": call.id, "name": call.function.name, "input": input])
            }
            if !blocks.isEmpty { messages.append(["role": message.role, "content": blocks]) }
        }
        flush()
        return messages
    }
}

struct AnthropicStream {
    private var blocks = [Int: [String: Any]]()
    private var arguments = [Int: String]()
    private(set) var finished = false

    mutating func accept(_ line: String) throws -> (String, String)? {
        guard line.hasPrefix("data:"), !finished else { return nil }
        let data = Data(line.dropFirst(5).utf8)
        guard let event = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let index = event["index"] as? Int ?? -1
        switch event["type"] as? String {
        case "error": throw WorkspaceError("Anthropic 流式请求失败。")
        case "message_stop": finished = true
        case "content_block_start":
            if index >= 0, let block = event["content_block"] as? [String: Any] {
                blocks[index] = block
                return (block["text"] as? String ?? "", block["thinking"] as? String ?? "")
            }
        case "content_block_delta":
            guard var block = blocks[index], let delta = event["delta"] as? [String: Any] else { return nil }
            if let partial = delta["partial_json"] as? String { arguments[index, default: ""] += partial }
            for key in ["text", "thinking", "signature"] {
                if let value = delta[key] as? String { block[key] = (block[key] as? String ?? "") + value }
            }
            blocks[index] = block
            return (delta["text"] as? String ?? "", delta["thinking"] as? String ?? "")
        default: break
        }
        return nil
    }

    func message() throws -> ChatMessage {
        guard finished else { throw WorkspaceError("Anthropic 连接在响应完成前中断。") }
        var content = [[String: Any]](), calls = [ToolCall](), text = "", thoughts = ""
        for index in blocks.keys.sorted() {
            guard var block = blocks[index] else { continue }
            switch block["type"] as? String {
            case "text": text += block["text"] as? String ?? ""
            case "thinking": thoughts += block["thinking"] as? String ?? ""
            case "redacted_thinking": break
            case "tool_use":
                guard let id = block["id"] as? String, let name = block["name"] as? String else {
                    throw WorkspaceError("收到不完整的 Anthropic 工具调用。")
                }
                let parsed: Any
                if let partial = arguments[index] { parsed = try JSONSerialization.jsonObject(with: Data(partial.utf8)) }
                else { parsed = block["input"] ?? [:] as [String: String] }
                guard let input = parsed as? [String: Any], !id.isEmpty, !name.isEmpty, !calls.contains(where: { $0.id == id }) else {
                    throw WorkspaceError("Anthropic 工具参数无效。")
                }
                block["input"] = input
                let data = try JSONSerialization.data(withJSONObject: input)
                calls.append(.init(id: id, function: .init(name: name, arguments: String(decoding: data, as: UTF8.self))))
            default: continue
            }
            content.append(block)
        }
        var message = ChatMessage.assistant(text, thinking: thoughts, calls: calls)
        message.anthropicBlocks = try JSONSerialization.data(withJSONObject: content)
        return message
    }
}
