import SwiftUI
import UIKit

struct ArcLabeledSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double?
    let format: (Double) -> String

    init(_ title: String, value: Binding<Double>, in range: ClosedRange<Double>, step: Double? = nil,
         format: @escaping (Double) -> String = { $0.formatted(.number.precision(.fractionLength(0...2))) }) {
        self.title = title
        self._value = value
        self.range = range
        self.step = step
        self.format = format
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text(format(value)).foregroundStyle(.secondary).monospacedDigit()
            }.accessibilityHidden(true)
            if let step {
                Slider(value: $value, in: range, step: step).accessibilityLabel(title)
            } else {
                Slider(value: $value, in: range).accessibilityLabel(title)
            }
        }
    }
}

struct ArcLabeledPicker<Selection: Hashable, Content: View>: View {
    let title: String
    @Binding var selection: Selection
    @ViewBuilder let content: () -> Content

    init(_ title: String, selection: Binding<Selection>, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self._selection = selection
        self.content = content
    }

    var body: some View {
        LabeledContent(title) {
            Picker(title, selection: $selection, content: content)
                .labelsHidden().pickerStyle(.menu)
        }
    }
}

enum ArcBadgeStyle {
    case overlay, inline
}

struct ArcBadge: View {
    let title: String
    var isVR = false
    var style: ArcBadgeStyle = .overlay

    var body: some View {
        switch style {
        case .overlay:
            Text(title)
                .font(.caption2.weight(.semibold)).monospacedDigit()
                .foregroundStyle(isVR ? Color(hex: 0xEDE9FE) : Color(hex: 0xF1F5F9))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(isVR ? ArcTheme.vrOverlaySurface : Color.black.opacity(0.68), in: shape)
                .overlay { shape.strokeBorder(Color.white.opacity(0.16), lineWidth: 0.5).allowsHitTesting(false) }
        case .inline:
            Text(title)
                .font(.caption2.weight(.semibold)).monospacedDigit()
                .foregroundStyle(isVR ? ArcTheme.vrTint : ArcTheme.textSecondary)
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(isVR ? ArcTheme.vrBadgeSurface : ArcTheme.surfaceBadge, in: shape)
                .overlay {
                    shape.strokeBorder(isVR ? ArcTheme.vrTint.opacity(0.32) : ArcTheme.strokeHairline, lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
        }
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: ArcRadius.xs, style: .continuous) }
}

extension View {
    @ViewBuilder
    func arcGlass<S: InsettableShape>(in shape: S, interactive: Bool = false, darkFallback: Bool = true) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
        } else if darkFallback {
            self
                .background(.ultraThinMaterial, in: shape)
                .environment(\.colorScheme, .dark)
                .overlay {
                    shape.strokeBorder(ArcTheme.glassSpecularBorder, lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
        } else {
            self
                .background(.ultraThinMaterial, in: shape)
                .overlay {
                    shape.strokeBorder(ArcTheme.strokeHairline, lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
        }
    }
}

struct ArcGlassGroup<Content: View>: View {
    var spacing: CGFloat? = nil
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(iOS 26.0, *) {
            if let spacing {
                GlassEffectContainer(spacing: spacing) { content() }
            } else {
                GlassEffectContainer { content() }
            }
        } else {
            content()
        }
    }
}

struct ArcGlassCircleButton: View {
    let title: String
    let symbol: String
    var size: CGFloat = 40
    var hitSize: CGFloat = 44
    var weight: Font.Weight = .semibold
    var foreground: Color = .white
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: symbol).labelStyle(.iconOnly)
                .font(.system(size: size >= 60 ? 22 : (size <= 32 ? 13 : 16), weight: weight))
                .foregroundStyle(foreground)
                .frame(width: size, height: size)
                .arcGlass(in: Circle(), interactive: true)
                .shadow(color: .black.opacity(0.24), radius: 8, x: 0, y: 3)
                .frame(minWidth: hitSize, minHeight: hitSize).contentShape(Rectangle())
        }
        .buttonStyle(ArcSpringPressStyle())
    }
}

struct ArcFilterPill: View {
    let title: String
    var symbol: String? = nil
    var selected = false
    var compact = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let symbol { Image(systemName: symbol).accessibilityHidden(true) }
                Text(title).lineLimit(1).monospacedDigit()
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(selected ? ArcTheme.accent : ArcTheme.textPrimary)
            .padding(.horizontal, 12)
            .frame(minHeight: compact ? 32 : 34)
            .background(selected ? ArcTheme.surfacePillSelected : ArcTheme.surfacePill, in: Capsule())
            .overlay {
                Capsule().strokeBorder(selected ? ArcTheme.accent.opacity(0.55) : ArcTheme.strokeHairline, lineWidth: selected ? 1 : 0.5)
            }
            .frame(minHeight: compact ? 36 : 44).contentShape(Rectangle())
        }
        .buttonStyle(ArcSpringPressStyle())
        .animation(.spring(response: 0.24, dampingFraction: 0.78), value: selected)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

struct ArcPosterCard<Content: View>: View {
    let title: String
    var subtitle: String? = nil
    var watched = false
    @ViewBuilder let artwork: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            artwork()
            HStack(spacing: 4) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ArcTheme.textPrimary)
                    .lineLimit(1)
                if watched {
                    Image(systemName: "checkmark.circle.fill").font(.caption2)
                        .foregroundStyle(ArcTheme.watched).accessibilityLabel("已观看")
                }
            }
            if let subtitle {
                Text(subtitle).font(.caption).foregroundStyle(ArcTheme.textSecondary).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ArcContinueCard<Content: View>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let title: String
    var subtitle: String? = nil
    let remaining: String?
    let progress: Double?
    var showsPlayCue = true
    @ViewBuilder let artwork: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            artwork()
                .overlay(alignment: .bottom) {
                    if let progress {
                        VStack(alignment: .leading, spacing: 6) {
                            if showsPlayCue || remaining != nil {
                                HStack(spacing: 6) {
                                    if showsPlayCue {
                                        Image(systemName: "play.fill")
                                            .font(.system(size: 10, weight: .bold))
                                            .foregroundStyle(.white)
                                            .frame(width: 22, height: 22)
                                            .background(.white.opacity(0.22), in: Circle())
                                            .accessibilityHidden(true)
                                    }
                                    if let remaining {
                                        Text(remaining)
                                            .font(.caption2.weight(.semibold))
                                            .monospacedDigit()
                                            .foregroundStyle(.white.opacity(0.94))
                                            .lineLimit(1)
                                    }
                                    Spacer(minLength: 0)
                                }
                            }
                            ArcHairlineProgress(value: progress, onDarkMedia: true)
                        }
                        .padding(.horizontal, 10)
                        .padding(.bottom, 8)
                        .padding(.top, 18)
                        .background(alignment: .bottom) {
                            LinearGradient(colors: [.clear, .black.opacity(0.78)], startPoint: .top, endPoint: .bottom)
                                .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: ArcRadius.md, bottomTrailingRadius: ArcRadius.md))
                        }
                    }
                }
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ArcTheme.textPrimary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(ArcTheme.textSecondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                }
                if progress == nil, let remaining {
                    Text(remaining).font(.caption).monospacedDigit().foregroundStyle(ArcTheme.textSecondary)
                }
            }
        }
    }
}

struct ArcSectionHeader: View {
    let title: String
    var action: (() -> Void)? = nil

    var body: some View {
        if let action {
            Button(action: action) {
                HStack(spacing: 6) {
                    Text(title).font(.title3.bold()).foregroundStyle(ArcTheme.textPrimary).accessibilityAddTraits(.isHeader)
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold)).foregroundStyle(ArcTheme.textSecondary)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 40)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            Text(title).font(.title3.bold()).foregroundStyle(ArcTheme.textPrimary).accessibilityAddTraits(.isHeader)
        }
    }
}

struct ArcLiveDrawerContainer<Content: View>: View {
    var horizontal = false
    @ViewBuilder let content: () -> Content

    var body: some View {
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: ArcRadius.xl,
            bottomLeadingRadius: horizontal ? ArcRadius.xl : 0,
            bottomTrailingRadius: horizontal ? ArcRadius.xl : 0,
            topTrailingRadius: ArcRadius.xl,
            style: .continuous
        )
        content()
            .background {
                shape
                    .fill(.regularMaterial)
                    .environment(\.colorScheme, .dark)
                    .ignoresSafeArea(edges: horizontal ? [] : .bottom)
            }
            .clipShape(shape)
            .overlay { shape.strokeBorder(ArcTheme.glassSpecularBorder, lineWidth: 0.5).allowsHitTesting(false) }
            .shadow(color: horizontal ? .black.opacity(0.36) : .clear, radius: 22, x: 0, y: 10)
            .environment(\.colorScheme, .dark)
    }
}

struct ArcDrawerGroup<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: ArcRadius.lg, style: .continuous)
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.06), in: shape)
        .overlay { shape.strokeBorder(.white.opacity(0.10), lineWidth: 0.5).allowsHitTesting(false) }
    }
}

struct ArcSpringPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.94 : 1)
            .opacity(configuration.isPressed ? 0.86 : 1)
            .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.74), value: configuration.isPressed)
    }
}

struct ArcCardPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.968 : 1)
            .brightness(configuration.isPressed ? 0.03 : 0)
            .animation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.76), value: configuration.isPressed)
    }
}

struct ArcPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var width: CGFloat? = nil
    var height: CGFloat = 48
    var onDarkMedia = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .frame(minWidth: width, maxWidth: width ?? .infinity, minHeight: height)
            .foregroundStyle(onDarkMedia ? Color(hex: 0x080A0F) : ArcTheme.ctaForeground)
            .background(onDarkMedia ? Color.white : ArcTheme.ctaBackground, in: Capsule())
            .shadow(color: onDarkMedia ? .white.opacity(0.20) : ArcTheme.accent.opacity(0.14), radius: 12, x: 0, y: 4)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.965 : 1)
            .opacity(isEnabled ? 1 : 0.45)
            .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.74), value: configuration.isPressed)
    }
}

struct ArcHairlineProgress: View {
    let value: Double
    var onDarkMedia = false

    var body: some View {
        let fraction = min(1, max(0, value))
        let trackColor = onDarkMedia ? Color.white.opacity(0.28) : Color.primary.opacity(0.14)
        Canvas { context, size in
            guard size.width > 0, size.height > 0 else { return }
            let radius = size.height / 2
            let full = CGRect(origin: .zero, size: size)
            context.fill(Path(roundedRect: full, cornerRadius: radius), with: .color(trackColor))
            let fillWidth = size.width * fraction
            if fillWidth > 0 {
                let filled = CGRect(x: 0, y: 0, width: fillWidth, height: size.height)
                let gradient = Gradient(colors: [ArcTheme.accent, Color(hex: 0x7DD3FC)])
                context.fill(
                    Path(roundedRect: filled, cornerRadius: radius),
                    with: .linearGradient(gradient, startPoint: .zero, endPoint: CGPoint(x: size.width, y: 0))
                )
            }
        }
        .frame(height: 3)
        .accessibilityLabel("播放进度")
        .accessibilityValue(fraction.formatted(.percent.precision(.fractionLength(0))))
    }
}

struct ArcShimmerModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulsing = false

    func body(content: Content) -> some View {
        content
            .opacity(reduceMotion ? 0.78 : (pulsing ? 0.55 : 1.0))
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
                    pulsing = true
                }
            }
            .onChange(of: reduceMotion) { _, reduced in
                if reduced {
                    pulsing = false
                } else {
                    withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) {
                        pulsing = true
                    }
                }
            }
    }
}

struct ArcSkeletonGrid: View {
    var regularWidth = false
    var ratio: CGFloat = 2 / 3
    var count = 9

    var body: some View {
        let minWidth: CGFloat = ratio > 1 ? (regularWidth ? 220 : 164) : (regularWidth ? 152 : 112)
        LazyVGrid(columns: [GridItem(.adaptive(minimum: minWidth), spacing: 12)], spacing: 14) {
            ForEach(0..<count, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 6) {
                    RoundedRectangle(cornerRadius: ArcRadius.md, style: .continuous)
                        .fill(ArcTheme.surfaceCard)
                        .aspectRatio(ratio, contentMode: .fit)
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(ArcTheme.surfaceCard)
                        .frame(height: 13)
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(ArcTheme.surfaceCard)
                        .frame(width: 72, height: 10)
                }
                .modifier(ArcShimmerModifier())
            }
        }
        .accessibilityHidden(true)
    }
}

struct ArcSkeletonRows: View {
    var count = 6
    var artworkWidth: CGFloat = 112
    var artworkRatio: CGFloat = 16 / 9

    var body: some View {
        VStack(spacing: 10) {
            ForEach(0..<count, id: \.self) { _ in
                HStack(spacing: 12) {
                    RoundedRectangle(cornerRadius: ArcRadius.sm, style: .continuous)
                        .fill(ArcTheme.surfaceCard)
                        .aspectRatio(artworkRatio, contentMode: .fit)
                        .frame(width: artworkWidth)
                    VStack(alignment: .leading, spacing: 8) {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(ArcTheme.surfaceCard)
                            .frame(height: 14)
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(ArcTheme.surfaceCard)
                            .frame(width: 110, height: 11)
                    }
                    Spacer(minLength: 0)
                }
                .padding(10)
                .background(ArcTheme.surfaceCard.opacity(0.55), in: RoundedRectangle(cornerRadius: ArcRadius.md, style: .continuous))
                .modifier(ArcShimmerModifier())
            }
        }
        .accessibilityHidden(true)
    }
}

struct ArcDelayControl: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double = 0.1

    private var isZero: Bool { abs(value) < 0.001 }

    private var formattedValue: String {
        if isZero { return "0.0 秒" }
        let rounded = (value * 10).rounded() / 10
        return String(format: "%+.1f 秒", rounded)
    }

    private func adjust(by delta: Double) {
        let next = ((value + delta) / step).rounded() * step
        let clamped = min(range.upperBound, max(range.lowerBound, next))
        value = abs(clamped) < 0.001 ? 0 : clamped
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(title)
                Spacer(minLength: 4)
                Text(formattedValue)
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(isZero ? .secondary : ArcTheme.accent)
                if !isZero {
                    Button("归零") { value = 0 }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(ArcTheme.accent)
                        .padding(.horizontal, 8)
                        .frame(minHeight: 28)
                        .background(ArcTheme.surfacePillSelected, in: Capsule())
                        .buttonStyle(ArcSpringPressStyle())
                        .accessibilityLabel("将\(title)归零")
                }
            }
            HStack(spacing: 6) {
                Button { adjust(by: -step) } label: {
                    Image(systemName: "minus")
                        .font(.caption.weight(.bold))
                        .frame(width: 32, height: 32)
                        .background(ArcTheme.surfacePill, in: Circle())
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(ArcSpringPressStyle())
                .disabled(value <= range.lowerBound + 0.001)
                .accessibilityLabel("减少\(title)")

                Slider(value: $value, in: range, step: step)
                    .accessibilityLabel(title)
                    .accessibilityValue(formattedValue)

                Button { adjust(by: step) } label: {
                    Image(systemName: "plus")
                        .font(.caption.weight(.bold))
                        .frame(width: 32, height: 32)
                        .background(ArcTheme.surfacePill, in: Circle())
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(ArcSpringPressStyle())
                .disabled(value >= range.upperBound - 0.001)
                .accessibilityLabel("增加\(title)")
            }
        }
    }
}

struct ArcLanguagePicker: View {
    let title: String
    @Binding var language: String
    var codes: [String] = ["", "zh", "en", "ja", "ko", "fr", "de", "es", "ru"]
    var emptyLabel = "自动"
    var customPlaceholder: String? = nil
    @State private var editingCode = false

    var body: some View {
        let selected: String? = editingCode || !codes.contains(language) ? nil : language
        Picker(title, selection: Binding(get: { selected }, set: { value in
            editingCode = value == nil
            if let value { language = value }
        })) {
            ForEach(codes, id: \.self) { code in
                Text(label(for: code)).tag(Optional(code))
            }
            Text("自定义语言代码").tag(nil as String?)
        }
        if selected == nil {
            TextField(customPlaceholder ?? "\(title)语言代码", text: $language)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
        }
    }

    private func label(for code: String) -> String {
        if code.isEmpty { return emptyLabel }
        switch code {
        case "zh-CN": return "简体中文（zh-CN）"
        case "zh-TW": return "繁体中文（zh-TW）"
        default:
            return Locale.current.localizedString(forIdentifier: code)
                ?? Locale.current.localizedString(forLanguageCode: code)
                ?? code
        }
    }
}

struct ArcSettingRowIcon: View {
    let symbol: String
    let tint: Color

    var body: some View {
        Image(systemName: symbol).font(.footnote.weight(.semibold))
            .foregroundStyle(tint).frame(width: 28, height: 28)
            .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: ArcRadius.xs, style: .continuous))
            .accessibilityHidden(true)
    }
}

struct ArcScrubber: View {
    let position: Double
    let duration: Double
    let buffered: Double
    let chapters: [Double]
    let editing: Bool
    let enabled: Bool
    let onChange: (Double, CGFloat) -> Void
    let onCommit: (Double) -> Void
    let onCancel: () -> Void
    var onAdjust: ((Double) -> Void)? = nil
    var adjustStep: Double = 10
    var onFineChange: ((Bool) -> Void)? = nil
    @State private var dragAnchor: DragAnchor?
    @State private var selectionFeedback = UISelectionFeedbackGenerator()
    @GestureState private var trackingDrag = false

    private var hasDuration: Bool { duration.isFinite && duration > 0 }

    private struct DragAnchor {
        let position: Double
        let x: CGFloat
        let fine: Bool
    }

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let height: CGFloat = editing ? 7 : 4
            let knob: CGFloat = editing ? 14 : 8
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.24)).frame(height: height)
                if hasDuration {
                    Capsule().fill(.white.opacity(0.46)).frame(width: width * fraction(buffered), height: height)
                    Capsule().fill(ArcTheme.progressGradient).frame(width: width * fraction(position), height: height)
                    ForEach(Array(chapters.enumerated()), id: \.offset) { _, time in
                        Capsule().fill(.black.opacity(0.72)).frame(width: 2, height: height)
                            .offset(x: min(max(0, width - 2), width * fraction(time)))
                    }
                    Circle().fill(.white).frame(width: knob)
                        .shadow(color: editing ? ArcTheme.accent.opacity(0.70) : .clear, radius: 5)
                        .offset(x: width * fraction(position) - knob / 2)
                }
            }
            .frame(maxHeight: .infinity).contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($trackingDrag) { _, tracking, _ in tracking = enabled }
                .onChanged { value in
                    guard enabled, width > 0 else { return }
                    let wasDragging = dragAnchor != nil
                    if !wasDragging { selectionFeedback.prepare() }
                    let target = dragTarget(value, width: width)
                    if wasDragging, chapters.contains(where: { min(position, target) < $0 && $0 <= max(position, target) }) {
                        selectionFeedback.selectionChanged()
                    }
                    onChange(target, min(1, max(0, value.location.x / width)))
                }
                .onEnded { value in
                    defer {
                        let hadAnchor = dragAnchor != nil
                        dragAnchor = nil
                        if hadAnchor { onFineChange?(false) }
                    }
                    if enabled, width > 0, hasDuration || value.translation.width != 0 {
                        onCommit(dragTarget(value, width: width))
                    } else {
                        onCancel()
                    }
                })
        }
        .frame(height: 44)
        .onChange(of: trackingDrag) { _, tracking in
            if !tracking, let previous = dragAnchor {
                dragAnchor = nil
                if previous.fine { onFineChange?(false) }
                onCancel()
            }
        }
        .animation(.spring(response: 0.22, dampingFraction: 0.78), value: editing)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("播放进度")
        .accessibilityValue(arcTime(position))
        .accessibilityAdjustableAction { direction in
            guard enabled else { return }
            let step = adjustStep.isFinite && adjustStep > 0 ? adjustStep : 10
            switch direction {
            case .increment: onAdjust?(step)
            case .decrement: onAdjust?(-step)
            @unknown default: break
            }
        }
    }

    private func fraction(_ seconds: Double) -> CGFloat {
        guard hasDuration, seconds.isFinite else { return 0 }
        return CGFloat(min(1, max(0, seconds / duration)))
    }

    private func dragTarget(_ value: DragGesture.Value, width: CGFloat) -> Double {
        let x = value.location.x
        let fine = value.translation.height < -32
        let anchor: DragAnchor
        if let previous = dragAnchor, previous.fine == fine {
            anchor = previous
        } else {
            let previous = dragAnchor
            let first = previous == nil
            let initial = first && hasDuration ? Double(min(1, max(0, x / width))) * duration : position
            let anchorX = first && !hasDuration ? value.startLocation.x : x
            anchor = DragAnchor(position: initial, x: anchorX, fine: fine)
            dragAnchor = anchor
            if let previous, previous.fine != fine {
                selectionFeedback.selectionChanged()
                onFineChange?(fine)
            } else if first, fine {
                selectionFeedback.selectionChanged()
                onFineChange?(true)
            }
        }
        let span = hasDuration ? duration : 300
        let target = max(0, anchor.position + Double((x - anchor.x) / width) * span * (fine ? 0.25 : 1))
        return hasDuration ? min(duration, target) : target
    }
}

func arcTime(_ seconds: Double) -> String {
    let time = Int(min(359_999, max(0, seconds.isFinite ? seconds : 0)))
    if time >= 3600 { return String(format: "%d:%02d:%02d", time / 3600, time / 60 % 60, time % 60) }
    return String(format: "%d:%02d", time / 60, time % 60)
}
