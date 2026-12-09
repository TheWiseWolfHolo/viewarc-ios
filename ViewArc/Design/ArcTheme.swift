import SwiftUI
import UIKit

enum ArcAppearance: String, CaseIterable, Identifiable {
    case theater, system

    var id: Self { self }
    var title: String { self == .theater ? "深色影院" : "跟随系统" }
    var colorScheme: ColorScheme? { self == .theater ? .dark : nil }
}

enum ArcRadius {
    static let xs: CGFloat = 6
    static let sm: CGFloat = 10
    static let md: CGFloat = 12
    static let lg: CGFloat = 16
    static let xl: CGFloat = 24
}

enum ArcLayout {
    static func isRegularWidth(_ sizeClass: UserInterfaceSizeClass?) -> Bool {
        sizeClass == .regular
    }

    static func pageInset(regularWidth: Bool) -> CGFloat {
        regularWidth ? 24 : 16
    }

    static func posterWidth(regularWidth: Bool) -> CGFloat {
        regularWidth ? 156 : 126
    }

    static func continueCardWidth(regularWidth: Bool) -> CGFloat {
        regularWidth ? 304 : 244
    }

    static func heroHeight(regularWidth: Bool, compactHeight: Bool, viewportHeight: CGFloat = 844) -> CGFloat {
        let safeHeight = viewportHeight.isFinite && viewportHeight > 0 ? viewportHeight : 844
        if compactHeight {
            return min(250, max(190, safeHeight * 0.56))
        }
        if regularWidth {
            return min(460, max(360, safeHeight * 0.46))
        }
        return min(400, max(300, safeHeight * 0.44))
    }

    static let readableMaxWidth: CGFloat = 760
}

enum ArcTheme {
    static let canvasPrimary = color(0xF6F7FA, 0x050608)
    static let canvasElevated = color(0xECEFF5, 0x101218)
    static let surfaceCard = color(0xFFFFFF, 0x161922)
    static let surfacePill = color(0x111521, 0xFFFFFF).opacity(0.08)
    static let surfacePillSelected = color(0x0284C7, 0x38BDF8).opacity(0.18)
    static let surfaceBadge = color(0x111521, 0xFFFFFF).opacity(0.08)
    static let strokeHairline = color(0x111521, 0xFFFFFF).opacity(0.09)
    static let strokeGlass = Color.white.opacity(0.16)
    static let glassSpecularBorder = LinearGradient(
        colors: [.white.opacity(0.36), .white.opacity(0.12), .white.opacity(0.04)],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
    static let cardSpecularBorder = LinearGradient(
        colors: [.white.opacity(0.18), .white.opacity(0.06), .clear],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
    static let progressGradient = LinearGradient(
        colors: [accent, color(0x38BDF8, 0x7DD3FC)],
        startPoint: .leading,
        endPoint: .trailing
    )
    static let cardShadow = color(0x0F172A, 0x000000).opacity(0.08)

    static let textPrimary = color(0x0F1420, 0xF5F7FA)
    static let textSecondary = color(0x525B6E, 0x9CA3B2)
    static let textTertiary = color(0x6B7280, 0x7B8394)

    static let accent = Color("AccentColor")
    static let ctaBackground = color(0x111521, 0xF5F7FA)
    static let ctaForeground = color(0xFFFFFF, 0x080A0F)

    static let vrTint = color(0x5B21B6, 0xA78BFA)
    static let vrBadgeSurface = color(0x5B21B6, 0x7C3AED).opacity(0.15)
    static let vrOverlaySurface = Color(hex: 0x4C1D95).opacity(0.76)
    static let ratingGold = color(0xB45309, 0xF5B942)
    static let watched = color(0x047857, 0x34D399)
    static let favorite = color(0xBE123C, 0xFB7185)
    static let warning = color(0xB45309, 0xFBBF24)
    static let error = color(0xB91C1C, 0xF87171)

    static let timecode = Font.system(.caption, design: .monospaced, weight: .medium)
    static let hudAnimation = Animation.easeOut(duration: 0.2)
    static let drawerAnimation = Animation.spring(response: 0.28, dampingFraction: 0.90)

    static let heroBackdropScrim = LinearGradient(stops: [
        .init(color: .black.opacity(0.32), location: 0),
        .init(color: .clear, location: 0.26),
        .init(color: canvasPrimary.opacity(0.20), location: 0.52),
        .init(color: canvasPrimary.opacity(0.86), location: 0.82),
        .init(color: canvasPrimary, location: 1),
    ], startPoint: .top, endPoint: .bottom)

    static let homeHeroScrim = LinearGradient(stops: [
        .init(color: .black.opacity(0.32), location: 0),
        .init(color: .clear, location: 0.24),
        .init(color: canvasPrimary.opacity(0.24), location: 0.52),
        .init(color: canvasPrimary.opacity(0.84), location: 0.80),
        .init(color: canvasPrimary, location: 1),
    ], startPoint: .top, endPoint: .bottom)

    static let playerTopScrim = LinearGradient(colors: [.black.opacity(0.70), .black.opacity(0.24), .clear],
                                               startPoint: .top, endPoint: .bottom)
    static let playerBottomScrim = LinearGradient(colors: [.clear, .black.opacity(0.32), .black.opacity(0.80)],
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
