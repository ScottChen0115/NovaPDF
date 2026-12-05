import Foundation
import Security

struct KeychainFailure: LocalizedError {
    let status: OSStatus

    var errorDescription: String? {
        switch status {
        case errSecCSBadObjectFormat, errSecCSStaticCodeChanged:
            return "macOS 无法验证当前运行的 NovaPDF。请先保存文档，再退出并重新打开应用，然后重试。（\(status)）"
        default:
            let reason = SecCopyErrorMessageString(status, nil) as String? ?? "无法访问钥匙串"
            return "\(reason)（\(status)）"
        }
    }
}

enum KeychainManager {
    private static func query(_ base: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "NovaPDF.DeepSeek",
         kSecAttrAccount as String: base.trimmingCharacters(in: CharacterSet(charactersIn: "/ ").union(.newlines))]
    }
    static func read(base: String) throws -> String {
        var request = query(base)
        request[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return "" }
        try check(status)
        guard let data = item as? Data, let key = String(data: data, encoding: .utf8) else { throw WorkspaceError("钥匙串记录无效。") }
        return key
    }
    static func save(_ key: String, base: String) throws {
        let request = query(base)
        if key.isEmpty {
            let status = SecItemDelete(request as CFDictionary)
            if status != errSecItemNotFound { try check(status) }
            return
        }
        let value = [kSecValueData as String: Data(key.utf8)]
        let status = SecItemUpdate(request as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            var new = request.merging(value) { _, new in new }
            new[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            try check(SecItemAdd(new as CFDictionary, nil))
        } else { try check(status) }
    }
    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw KeychainFailure(status: status) }
    }
}

