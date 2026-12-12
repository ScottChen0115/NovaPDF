import AppKit
import CryptoKit
import Foundation
import Security

struct SavedSignature: Codable, Identifiable, Sendable, Equatable {
    struct Point: Codable, Sendable, Equatable {
        let x: CGFloat
        let y: CGFloat
    }
    let id: UUID
    let label: String
    let canvasSize: CGSize
    let strokes: [[Point]]
    let createdAt: Date

    var cgStrokes: [[CGPoint]] { strokes.map { $0.map { CGPoint(x: $0.x, y: $0.y) } } }

    init(id: UUID = UUID(), label: String, canvasSize: CGSize, strokes: [[CGPoint]], createdAt: Date = Date()) {
        self.id = id
        self.label = label
        self.canvasSize = canvasSize
        self.strokes = strokes.map { $0.map { Point(x: $0.x, y: $0.y) } }
        self.createdAt = createdAt
    }
}

enum StampPreset: String, CaseIterable, Identifiable {
    case approved = "批准"
    case reviewed = "已审阅"
    case confidential = "机密"
    case draft = "草稿"
    var id: Self { self }
    var color: NSColor {
        switch self {
        case .approved: NSColor(srgbRed: 0.12, green: 0.56, blue: 0.34, alpha: 1)
        case .reviewed: NSColor(srgbRed: 0.22, green: 0.36, blue: 0.72, alpha: 1)
        case .confidential: NSColor(srgbRed: 0.78, green: 0.16, blue: 0.18, alpha: 1)
        case .draft: NSColor(srgbRed: 0.45, green: 0.47, blue: 0.52, alpha: 1)
        }
    }
}

final class SignatureVault: Sendable {
    static let shared = SignatureVault()
    private let directory: URL
    private let keyProvider: @Sendable () throws -> SymmetricKey

    init(directory: URL? = nil, keyProvider: (@Sendable () throws -> SymmetricKey)? = nil) {
        if let directory {
            self.directory = directory
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.directory = base.appendingPathComponent("NovaPDF/Signatures", isDirectory: true)
        }
        self.keyProvider = keyProvider ?? Self.keychainSymmetricKey
    }

    func list() throws -> [SavedSignature] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return [] }
        let key = try keyProvider()
        let files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "novasig" }
        var items = [SavedSignature]()
        for url in files {
            guard let raw = try? Data(contentsOf: url),
                  let box = try? AES.GCM.SealedBox(combined: raw),
                  let plain = try? AES.GCM.open(box, using: key),
                  let sig = try? JSONDecoder().decode(SavedSignature.self, from: plain) else { continue }
            items.append(sig)
        }
        return items.sorted { $0.createdAt > $1.createdAt }
    }

    func save(_ signature: SavedSignature) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let key = try keyProvider()
        let plain = try JSONEncoder().encode(signature)
        let sealed = try AES.GCM.seal(plain, using: key)
        guard let combined = sealed.combined else { throw WorkspaceError("无法加密签名数据。") }
        let target = directory.appendingPathComponent("\(signature.id.uuidString).novasig")
        try combined.write(to: target, options: .atomic)
    }

    func delete(id: UUID) throws {
        let target = directory.appendingPathComponent("\(id.uuidString).novasig")
        if FileManager.default.fileExists(atPath: target.path) {
            try FileManager.default.removeItem(at: target)
        }
    }

    private static func keychainSymmetricKey() throws -> SymmetricKey {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "NovaPDF.SignatureVault",
            kSecAttrAccount as String: "master-aes-gcm-256",
        ]
        var readQuery = query
        readQuery[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(readQuery as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data, data.count == 32 {
            return SymmetricKey(data: data)
        }
        let fresh = SymmetricKey(size: .bits256)
        let raw = fresh.withUnsafeBytes { Data($0) }
        var addQuery = query
        addQuery[kSecValueData as String] = raw
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess || addStatus == errSecDuplicateItem else {
            throw KeychainFailure(status: addStatus)
        }
        return fresh
    }

    @MainActor static func renderSignature(_ strokes: [[CGPoint]], size: CGSize, ink: NSColor = .black) throws -> CGImage {
        try ImageStamp.artwork(size: size) {
            ink.setStroke()
            for stroke in strokes where stroke.count > 1 {
                let flipped = stroke.map { CGPoint(x: $0.x, y: size.height - $0.y) }
                let path = InkBuilder.smoothPath(from: flipped)
                path.lineWidth = 2.6
                path.stroke()
            }
        }
    }

    @MainActor static func renderSeal(title: String, subtitle: String, color: NSColor, circular: Bool) throws -> (CGImage, CGSize) {
        if circular {
            let size = CGSize(width: 148, height: 148)
            let image = try ImageStamp.artwork(size: size) {
                let rect = CGRect(origin: .zero, size: size).insetBy(dx: 5, dy: 5)
                color.setStroke()
                let outer = NSBezierPath(ovalIn: rect)
                outer.lineWidth = 3.2
                outer.stroke()
                let inner = NSBezierPath(ovalIn: rect.insetBy(dx: 5, dy: 5))
                inner.lineWidth = 1.0
                inner.stroke()
                let star = "★" as NSString
                let starFont = NSFont.systemFont(ofSize: 28, weight: .bold)
                let starSize = star.size(withAttributes: [.font: starFont])
                star.draw(at: CGPoint(x: (size.width - starSize.width) / 2, y: (size.height - starSize.height) / 2 + 4),
                          withAttributes: [.font: starFont, .foregroundColor: color])
                let titleFont = NSFont.systemFont(ofSize: 15, weight: .bold)
                let tSize = (title as NSString).size(withAttributes: [.font: titleFont])
                (title as NSString).draw(at: CGPoint(x: (size.width - tSize.width) / 2, y: size.height - 34),
                                         withAttributes: [.font: titleFont, .foregroundColor: color])
                if !subtitle.isEmpty {
                    let subFont = NSFont.monospacedSystemFont(ofSize: 10, weight: .medium)
                    let sSize = (subtitle as NSString).size(withAttributes: [.font: subFont])
                    (subtitle as NSString).draw(at: CGPoint(x: (size.width - sSize.width) / 2, y: 24),
                                                withAttributes: [.font: subFont, .foregroundColor: color])
                }
            }
            return (image, size)
        } else {
            let titleFont = NSFont.systemFont(ofSize: 26, weight: .bold)
            let subFont = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .medium)
            let tSize = (title as NSString).size(withAttributes: [.font: titleFont])
            let sSize = subtitle.isEmpty ? .zero : (subtitle as NSString).size(withAttributes: [.font: subFont])
            let width = min(640, max(tSize.width, sSize.width) + 32)
            let height: CGFloat = subtitle.isEmpty ? 54 : 70
            let size = CGSize(width: width, height: height)
            let image = try ImageStamp.artwork(size: size) {
                color.setStroke()
                let border = NSBezierPath(roundedRect: CGRect(origin: .zero, size: size).insetBy(dx: 2.5, dy: 2.5),
                                          xRadius: 5, yRadius: 5)
                border.lineWidth = 2.6
                border.stroke()
                let inner = NSBezierPath(roundedRect: CGRect(origin: .zero, size: size).insetBy(dx: 5.5, dy: 5.5),
                                         xRadius: 3, yRadius: 3)
                inner.lineWidth = 0.8
                inner.stroke()
                let titleY: CGFloat = subtitle.isEmpty ? (height - tSize.height) / 2 : height - tSize.height - 10
                (title as NSString).draw(at: CGPoint(x: (width - tSize.width) / 2, y: titleY),
                                         withAttributes: [.font: titleFont, .foregroundColor: color])
                if !subtitle.isEmpty {
                    (subtitle as NSString).draw(at: CGPoint(x: (width - sSize.width) / 2, y: 11),
                                                withAttributes: [.font: subFont, .foregroundColor: color.withAlphaComponent(0.85)])
                }
            }
            return (image, size)
        }
    }

    static func vectorSignaturePayload(_ strokes: [[CGPoint]], size: CGSize, ink: NSColor = .black) -> VectorStampPayload {
        let srgb = ink.usingColorSpace(.sRGB) ?? ink
        let pts = strokes.map { stroke in stroke.map { VectorStampPayload.Point(x: $0.x, y: $0.y) } }
        return .signature(
            strokes: pts,
            red: srgb.redComponent,
            green: srgb.greenComponent,
            blue: srgb.blueComponent,
            designWidth: max(1, size.width),
            designHeight: max(1, size.height)
        )
    }

    @MainActor static func vectorSealPayload(title: String, subtitle: String, color: NSColor, circular: Bool) -> (VectorStampPayload, CGSize) {
        let srgb = color.usingColorSpace(.sRGB) ?? color
        let size: CGSize
        if circular {
            size = CGSize(width: 148, height: 148)
        } else {
            let titleFont = NSFont.systemFont(ofSize: 26, weight: .bold)
            let subFont = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .medium)
            let tSize = (title as NSString).size(withAttributes: [.font: titleFont])
            let sSize = subtitle.isEmpty ? .zero : (subtitle as NSString).size(withAttributes: [.font: subFont])
            let width = min(640, max(tSize.width, sSize.width) + 32)
            let height: CGFloat = subtitle.isEmpty ? 54 : 70
            size = CGSize(width: width, height: height)
        }
        let payload = VectorStampPayload.seal(
            title: title,
            subtitle: subtitle,
            red: srgb.redComponent,
            green: srgb.greenComponent,
            blue: srgb.blueComponent,
            circular: circular,
            designWidth: size.width,
            designHeight: size.height
        )
        return (payload, size)
    }
}
