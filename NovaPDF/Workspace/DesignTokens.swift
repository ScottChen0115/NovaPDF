import SwiftUI

enum PaperTheme: String, CaseIterable, Sendable {
    case crisp = "纯净原稿", sepia = "羊皮护眼", dusk = "暗夜静谧", smart = "智能深色"
    var desk: Int { switch self { case .crisp: 0xECEEF2; case .sepia: 0xE3DBCD; case .dusk: 0x191B20; case .smart: 0x14161B } }
    var paper: Int { switch self { case .crisp: 0xffffff; case .sepia: 0xf7eedb; case .dusk: 0x383b41; case .smart: 0x23262c } }
    var ink: Int { switch self { case .crisp: 0; case .sepia: 0x332c24; case .dusk: 0xe2ddd5; case .smart: 0xe6e8e9 } }
}

enum DesignTokens {
    static func rgb(_ hex: Int) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                blue: CGFloat(hex & 255) / 255, alpha: 1)
    }
    static func canvasDesk(_ theme: PaperTheme) -> NSColor { rgb(theme.desk) }
    static func paperBase(_ theme: PaperTheme) -> NSColor { rgb(theme.paper) }
    static let surfaceElevated = Material.regular
    static let dividerHairline = Color.primary.opacity(0.12)
    static let accentPrimary = Color(nsColor: .systemIndigo), focusRing = Color(nsColor: .keyboardFocusIndicatorColor)
    static let addition = Color.green, deletion = Color.red, warning = Color.orange
    static let body = Font.system(size: 13), metric = Font.system(size: 11, design: .monospaced).monospacedDigit()
    static let title = Font.system(size: 16, weight: .semibold)
    static let small: CGFloat = 4, gap: CGFloat = 8, inset: CGFloat = 12, padding: CGFloat = 16, section: CGFloat = 24
}
