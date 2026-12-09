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
    var controlsHeight: CGFloat = 0
    var italic = false

    var body: some View {
        Group {
            if !text.isEmpty, settings.display == .headset {
                GeometryReader { binocular(in: $0.size) }.ignoresSafeArea()
            } else if !text.isEmpty, preferences.handheldPresentation == .world, settings.projection != .flat {
                WorldSubtitleView(text: text, preferences: preferences, italic: italic).ignoresSafeArea()
            } else if !text.isEmpty {
                GeometryReader { geometry in
                    let minimum = max(18, geometry.size.height * preferences.bottomFraction)
                    let bottom = max(minimum, controlsVisible ? controlsHeight + 16 : 0)
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        caption(in: geometry.size)
                            .frame(maxWidth: min(680, geometry.size.width * 0.82))
                            .padding(.bottom, bottom)
                    }
                    .frame(maxWidth: .infinity)
                    .animation(.easeInOut(duration: 0.22), value: controlsVisible)
                }
                .safeAreaPadding(.horizontal)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func caption(in viewport: CGSize, multiplier: Double = 1) -> some View {
        let size = captionFontSize(in: viewport, preferences: preferences) * multiplier
        return SubtitleCaptionLabel(
            text: text,
            fontSize: size,
            color: uiColor,
            outline: max(0, preferences.outline),
            shadow: max(0, preferences.shadow),
            italic: italic
        )
        .padding(.horizontal, 12).padding(.vertical, 5)
        .background(.black.opacity(min(max(preferences.backgroundOpacity, 0), 0.9)),
                    in: RoundedRectangle(cornerRadius: ArcRadius.sm, style: .continuous))
    }

    private var uiColor: UIColor {
        subtitleUIColor(for: preferences.color)
    }

    private func binocular(in size: CGSize) -> some View {
        HStack(spacing: 0) {
            binocularEye(in: size, left: true)
            binocularEye(in: size, left: false)
        }
    }

    private func binocularEye(in size: CGSize, left: Bool) -> some View {
        let width = size.width / 2
        let shift = CGFloat(min(max(preferences.stereoDepthParallax, 0), 0.03))
        let sign: CGFloat = left ? 1 : -1
        return caption(in: size, multiplier: 0.78)
            .frame(maxWidth: width * 0.82)
            .position(x: width * (0.5 + sign * shift), y: size.height * (1 - max(0.14, preferences.bottomFraction)))
            .frame(width: width, height: size.height)
            .distortionEffect(ShaderLibrary.default.viewArcSubtitleLens(
                .float2(Float(width), Float(size.height)), .float(Float(sign) * Float(settings.constrainedIPDShift)),
                .float(Float(settings.constrainedDistortionK1)), .float(Float(settings.constrainedDistortionK2))
            ), maxSampleOffset: CGSize(width: min(width, 96), height: min(size.height, 96)), isEnabled: width > 0 && size.height > 0)
            .clipped()
    }
}

func subtitleUIColor(for color: SubtitleColor) -> UIColor {
    switch color {
    case .white: UIColor(red: 245 / 255, green: 245 / 255, blue: 247 / 255, alpha: 1)
    case .yellow: UIColor(red: 1, green: 1, blue: 0.4, alpha: 1)
    case .cyan: UIColor(red: 0.40, green: 0.91, blue: 0.98, alpha: 1)
    case .green: UIColor(red: 0.73, green: 0.97, blue: 0.63, alpha: 1)
    }
}

struct SubtitleCaptionLabel: UIViewRepresentable {
    let text: String
    let fontSize: Double
    let color: UIColor
    let outline: Double
    let shadow: Double
    var italic = false
    var maxLines = 3

    func makeUIView(context: Context) -> UILabel {
        let label = UILabel()
        label.numberOfLines = maxLines
        label.textAlignment = .center
        label.lineBreakMode = .byTruncatingTail
        label.backgroundColor = .clear
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    func updateUIView(_ label: UILabel, context: Context) {
        let size = max(12, fontSize)
        let regular = UIFont.systemFont(ofSize: size, weight: .semibold)
        let font = italic
            ? regular.fontDescriptor.withSymbolicTraits(.traitItalic).map { UIFont(descriptor: $0, size: size) }
                ?? UIFont.italicSystemFont(ofSize: size)
            : regular
        var attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
        ]
        if outline > 0 {
            attributes[.strokeColor] = UIColor.black
            attributes[.strokeWidth] = -100 * outline / size
        }
        label.numberOfLines = maxLines
        label.attributedText = NSAttributedString(string: text, attributes: attributes)
        label.layer.shadowColor = UIColor.black.cgColor
        label.layer.shadowOpacity = shadow > 0 ? 0.76 : 0
        label.layer.shadowOffset = CGSize(width: 0, height: 1)
        label.layer.shadowRadius = shadow
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UILabel, context: Context) -> CGSize? {
        let maxWidth = proposal.width ?? 680
        let measured = uiView.sizeThatFits(CGSize(width: max(1, maxWidth), height: .greatestFiniteMagnitude))
        return CGSize(width: min(maxWidth, ceil(measured.width)), height: ceil(measured.height))
    }
}

private func captionFontSize(in size: CGSize, preferences: SubtitlePreferences) -> Double {
    Double(max(14, min(size.width, size.height) * 0.046)) * preferences.textScale
}

private struct WorldSubtitleView: UIViewRepresentable {
    let text: String
    let preferences: SubtitlePreferences
    let italic: Bool

    func makeUIView(context: Context) -> Surface {
        Surface(frame: .zero)
    }

    func updateUIView(_ view: Surface, context: Context) {
        view.configure(text: text, preferences: preferences, italic: italic)
    }

    final class Surface: UIView {
        private let box = UIView()
        private let label = UILabel()
        private var text = ""
        private var preferences = SubtitlePreferences()
        private var italic = false
        private var frameState: VRStateController.Frame?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            clipsToBounds = true
            box.layer.cornerRadius = 8
            box.layer.opacity = 0
            label.numberOfLines = 3
            label.textAlignment = .center
            label.lineBreakMode = .byTruncatingTail
            box.addSubview(label)
            addSubview(box)
        }

        required init?(coder: NSCoder) { return nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil {
                VRStateController.shared.removeFrameObserver(for: self)
                frameState = nil
                box.layer.opacity = 0
            } else {
                VRStateController.shared.observeFrames(for: self) { [weak self] frame in
                    self?.frameState = frame
                    self?.applyFrame()
                }
            }
        }

        func configure(text: String, preferences: SubtitlePreferences, italic: Bool) {
            guard self.text != text || self.preferences != preferences || self.italic != italic else { return }
            self.text = text
            self.preferences = preferences
            self.italic = italic
            setNeedsLayout()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.width > 24, bounds.height > 0 else { box.layer.opacity = 0; return }
            let size = captionFontSize(in: bounds.size, preferences: preferences)
            let regular = UIFont.systemFont(ofSize: size, weight: .semibold)
            let font = italic ? UIFont.italicSystemFont(ofSize: size) : regular
            let color: UIColor
            switch preferences.color {
            case .white: color = UIColor(red: 245 / 255, green: 245 / 255, blue: 247 / 255, alpha: 1)
            case .yellow: color = UIColor(red: 1, green: 1, blue: 0.4, alpha: 1)
            case .cyan: color = UIColor(red: 0.40, green: 0.91, blue: 0.98, alpha: 1)
            case .green: color = UIColor(red: 0.73, green: 0.97, blue: 0.63, alpha: 1)
            }
            label.attributedText = NSAttributedString(string: text, attributes: [
                .font: font, .foregroundColor: color, .strokeColor: UIColor.black,
                .strokeWidth: -100 * preferences.outline / size,
            ])
            label.layer.shadowColor = UIColor.black.cgColor
            label.layer.shadowOpacity = 0.72
            label.layer.shadowOffset = CGSize(width: 0, height: 1)
            label.layer.shadowRadius = preferences.shadow
            box.backgroundColor = .black.withAlphaComponent(preferences.backgroundOpacity)
            let width = min(680, bounds.width * 0.82)
            let measured = label.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
            box.bounds = CGRect(origin: .zero, size: CGSize(width: min(width, measured.width) + 24, height: measured.height + 10))
            label.frame = box.bounds.insetBy(dx: 12, dy: 5)
            applyFrame()
        }

        private func applyFrame() {
            guard let frameState, bounds.width > 0, bounds.height > 0 else { return }
            let pitch = preferences.worldPitchDegrees * .pi / 180
            let anchor = ProjectionMath.orientation(yaw: Double(frameState.subtitleAnchorYaw), pitch: pitch)
            let direction = frameState.rotation.inverse.act(anchor.act(SIMD3<Float>(0, 0, 1)))
            let tangent = tan(Float(frameState.fieldOfView * .pi / 360))
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if direction.z > 0.02, tangent > 0 {
                let x = direction.x / (direction.z * tangent * Float(bounds.width / bounds.height))
                let y = direction.y / (direction.z * tangent)
                let fade = max(0, min(1, (1 - max(abs(x), abs(y))) * 6))
                let distance = min(max(preferences.worldDistance, 1.5), 4)
                let scale = CGFloat(2.4 / distance * preferences.worldScale)
                box.layer.opacity = fade
                box.layer.position = CGPoint(x: bounds.width * (0.5 + CGFloat(x) * 0.5), y: bounds.height * (0.5 - CGFloat(y) * 0.5))
                var perspective = CATransform3DIdentity
                perspective.m34 = -1 / 700
                perspective = CATransform3DRotate(perspective, CGFloat(-x) * 0.17, 0, 1, 0)
                box.layer.transform = CATransform3DScale(perspective, scale, scale, 1)
            } else {
                box.layer.opacity = 0
            }
            CATransaction.commit()
        }
    }
}

final class WorldSubtitleMetalOverlay: @unchecked Sendable {
    private struct Uniforms {
        var rotation: SIMD4<Float>
        var camera: SIMD4<Float>
        var size: SIMD4<Float>
    }

    private struct Caption: Equatable, Sendable {
        let text: String
        let size: Double
        let color: SubtitleColor
        let opacity: Double
        let outline: Double
        let shadow: Double
        let italic: Bool

        init(_ text: String, _ settings: SubtitlePreferences, italic: Bool) {
            self.text = text
            self.italic = italic
            size = min(max(settings.fontSize, 14), 44)
            color = settings.color
            opacity = min(max(settings.backgroundOpacity, 0), 0.9)
            outline = min(max(settings.outline, 0), 6)
            shadow = min(max(settings.shadow, 0), 6)
        }
    }

    private struct State {
        var caption: Caption?
        var texture: (any MTLTexture)?
        var preferences = SubtitlePreferences()
        var revision: UInt64 = 0
    }

    private let device: any MTLDevice
    private let raster = DispatchQueue(label: "ViewArc.VR.WorldSubtitle", qos: .userInitiated)
    private let lock = NSLock()
    private var state = State()
    private let sdr: (any MTLRenderPipelineState)?
    private let hdr: (any MTLRenderPipelineState)?

    init(device: any MTLDevice) {
        self.device = device
        let library = device.makeDefaultLibrary()
        sdr = Self.pipeline(for: .bgra8Unorm, device: device, library: library)
        hdr = Self.pipeline(for: .rgba16Float, device: device, library: library)
    }

    var revision: UInt64 { lock.withLock { state.revision } }

    func clear() {
        lock.withLock {
            guard state.caption != nil else { return }
            state.caption = nil
            state.texture = nil
            state.revision &+= 1
        }
    }

    func prepare(text: String, preferences: SubtitlePreferences, italic: Bool) {
        guard !text.isEmpty else { clear(); return }
        let caption = Caption(text, preferences, italic: italic)
        let changed = lock.withLock {
            if state.preferences != preferences { state.revision &+= 1 }
            state.preferences = preferences
            guard state.caption != caption else { return false }
            state.caption = caption
            state.texture = nil
            state.revision &+= 1
            return true
        }
        guard changed else { return }
        raster.async { [weak self] in
            guard let self, self.lock.withLock({ self.state.caption == caption && self.state.texture == nil }) else { return }
            let texture = self.makeTexture(caption)
            self.lock.withLock {
                guard self.state.caption == caption else { return }
                self.state.texture = texture
                self.state.revision &+= 1
            }
        }
    }

    func drawPrepared(rotation: SIMD4<Float>, aspect: Float, tangent: Float, anchorYaw: Float,
                      extended: Bool, colorFormat: MTLPixelFormat, wideColor: Bool,
                      encoder: any MTLRenderCommandEncoder) {
        let (texture, preferences) = lock.withLock { (state.texture, state.preferences) }
        guard aspect > 0, tangent > 0, let texture, let pipeline = colorFormat == .rgba16Float ? hdr : sdr else { return }
        let scale = Float(min(max(preferences.worldScale, 0.5), 2))
        let fullWidth = max(0.6, Float(texture.width) / 600) * scale
        let height = fullWidth * Float(texture.height) / Float(texture.width)
        let distance = Float(min(max(preferences.worldDistance, 1.5), 4))
        let pitch = Float(min(max(preferences.worldPitchDegrees, -35), 15) * .pi / 180)
        var uniforms = Uniforms(rotation: rotation, camera: SIMD4(aspect, tangent, anchorYaw, pitch),
                               size: SIMD4(distance, fullWidth / distance, height, extended ? 1 : wideColor ? 2 : 0))
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 16 * 6)
    }

    private static func pipeline(for format: MTLPixelFormat, device: any MTLDevice,
                                 library: (any MTLLibrary)?) -> (any MTLRenderPipelineState)? {
        guard let library,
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
        return try? device.makeRenderPipelineState(descriptor: descriptor)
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
        let regular = UIFont.systemFont(ofSize: fontSize, weight: .semibold)
        let font = caption.italic
            ? regular.fontDescriptor.withSymbolicTraits(.traitItalic).map { UIFont(descriptor: $0, size: fontSize) }
                ?? UIFont.italicSystemFont(ofSize: fontSize)
            : regular
        let text = NSAttributedString(string: String(caption.text.prefix(800)), attributes: [
            .font: font, .foregroundColor: color,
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
