import SwiftUI
import UIKit
import ViewArcCore

enum ArcPalette {
    static let accent = ArcTheme.accent
    static let background = ArcTheme.canvasPrimary
    static let surface = ArcTheme.surfaceCard
    static let placeholder = Color(uiColor: .tertiarySystemFill)
}

func arcMessage(_ error: Error) -> String {
    guard let error = error as? JellyfinError else { return "操作未完成，请重试。" }
    return arcMessage(error)
}

func arcMessage(_ error: JellyfinError) -> String {
    switch error {
    case .invalidServerAddress: "请输入有效的 Jellyfin 地址，可带端口和反向代理路径。"
    case .invalidCredentials: "用户名或密码有误。"
    case .sessionExpired: "登录已过期，请重新连接服务器。"
    case .forbidden: "此账号没有访问权限。"
    case .notFound: "服务器找不到此内容，请确认地址或刷新目录。"
    case .unavailable: "Jellyfin 暂时无法响应。"
    case .quickConnectUnavailable: "Quick Connect 未启用、不可用或代码已过期。"
    case .responseTooLarge: "服务器返回的内容超出了处理上限。"
    case .invalidResponse: "服务器返回了无法识别的内容。"
    case .redirectRejected: "服务器返回了不安全的重定向，请使用最终的服务器地址。"
    case .invalidMediaRoute: "此媒体地址无法安全打开。"
    case .transcodingRequired: "此片源需要服务器转码。"
    case .transcodingNotAllowed: "Jellyfin 未给当前账号开启所需的转码权限。此服务器仍可播放设备支持的原片。"
    case .unsupportedMedia: "当前播放器无法打开此片源。"
    case .network(let code):
        switch code {
        case .timedOut: "连接超时，请检查网络后重试。"
        case .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid, .secureConnectionFailed: "无法验证安全连接，请检查服务器的 TLS 证书与地址。"
        case .appTransportSecurityRequiresSecureConnection: "请使用 HTTPS 地址连接服务器。"
        default: "无法连接服务器，请检查网络与地址。"
        }
    case .httpStatus(let code): "请求未成功（HTTP \(code)）。"
    }
}

struct MediaArtwork: View {
    let model: AppModel
    let account: JellyfinAccount
    let item: MediaItem
    var width = 480
    var ratio: CGFloat = 1.5
    var preferred: [ImageKind] = [.primary]
    var fit = false
    var rounded = true
    var cornerRadius: CGFloat = ArcRadius.md
    var contentAlignment: Alignment = .center
    var onImageAvailability: ((Bool) -> Void)? = nil
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var colorScheme
    @State private var image: UIImage?
    @State private var loaded: Identity?
    @State private var placeholder: (hash: String, image: UIImage)?

    private struct Identity: Hashable {
        let account: String
        let item: String
        let width: Int
        let references: [ImageReference]
    }

    var body: some View {
        let requested = Double(width) * max(1, Double(displayScale) / 2)
        let pixels = [240, 400, 640, 960, 1600].first { Double($0) >= requested } ?? 1600
        let references = item.images(preferred: preferred)
        let identity = Identity(account: account.profile.id, item: item.id, width: pixels, references: references)
        let cached = references.lazy.compactMap { model.thumbnails.cachedImage(for: account, reference: $0, width: pixels) }.first
        let placeholderHash = fit ? nil : references.compactMap(\.blurHash).first
        let shape = RoundedRectangle(cornerRadius: rounded ? cornerRadius : 0, style: .continuous)

        Color.clear
            .aspectRatio(ratio, contentMode: .fit)
            .overlay(alignment: contentAlignment) {
                ZStack {
                    if !fit { ArcTheme.surfaceCard }
                    if let resolved = cached ?? (loaded == identity ? image : nil) {
                        Image(uiImage: resolved)
                            .resizable()
                            .aspectRatio(contentMode: fit ? .fit : .fill)
                    } else if let hash = placeholderHash,
                              let visible = model.thumbnails.cachedPlaceholder(for: hash) ?? (placeholder?.hash == hash ? placeholder?.image : nil) {
                        Image(uiImage: visible).resizable().scaledToFill()
                    } else if !fit {
                        Image(systemName: item.kind == "Person" ? "person.fill" : item.isFolder ? item.collectionSymbol : "film")
                            .font(.title3.weight(.light))
                            .foregroundStyle(ArcTheme.textTertiary)
                    }
                }
            }
            .clipShape(shape)
            .overlay {
                if !fit, rounded {
                    shape.strokeBorder(ArcTheme.strokeHairline, lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
            }
            .shadow(color: !fit && rounded && colorScheme == .light ? ArcTheme.cardShadow : .clear, radius: 8, x: 0, y: 3)
            .accessibilityHidden(true)
            .task(id: identity) {
                if let cached {
                    loaded = identity
                    image = cached
                    onImageAvailability?(true)
                    return
                }
                if loaded == identity, image != nil {
                    onImageAvailability?(true)
                    return
                }
                loaded = nil
                image = nil
                onImageAvailability?(false)
                guard !references.isEmpty else { return }
                do {
                    let result = try await model.thumbnails.image(client: model.client, account: account, item: item,
                                                                  width: pixels, preferred: preferred)
                    guard !Task.isCancelled, model.isCurrent(account) else { return }
                    withAnimation(.easeIn(duration: 0.16)) { loaded = identity; image = result }
                    onImageAvailability?(true)
                } catch is CancellationError {
                    return
                } catch {
                    model.handle(error, account: account)
                }
            }
            .task(id: placeholderHash) {
                guard cached == nil, let hash = placeholderHash, let image = await model.thumbnails.placeholder(for: hash),
                      !Task.isCancelled else { return }
                placeholder = (hash, image)
            }
    }
}

struct ArcDetailHero<Title: View>: View {
    let model: AppModel
    let account: JellyfinAccount
    let item: MediaItem
    let height: CGFloat
    /// Width of the text column below the artwork, so the title shares its leading edge on wide screens.
    let columnWidth: CGFloat
    @ViewBuilder let title: () -> Title
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var body: some View {
        let motionDisabled = reduceMotion
        let heroHeight = height
        let regularWidth = ArcLayout.isRegularWidth(horizontalSizeClass)
        let inset = ArcLayout.pageInset(regularWidth: regularWidth)
        GeometryReader { proxy in
            MediaArtwork(model: model, account: account, item: item, width: 1280,
                         ratio: max(0.01, proxy.size.width / heroHeight), preferred: [.backdrop, .thumb, .primary], rounded: false)
                .clipped()
                .visualEffect { content, geometry in
                    let y = motionDisabled ? 0 : geometry.frame(in: .scrollView(axis: .vertical)).minY
                    let scale = 1 + max(0, y) / heroHeight
                    return content
                        .scaleEffect(x: scale, y: scale, anchor: UnitPoint.bottom)
                        .offset(y: y < 0 ? -0.25 * y : 0)
                }
                .mask(alignment: .bottom) {
                    let y = motionDisabled ? 0 : proxy.frame(in: .scrollView(axis: .vertical)).minY
                    Rectangle().frame(height: heroHeight + max(0, y))
                }
                .overlay { ArcTheme.heroScrim.allowsHitTesting(false) }
                .overlay(alignment: .bottom) {
                    title()
                        .foregroundStyle(ArcTheme.textPrimary)
                        .multilineTextAlignment(regularWidth ? .leading : .center)
                        .frame(maxWidth: columnWidth, alignment: regularWidth ? .leading : .center)
                        .padding(.horizontal, inset)
                        .padding(.bottom, 4)
                }
        }
        .frame(height: height)
    }
}

struct LoadProblem: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("无法加载", systemImage: "exclamationmark.circle")
        } description: {
            Text(message)
        } actions: {
            Button("重试", action: retry).buttonStyle(.bordered)
        }
    }
}
