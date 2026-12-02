import SwiftUI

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

struct ArcBadge: View {
    let title: String
    var isVR = false

    var body: some View {
        Text(title)
            .font(.system(size: 10, weight: .bold)).monospacedDigit()
            .foregroundStyle(isVR ? Color(hex: 0xEDE9FE) : Color(hex: 0xE5E7EB))
            .padding(.horizontal, 6).frame(minHeight: 20)
            .background(Color(hex: isVR ? 0x452778 : 0x262932), in: shape)
            .overlay { shape.strokeBorder(isVR ? Color(hex: 0xC4B5FD).opacity(0.45) : .white.opacity(0.22)) }
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 5, style: .continuous) }
}

struct ArcGlassCircleButton: View {
    let title: String
    let symbol: String
    var size: CGFloat = 44
    var weight: Font.Weight = .semibold
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: symbol).labelStyle(.iconOnly)
                .font(.system(size: size >= 60 ? 22 : 16, weight: weight))
                .frame(width: size, height: size)
                .background(.ultraThinMaterial, in: Circle())
                .background(.black.opacity(0.28), in: Circle())
                .overlay { Circle().strokeBorder(ArcTheme.strokeGlass, lineWidth: 0.5).allowsHitTesting(false) }
                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct ArcFilterPill: View {
    let title: String
    var symbol: String? = nil
    var selected = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let symbol { Image(systemName: symbol).accessibilityHidden(true) }
                Text(title).lineLimit(1).monospacedDigit()
            }
            .font(.subheadline.weight(.semibold)).padding(.horizontal, 12).frame(minHeight: 32)
            .background(selected ? ArcTheme.surfacePillSelected : ArcTheme.surfacePill, in: Capsule())
            .overlay { Capsule().strokeBorder(selected ? ArcTheme.textPrimary.opacity(0.65) : .clear) }
            .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

struct ArcPosterCard<Content: View>: View {
    let title: String
    var subtitle: String? = nil
    @ViewBuilder let artwork: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            artwork()
            Text(title).font(.subheadline.weight(.semibold)).lineLimit(2)
            if let subtitle { Text(subtitle).font(.caption).foregroundStyle(ArcTheme.textSecondary).lineLimit(1) }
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
    @ViewBuilder let artwork: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            artwork()
                .overlay(alignment: .bottom) {
                    if let progress {
                        ProgressView(value: min(1, max(0, progress))).tint(ArcTheme.accent)
                            .padding(.horizontal, 6).padding(.bottom, 5)
                    }
                }
                .clipShape(.rect(cornerRadius: 14))
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline.weight(.semibold)).lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(ArcTheme.textSecondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                }
                if let remaining { Text(remaining).font(.caption).monospacedDigit().foregroundStyle(ArcTheme.textSecondary) }
            }
        }
    }
}

struct ArcSectionHeader: View {
    let title: String
    var action: (() -> Void)? = nil

    var body: some View {
        HStack {
            Text(title).font(.title3.bold()).accessibilityAddTraits(.isHeader)
            Spacer()
            if let action {
                Button("查看全部", systemImage: "chevron.right", action: action)
                    .labelStyle(.iconOnly).foregroundStyle(ArcTheme.textSecondary).frame(minWidth: 44, minHeight: 44)
            }
        }
    }
}

struct ArcLiveDrawerContainer<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        content()
            .background(ArcTheme.surfaceGlassTint, in: shape)
            .background(.ultraThinMaterial, in: shape)
            .clipShape(shape)
            .overlay { shape.strokeBorder(ArcTheme.strokeGlass, lineWidth: 0.5).allowsHitTesting(false) }
    }
}

struct ArcPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.headline).frame(maxWidth: .infinity, minHeight: 50)
            .foregroundStyle(ArcTheme.ctaForeground)
            .background(ArcTheme.textPrimary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .opacity(configuration.isPressed ? 0.82 : 1)
            .opacity(isEnabled ? 1 : 0.48)
    }
}

struct ArcScrubber: View {
    let position: Double
    let duration: Double
    let buffered: Double
    let chapters: [Double]
    let editing: Bool
    let enabled: Bool
    let onChange: (Double) -> Void
    let onCommit: (Double) -> Void
    var onAdjust: ((Double) -> Void)? = nil

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let height: CGFloat = editing ? 8 : 4
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.24)).frame(height: height)
                Capsule().fill(.white.opacity(0.48)).frame(width: width * fraction(buffered), height: height)
                Capsule().fill(ArcTheme.accent).frame(width: width * fraction(position), height: height)
                ForEach(Array(chapters.enumerated()), id: \.offset) { _, time in
                    Capsule().fill(.black.opacity(0.72)).frame(width: 2, height: height)
                        .offset(x: min(max(0, width - 2), width * fraction(time)))
                }
                Circle().fill(.white).frame(width: editing ? 13 : 9)
                    .offset(x: max(0, min(width - 12, width * fraction(position) - 5)))
            }
            .frame(maxHeight: .infinity).contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { if enabled { onChange(time(at: $0.location.x, width: width)) } }
                .onEnded { if enabled { onCommit(time(at: $0.location.x, width: width)) } })
        }
        .frame(height: 44)
        .animation(.spring(response: 0.22, dampingFraction: 0.78), value: editing)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("播放进度")
        .accessibilityValue(arcTime(position))
        .accessibilityAdjustableAction { direction in
            guard enabled else { return }
            switch direction {
            case .increment: onAdjust?(10)
            case .decrement: onAdjust?(-10)
            @unknown default: break
            }
        }
    }

    private func fraction(_ seconds: Double) -> CGFloat {
        guard duration > 0, seconds.isFinite else { return 0 }
        return CGFloat(min(1, max(0, seconds / duration)))
    }

    private func time(at x: CGFloat, width: CGFloat) -> Double {
        guard width > 0 else { return position }
        return Double(min(1, max(0, x / width))) * duration
    }
}

func arcTime(_ seconds: Double) -> String {
    let time = Int(min(359_999, max(0, seconds.isFinite ? seconds : 0)))
    if time >= 3600 { return String(format: "%d:%02d:%02d", time / 3600, time / 60 % 60, time % 60) }
    return String(format: "%d:%02d", time / 60, time % 60)
}
