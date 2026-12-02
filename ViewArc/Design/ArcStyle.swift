import ImageIO
import SwiftUI
import UIKit
import ViewArcCore

enum ArcPalette {
    static let accent = Color("AccentColor")
    static let background = Color(uiColor: .systemBackground)
    static let surface = Color(uiColor: .secondarySystemBackground)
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

@MainActor
final class ThumbnailStore {
    private let cache = NSCache<NSString, UIImage>()
    private var generation = 0

    init() {
        cache.countLimit = 180
        cache.totalCostLimit = 40 * 1024 * 1024
    }

    func clear() {
        generation += 1
        cache.removeAllObjects()
    }

    func image(client: JellyfinClient, account: JellyfinAccount, item: MediaItem, width: Int) async throws -> UIImage {
        let key = "\(account.profile.id)/\(item.id)/\(width)" as NSString
        if let image = cache.object(forKey: key) { return image }
        let fetchedFor = generation
        let data = try await client.thumbnail(for: account, item: item, width: width)
        try Task.checkCancellation()
        let image = await Self.downsample(data, maxPixelSize: width)
        try Task.checkCancellation()
        guard fetchedFor == generation else { throw CancellationError() }
        guard let image else { throw JellyfinError.invalidResponse }
        let result = UIImage(cgImage: image)
        cache.setObject(result, forKey: key, cost: image.bytesPerRow * image.height)
        return result
    }

    private nonisolated static func downsample(_ data: Data, maxPixelSize: Int) async -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ] as CFDictionary)
    }
}

struct MediaArtwork: View {
    let model: AppModel
    let account: JellyfinAccount
    let item: MediaItem
    var width = 480
    var ratio: CGFloat = 1.5
    @State private var image: UIImage?

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Rectangle().fill(ArcPalette.surface)
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: item.isFolder ? "folder" : "film")
                        .font(.system(size: min(38, max(16, geometry.size.height * 0.26)), weight: .light))
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
        }
        .aspectRatio(ratio, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .accessibilityHidden(true)
        .task(id: "\(account.profile.id)/\(item.id)/\(width)") {
            image = nil
            guard item.hasPrimaryImage else { return }
            do {
                image = try await model.thumbnails.image(client: model.client, account: account, item: item, width: width)
            } catch is CancellationError {
                return
            } catch {
                model.handle(error, account: account)
            }
        }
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
