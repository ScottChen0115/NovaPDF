import SwiftUI

extension Notification.Name {
    static let workspaceCacheCleared = Self("NovaPDF.WorkspaceCacheCleared")
}

enum APISettings {
    static let models = LLMProviderKind.deepSeek.models
    static var provider: LLMProviderKind {
        LLMProviderKind(rawValue: UserDefaults.standard.string(forKey: "apiProvider") ?? "") ?? .deepSeek
    }
    static var vision: Bool { UserDefaults.standard.bool(forKey: "apiVision") }
    static var base: String { UserDefaults.standard.string(forKey: "apiBase") ?? provider.base }
    static var model: String { UserDefaults.standard.string(forKey: "apiModel") ?? provider.models[0] }
    static func current() throws -> APIConfiguration {
        try APIConfiguration(base: base, model: model, key: KeychainManager.read(base: base), provider: provider, vision: vision)
    }
    static func isMissingCredentialError(_ message: String?) -> Bool {
        guard let message, !message.isEmpty else { return false }
        return message.contains("API 密钥") || message.contains("设置（⌘,）")
    }
    static func persist(provider: LLMProviderKind, base: String, model: String, key: String, vision: Bool) throws {
        _ = try APIConfiguration(base: base, model: model, key: key.isEmpty ? "validation" : key, provider: provider, vision: vision)
        try KeychainManager.save(key, base: base)
        UserDefaults.standard.set(provider.rawValue, forKey: "apiProvider")
        UserDefaults.standard.set(vision, forKey: "apiVision")
        UserDefaults.standard.set(base, forKey: "apiBase")
        UserDefaults.standard.set(model, forKey: "apiModel")
    }
}
struct SettingsView: View {
    @AppStorage(ProactiveCopilot.settingsKey) private var proactiveCopilot = true
    @State private var provider = APISettings.provider
    @State private var vision = APISettings.vision
    @State private var testID = UUID()
    @State private var base = APISettings.base
    @State private var model = APISettings.provider.models.contains(APISettings.model) ? APISettings.model : "自定义"
    @State private var custom = APISettings.provider.models.contains(APISettings.model) ? "" : APISettings.model
    @State private var key = ""
    @State private var loadedKey: String?
    @State private var status = ""
    @State private var testing = false
    @State private var cacheSize: Int64 = 0
    @State private var clearCachePrompt = false
    @State private var clearingCache = false
    @State private var cacheStatus = ""
    private var modelID: String { model == "自定义" ? custom : model }
    var body: some View {
        Form {
            Section("模型连接") {
                Picker("供应商", selection: $provider) {
                    ForEach(LLMProviderKind.allCases) { Text($0.title).tag($0) }
                }
                .onChange(of: provider) { _, kind in
                    base = kind.base
                    model = kind.models[0]
                    custom = ""
                    vision = kind.defaultVision(for: kind.models[0])
                    loadKey()
                }
                TextField("接口地址", text: $base)
                    .onChange(of: base) { _, _ in loadKey() }
                Picker("模型", selection: $model) {
                    ForEach(provider.models + ["自定义"], id: \.self) { Text($0) }
                }
                .onChange(of: model) { _, next in
                    if next != "自定义" { vision = provider.defaultVision(for: next) }
                }
                if model == "自定义" { TextField("模型标识", text: $custom) }
                SecureField(provider.requiresAPIKey ? "API 密钥" : "API 密钥（本地可留空）", text: $key)
                if provider.supportsVision { Toggle("模型支持图像输入", isOn: $vision) }
            }
            .font(.system(.body, design: .monospaced))
            Section {
                Text("密钥按接口地址保存在 macOS 钥匙串中。发送消息后，助手可读取当前文档。")
                    .font(.callout).foregroundStyle(.secondary)
                HStack {
                    Button("测试连接") { test() }.disabled(testing)
                    if testing { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("保存设置") { save() }.keyboardShortcut(.defaultAction)
                }
                if !status.isEmpty { Text(status).font(.callout).textSelection(.enabled) }
            }
            Section("主动式副驾") {
                Toggle("显示主动建议", isOn: $proactiveCopilot)
                Text("建议只在本机判断。点击或按 ⌥Tab 才执行；按 Esc 可在当前工作区停止提示。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("本地知识库与缓存") {
                LabeledContent("SQLite 占用", value: ByteCountFormatter.string(fromByteCount: cacheSize, countStyle: .file))
                Button("清空本地索引与对话缓存…", role: .destructive) { clearCachePrompt = true }
                    .disabled(clearingCache)
                if !cacheStatus.isEmpty { Text(cacheStatus).font(.callout).foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped).frame(width: 490, height: 525)
        .onAppear { loadKey() }
        .task {
            while !Task.isCancelled {
                cacheSize = await WorkspaceStore.shared.sizeBytes()
                do { try await Task.sleep(for: .seconds(3)) } catch { break }
            }
        }
        .confirmationDialog("清空本地索引与对话缓存？", isPresented: $clearCachePrompt, titleVisibility: .visible) {
            Button("清空缓存", role: .destructive) {
                Task {
                    clearingCache = true
                    defer { clearingCache = false }
                    do {
                        try await WorkspaceStore.shared.clearAllCache()
                        cacheSize = await WorkspaceStore.shared.sizeBytes()
                        cacheStatus = "已清空本地索引与历史对话。"
                        NotificationCenter.default.post(name: .workspaceCacheCleared, object: nil)
                    } catch { cacheStatus = error.localizedDescription }
                }
            }
        } message: {
            Text("已保存的对话会被移除。原始 PDF 文件不会更改。")
        }
    }
    private func loadKey() {
        testID = UUID()
        testing = false
        key = ""
        loadedKey = nil
        do {
            key = try KeychainManager.read(base: base)
            loadedKey = key
            status = ""
        } catch { status = "读取密钥失败：\(error.localizedDescription)" }
    }
    private func save() {
        do {
            try persistIfValid()
            status = "设置已保存。"
        } catch { status = "保存设置失败：\(error.localizedDescription)" }
    }
    @discardableResult
    private func persistIfValid() throws -> Bool {
        _ = try APIConfiguration(base: base, model: modelID, key: key.isEmpty ? "validation" : key, provider: provider, vision: vision)
        // Only a successfully loaded credential can be cleared by erasing its field.
        if key.isEmpty && loadedKey == nil {
            loadKey()
            guard loadedKey != nil else { return false }
        }
        let changed = key != loadedKey
            || provider != APISettings.provider
            || vision != APISettings.vision
            || base != APISettings.base
            || modelID != APISettings.model
        if key != loadedKey {
            try KeychainManager.save(key, base: base)
            loadedKey = key
        }
        UserDefaults.standard.set(provider.rawValue, forKey: "apiProvider")
        UserDefaults.standard.set(vision, forKey: "apiVision")
        UserDefaults.standard.set(base, forKey: "apiBase")
        UserDefaults.standard.set(modelID, forKey: "apiModel")
        return changed
    }
    private func test() {
        do {
            let config = try APIConfiguration(base: base, model: modelID, key: key, provider: provider, vision: vision)
            let id = UUID()
            testID = id
            testing = true
            status = ""
            Task {
                let start = Date()
                defer { if testID == id { testing = false } }
                do {
                    _ = try await DeepSeekService.stream(config: config, history: [.init(role: "user", content: "Reply OK.")],
                                                        thinking: false, tools: nil) { _, _ in }
                    guard testID == id else { return }
                    let elapsed = Int(Date().timeIntervalSince(start) * 1000)
                    let savedNow = (try? persistIfValid()) ?? false
                    status = savedNow ? "连接成功并已保存 · \(elapsed) ms" : "连接成功 · \(elapsed) ms"
                } catch { if testID == id { status = "连接测试失败：\(error.localizedDescription)" } }
            }
        } catch { status = "连接测试失败：\(error.localizedDescription)" }
    }
}

