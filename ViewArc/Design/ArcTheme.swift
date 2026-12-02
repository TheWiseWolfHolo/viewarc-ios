import SwiftUI

enum ArcAppearance: String, CaseIterable, Identifiable {
    case theater, system

    var id: Self { self }
    var title: String { self == .theater ? "深色影院" : "跟随系统" }
    var colorScheme: ColorScheme? { self == .theater ? .dark : nil }
}

enum ArcTheme {
    static let canvasPrimary = Color.black
    static let canvasElevated = Color(hex: 0x0C0D12)
    static let surfaceCard = Color(hex: 0x161820)
    static let surfaceElevated = Color(hex: 0x20232E)
    static let surfaceGlassTint = Color(hex: 0x0B0C10).opacity(0.76)
    static let surfacePill = Color.white.opacity(0.10)
    static let surfacePillSelected = Color.white.opacity(0.18)
    static let strokeHairline = Color.white.opacity(0.10)
    static let strokeGlass = Color.white.opacity(0.16)
    static let textPrimary = Color(hex: 0xF5F7FA)
    static let textSecondary = Color(hex: 0x9BA1AE)
    static let textTertiary = Color(hex: 0x666D7C)
    static let accent = Color(hex: 0x38BDF8)
    static let ctaForeground = Color(hex: 0x08090C)
    static let watched = Color(hex: 0x34D399)
    static let favorite = Color(hex: 0xFB7185)
    static let warning = Color(hex: 0xFBBF24)
    static let error = Color(hex: 0xF87171)
    static let timecode = Font.system(.caption, design: .monospaced, weight: .medium)
    static let hudAnimation = Animation.easeOut(duration: 0.2)
    static let drawerAnimation = Animation.spring(response: 0.32, dampingFraction: 0.88)

    static let heroBackdropScrim = LinearGradient(stops: [
        .init(color: .black.opacity(0.35), location: 0), .init(color: .clear, location: 0.22),
        .init(color: .black.opacity(0.18), location: 0.50), .init(color: .black.opacity(0.84), location: 0.80),
        .init(color: .black, location: 1)
    ], startPoint: .top, endPoint: .bottom)
    static let playerTopScrim = LinearGradient(colors: [.black.opacity(0.72), .black.opacity(0.28), .clear],
                                                 startPoint: .top, endPoint: .bottom)
    static let playerBottomScrim = LinearGradient(colors: [.clear, .black.opacity(0.35), .black.opacity(0.82)],
                                                    startPoint: .top, endPoint: .bottom)
    static let cardBottomScrim = LinearGradient(colors: [.clear, .black.opacity(0.45), .black.opacity(0.85)],
                                                  startPoint: .top, endPoint: .bottom)
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255,
                  blue: Double(hex & 255) / 255, opacity: 1)
    }
}
