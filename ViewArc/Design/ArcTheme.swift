import SwiftUI
import UIKit

enum ArcAppearance: String, CaseIterable, Identifiable {
    case theater, system

    var id: Self { self }
    var title: String { self == .theater ? "深色影院" : "跟随系统" }
    var colorScheme: ColorScheme? { self == .theater ? .dark : nil }
}

enum ArcTheme {
    static let canvasPrimary = color(0xF9FAFC, 0x000000)
    static let canvasElevated = color(0xEFF1F6, 0x0C0D12)
    static let surfaceCard = color(0xFFFFFF, 0x161820)
    static let surfaceElevated = color(0xE7EAF1, 0x20232E)
    static let surfaceGlassTint = color(0xF7F8FB, 0x0B0C10).opacity(0.76)
    static let surfacePill = color(0x171B24, 0xFFFFFF).opacity(0.10)
    static let surfacePillSelected = color(0x171B24, 0xFFFFFF).opacity(0.18)
    static let strokeHairline = color(0x151924, 0xFFFFFF).opacity(0.12)
    static let strokeGlass = color(0x151924, 0xFFFFFF).opacity(0.16)
    static let textPrimary = color(0x111521, 0xF5F7FA)
    static let textSecondary = color(0x555D6F, 0x9BA1AE)
    static let textTertiary = color(0x5E6678, 0x81899A)
    static let accent = Color(hex: 0x38BDF8)
    static let ctaForeground = color(0xFFFFFF, 0x08090C)
    static let watched = color(0x047857, 0x34D399)
    static let favorite = color(0xBE123C, 0xFB7185)
    static let warning = color(0x92400E, 0xFBBF24)
    static let error = color(0xB91C1C, 0xF87171)
    static let timecode = Font.system(.caption, design: .monospaced, weight: .medium)
    static let hudAnimation = Animation.easeOut(duration: 0.2)
    static let drawerAnimation = Animation.spring(response: 0.28, dampingFraction: 0.90)
    static let artworkGloss = LinearGradient(colors: [.white.opacity(0.18), .white.opacity(0.05)],
                                              startPoint: .top, endPoint: .bottom)
    static let glassGloss = LinearGradient(colors: [.white.opacity(0.26), .white.opacity(0.08)],
                                            startPoint: .top, endPoint: .bottom)

    static let heroBackdropScrim = LinearGradient(stops: [
        .init(color: .black.opacity(0.35), location: 0), .init(color: .clear, location: 0.22),
        .init(color: canvasPrimary.opacity(0.18), location: 0.50), .init(color: canvasPrimary.opacity(0.84), location: 0.80),
        .init(color: canvasPrimary, location: 1)
    ], startPoint: .top, endPoint: .bottom)
    static let playerTopScrim = LinearGradient(colors: [.black.opacity(0.72), .black.opacity(0.28), .clear],
                                                 startPoint: .top, endPoint: .bottom)
    static let playerBottomScrim = LinearGradient(colors: [.clear, .black.opacity(0.35), .black.opacity(0.82)],
                                                    startPoint: .top, endPoint: .bottom)
    private static func color(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                           blue: CGFloat(hex & 255) / 255, alpha: 1)
        })
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255,
                  blue: Double(hex & 255) / 255, opacity: 1)
    }
}
