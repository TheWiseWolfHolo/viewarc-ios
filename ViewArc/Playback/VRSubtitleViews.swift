import CoreText
import Metal
import SwiftUI
import UIKit
import simd

struct VRSubtitleOverlay: View {
    let text: String
    let preferences: SubtitlePreferences
    let settings: VRSettings
    let controlsVisible: Bool
    var italic = false

    var body: some View {
        Group {
            if !text.isEmpty, settings.display == .headset {
                GeometryReader { binocular(in: $0.size) }.ignoresSafeArea()
            } else if !text.isEmpty, preferences.presentation == .world, settings.projection != .flat {
                GeometryReader { world(in: $0.size) }.ignoresSafeArea()
            } else if !text.isEmpty {
                GeometryReader { geometry in
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        caption
                            .frame(maxWidth: min(850, geometry.size.width * 0.87))
                            .padding(.bottom, controlsVisible ? 118 : max(18, geometry.size.height * preferences.bottomFraction))
                    }
                    .frame(maxWidth: .infinity)
                    .animation(.easeInOut(duration: 0.22), value: controlsVisible)
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var caption: some View {
        let size = min(max(preferences.fontSize, 14), 44)
        let outline = max(0, preferences.outline)
        let shadow = max(0, preferences.shadow)
        return ZStack {
            if outline > 0 {
                let directions: [(CGFloat, CGFloat)] = [(1, 0), (-1, 0), (0, 1), (0, -1)]
                ForEach(directions.indices, id: \.self) { index in
                    let direction = directions[index]
                    styledText(size).foregroundStyle(.black)
                        .offset(x: direction.0 * outline, y: direction.1 * outline)
                }
            }
            styledText(size).foregroundStyle(color)
        }
        .shadow(color: .black.opacity(0.85), radius: shadow, x: 0, y: shadow)
        .padding(.horizontal, 10).padding(.vertical, 4)
        .background(.black.opacity(min(max(preferences.backgroundOpacity, 0), 0.9)), in: RoundedRectangle(cornerRadius: 5))
    }

    private func styledText(_ size: Double) -> some View {
        Text(text)
            .italic(italic)
            .font(.system(size: size, weight: .semibold))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var color: Color {
        switch preferences.color {
        case .white: .white
        case .yellow: Color(red: 1, green: 1, blue: 0.4)
        case .cyan: Color(red: 0.40, green: 0.91, blue: 0.98)
        case .green: Color(red: 0.73, green: 0.97, blue: 0.63)
        }
    }

    @ViewBuilder private func world(in size: CGSize) -> some View {
        let state = VRStateController.shared
        let pitch = min(max(preferences.worldPitchDegrees, -35), 15) * .pi / 180
        let anchor = ProjectionMath.orientation(yaw: Double(state.subtitleAnchorYaw), pitch: pitch)
        let direction = state.latestRotation.inverse.act(anchor.act(SIMD3<Float>(0, 0, 1)))
        let tangent = tan(Float(settings.constrainedFieldOfView * .pi / 360))
        if direction.z > 0.02, size.width > 0, size.height > 0 {
            let x = direction.x / (direction.z * tangent * Float(size.width / size.height))
            let y = direction.y / (direction.z * tangent)
            let fade = max(0, min(1, (1 - max(abs(x), abs(y))) * 6))
            if fade > 0 {
                let scale = CGFloat(2.4 / min(max(preferences.worldDistance, 1.5), 4) * preferences.worldScale)
                caption.frame(maxWidth: min(720, size.width * 0.75))
                    .rotation3DEffect(.radians(Double(-x) * 0.17), axis: (x: 0, y: 1, z: 0), perspective: 0.22)
                    .scaleEffect(scale)
                    .opacity(Double(fade))
                    .position(x: size.width * (0.5 + CGFloat(x) * 0.5), y: size.height * (0.5 - CGFloat(y) * 0.5))
            }
        }
    }

    private func binocular(in size: CGSize) -> some View {
        HStack(spacing: 0) {
            binocularEye(in: size, left: true)
            binocularEye(in: size, left: false)
        }
    }

    private func binocularEye(in size: CGSize, left: Bool) -> some View {
        let width = size.width / 2
        let shift = CGFloat(min(max(preferences.stereoDepthParallax, 0), 0.04))
        let sign: CGFloat = left ? 1 : -1
        return caption
            .frame(maxWidth: width * 0.82)
            .scaleEffect(0.82)
            .position(x: width * (0.5 + sign * shift), y: size.height * (1 - max(0.1, preferences.bottomFraction)))
            .frame(width: width, height: size.height)
            .distortionEffect(ShaderLibrary.default.viewArcSubtitleLens(
                .float2(Float(width), Float(size.height)), .float(Float(sign) * Float(settings.constrainedIPDShift)),
                .float(Float(settings.constrainedDistortionK1)), .float(Float(settings.constrainedDistortionK2))
            ), maxSampleOffset: CGSize(width: width, height: size.height), isEnabled: width > 0 && size.height > 0)
            .clipped()
    }
}

@MainActor
final class WorldSubtitleMetalOverlay {
    private struct Uniforms {
        var rotation: SIMD4<Float>
        var camera: SIMD4<Float>
        var size: SIMD4<Float>
    }

    private struct Caption: Equatable {
        let text: String
        let size: Double
        let color: SubtitleColor
        let opacity: Double
        let outline: Double
        let shadow: Double

        init(_ text: String, _ settings: SubtitlePreferences) {
            self.text = text
            size = min(max(settings.fontSize, 14), 44)
            color = settings.color
            opacity = min(max(settings.backgroundOpacity, 0), 0.9)
            outline = min(max(settings.outline, 0), 6)
            shadow = min(max(settings.shadow, 0), 6)
        }
    }

    private let device: any MTLDevice
    private var pipelines: [MTLPixelFormat: any MTLRenderPipelineState] = [:]
    private var cached: (caption: Caption, texture: any MTLTexture)?

    init(device: any MTLDevice) { self.device = device }

    func clear() { cached = nil }

    func draw(text: String, preferences: SubtitlePreferences, rotation: SIMD4<Float>, aspect: Float,
              tangent: Float, anchorYaw: Float, extended: Bool, colorFormat: MTLPixelFormat,
              encoder: any MTLRenderCommandEncoder) {
        guard !text.isEmpty, aspect > 0, tangent > 0 else { clear(); return }
        let caption = Caption(text, preferences)
        if cached?.caption != caption {
            cached = makeTexture(caption).map { (caption, $0) }
        }
        guard let texture = cached?.texture, let pipeline = pipeline(for: colorFormat) else { return }
        let scale = Float(min(max(preferences.worldScale, 0.5), 2))
        let fullWidth = max(0.6, Float(texture.width) / 600) * scale
        let height = fullWidth * Float(texture.height) / Float(texture.width)
        let distance = Float(min(max(preferences.worldDistance, 1.5), 4))
        let pitch = Float(min(max(preferences.worldPitchDegrees, -35), 15) * .pi / 180)
        var uniforms = Uniforms(rotation: rotation, camera: SIMD4(aspect, tangent, anchorYaw, pitch),
                               size: SIMD4(distance, fullWidth / distance, height, extended ? 1 : 0))
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 16 * 6)
    }

    private func pipeline(for format: MTLPixelFormat) -> (any MTLRenderPipelineState)? {
        if let state = pipelines[format] { return state }
        guard let library = device.makeDefaultLibrary(),
              let vertex = library.makeFunction(name: "worldSubtitleVertex"),
              let fragment = library.makeFunction(name: "worldSubtitleFragment") else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        let color = descriptor.colorAttachments[0]!
        color.pixelFormat = format
        color.isBlendingEnabled = true
        color.sourceRGBBlendFactor = .one
        color.destinationRGBBlendFactor = .oneMinusSourceAlpha
        color.sourceAlphaBlendFactor = .one
        color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        guard let state = try? device.makeRenderPipelineState(descriptor: descriptor) else { return nil }
        pipelines[format] = state
        return state
    }

    private func makeTexture(_ caption: Caption) -> (any MTLTexture)? {
        let fontSize = CGFloat(caption.size * 2.75)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let shadow = NSShadow()
        shadow.shadowColor = UIColor.black.withAlphaComponent(0.85)
        shadow.shadowBlurRadius = caption.shadow * 2.75
        shadow.shadowOffset = CGSize(width: 0, height: caption.shadow)
        let color: UIColor
        switch caption.color {
        case .white: color = .white
        case .yellow: color = UIColor(red: 1, green: 1, blue: 0.4, alpha: 1)
        case .cyan: color = UIColor(red: 0.40, green: 0.91, blue: 0.98, alpha: 1)
        case .green: color = UIColor(red: 0.73, green: 0.97, blue: 0.63, alpha: 1)
        }
        let text = NSAttributedString(string: String(caption.text.prefix(800)), attributes: [
            .font: UIFont.systemFont(ofSize: fontSize, weight: .semibold), .foregroundColor: color,
            .paragraphStyle: paragraph, .strokeColor: UIColor.black, .strokeWidth: -caption.outline * 275 / Double(fontSize),
            .shadow: shadow,
        ])
        let framesetter = CTFramesetterCreateWithAttributedString(text as CFAttributedString)
        let padding: CGFloat = 24
        let extent = CGSize(width: 1024 - 2 * padding, height: 512 - 2 * padding)
        let fit = CTFramesetterSuggestFrameSizeWithConstraints(framesetter, CFRange(location: 0, length: 0), nil, extent, nil)
        let width = min(1024, max(64, Int(ceil(fit.width + padding * 2))))
        let height = min(512, max(64, Int(ceil(fit.height + padding * 2))))
        let bytesPerRow = width * 4
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor), let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * height)
        let drew = bytes.withUnsafeMutableBytes { storage -> Bool in
            let bitmap = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            guard let data = storage.baseAddress,
                  let context = CGContext(data: data, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: bytesPerRow, space: colorSpace, bitmapInfo: bitmap) else { return false }
            let bounds = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
            let background = CGPath(roundedRect: bounds, cornerWidth: 14, cornerHeight: 14, transform: nil)
            context.setFillColor(gray: 0, alpha: caption.opacity)
            context.addPath(background)
            context.fillPath()
            let area = CGPath(rect: bounds.insetBy(dx: padding, dy: padding - 4), transform: nil)
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), area, nil)
            CTFrameDraw(frame, context)
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: data, bytesPerRow: bytesPerRow)
            return true
        }
        return drew ? texture : nil
    }
}
