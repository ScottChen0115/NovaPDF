import AppKit
import SwiftUI

enum PaperTheme: String, CaseIterable, Sendable {
    case crisp = "纯净原稿", sepia = "羊皮护眼", dusk = "暗夜静谧", smart = "智能深色"
    var desk: Int {
        switch self {
        case .crisp: 0xF0EFEA
        case .sepia: 0xE7DFD1
        case .dusk: 0x16171B
        case .smart: 0x111317
        }
    }
    var paper: Int {
        switch self {
        case .crisp: 0xFFFFFF
        case .sepia: 0xFAF3E3
        case .dusk: 0x2B2E35
        case .smart: 0x1E2026
        }
    }
    var ink: Int {
        switch self {
        case .crisp: 0x000000
        case .sepia: 0x2F271E
        case .dusk: 0xE5E1D8
        case .smart: 0xEAECEF
        }
    }
}

enum DesignTokens {
    static func rgb(_ hex: Int, alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255,
                green: CGFloat((hex >> 8) & 255) / 255,
                blue: CGFloat(hex & 255) / 255, alpha: alpha)
    }
    static func canvasDesk(_ theme: PaperTheme) -> NSColor { rgb(theme.desk) }
    static func paperBase(_ theme: PaperTheme) -> NSColor { rgb(theme.paper) }

    /// Adaptive Editorial Cobalt-Sapphire brand accent: calm, legible, high-craft in both Light & Dark modes.
    static let accentNSColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? rgb(0x6E97FF)
            : rgb(0x2854D6)
    }
    static let accentSecondaryNSColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? rgb(0x937BFF)
            : rgb(0x4F46E5)
    }
    static let accentPrimary = Color(nsColor: accentNSColor)
    static let accentSecondary = Color(nsColor: accentSecondaryNSColor)
    static let accentSoft = accentPrimary.opacity(0.10)
    static let accentMedium = accentPrimary.opacity(0.16)
    static let accentBorder = accentPrimary.opacity(0.28)
    static let aiGradient = LinearGradient(
        colors: [accentPrimary, accentSecondary],
        startPoint: .topLeading, endPoint: .bottomTrailing
    )

    static let surfaceElevated = Material.regular
    static let surfaceChrome = Material.ultraThinMaterial
    static let surfaceSubtle = Color.primary.opacity(0.04)
    static let surfaceHover = Color.primary.opacity(0.065)
    static let dividerHairline = Color.primary.opacity(0.09)
    static let borderSubtle = Color.primary.opacity(0.08)
    static let borderStrong = Color.primary.opacity(0.15)
    static let focusRing = Color(nsColor: .keyboardFocusIndicatorColor)

    static let addition = Color(nsColor: rgb(0x1E9E63))
    static let deletion = Color(nsColor: rgb(0xD93F48))
    static let warning = Color(nsColor: rgb(0xD9822B))

    static let body = Font.system(size: 13)
    static let metric = Font.system(size: 11, design: .monospaced).monospacedDigit()
    static let title = Font.system(size: 15, weight: .semibold)
    static let small: CGFloat = 4, gap: CGFloat = 8, inset: CGFloat = 12, padding: CGFloat = 16, section: CGFloat = 24
}

/// Tactile macOS frosted floating panel with specular inner rim and layered elevation shadows.
struct StudioFloatingSurface: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    var cornerRadius: CGFloat = 14
    var material: Material = .regularMaterial

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background(material, in: shape)
            .overlay(
                shape.strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(scheme == .dark ? 0.14 : 0.72),
                            Color.primary.opacity(scheme == .dark ? 0.14 : 0.08)
                        ],
                        startPoint: .top, endPoint: .bottom
                    ),
                    lineWidth: 0.75
                )
            )
            .shadow(color: .black.opacity(scheme == .dark ? 0.36 : 0.10), radius: 14, y: 6)
            .shadow(color: .black.opacity(scheme == .dark ? 0.24 : 0.05), radius: 2, y: 1)
    }
}

struct StudioKeycap: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).stroke(Color.primary.opacity(0.08), lineWidth: 0.5))
    }
}

