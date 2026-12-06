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

struct ArcBadge: View {
    let title: String
    var isVR = false

    var body: some View {
        Text(title)
            .font(.system(size: 10, weight: .semibold, design: .rounded)).monospacedDigit()
            .foregroundStyle(isVR ? Color(hex: 0xEDE9FE) : Color(hex: 0xE5E7EB))
            .padding(.horizontal, 5.5).frame(height: 18)
            .background(isVR ? Color(hex: 0x6D28D9).opacity(0.52) : .black.opacity(0.58), in: shape)
            .background(.ultraThinMaterial, in: shape)
            .overlay { shape.strokeBorder(ArcTheme.artworkGloss, lineWidth: 0.5).allowsHitTesting(false) }
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 4.5, style: .continuous) }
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
                .background(.black.opacity(0.26), in: Circle())
                .background(.ultraThinMaterial, in: Circle())
                .overlay { Circle().strokeBorder(ArcTheme.glassGloss, lineWidth: 0.5).allowsHitTesting(false) }
                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(ArcSpringPressStyle())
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
            .font(.subheadline.weight(.semibold)).padding(.horizontal, 12).frame(minHeight: 30)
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
    var watched = false
    @ViewBuilder let artwork: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            artwork()
            HStack(spacing: 4) {
                Text(title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                if watched {
                    Image(systemName: "checkmark.circle.fill").font(.caption2)
                        .foregroundStyle(ArcTheme.watched).accessibilityLabel("已观看")
                }
            }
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
                        ArcHairlineProgress(value: progress)
                            .padding(.horizontal, 8).padding(.bottom, 6)
                            .frame(height: 32, alignment: .bottom)
                            .background(alignment: .bottom) {
                                LinearGradient(colors: [.clear, .black.opacity(0.72)], startPoint: .top, endPoint: .bottom)
                                    .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 14, bottomTrailingRadius: 14))
                            }
                    }
                }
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
        if let action {
            Button(action: action) {
                HStack(spacing: 7) {
                    Text(title).font(.title3.bold()).accessibilityAddTraits(.isHeader)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(ArcTheme.textSecondary)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            Text(title).font(.title3.bold()).accessibilityAddTraits(.isHeader)
        }
    }
}

struct ArcLiveDrawerContainer<Content: View>: View {
    var horizontal = false
    @ViewBuilder let content: () -> Content

    var body: some View {
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: horizontal ? 22 : 24, bottomLeadingRadius: horizontal ? 22 : 0,
            bottomTrailingRadius: horizontal ? 22 : 0, topTrailingRadius: horizontal ? 22 : 24
        )
        content()
            .background(ArcTheme.surfaceGlassTint, in: shape)
            .background(.ultraThinMaterial, in: shape)
            .clipShape(shape)
            .overlay { shape.strokeBorder(ArcTheme.strokeGlass, lineWidth: 0.5).allowsHitTesting(false) }
    }
}

struct ArcDrawerGroup<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
            content()
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.06), in: shape)
        .overlay { shape.strokeBorder(ArcTheme.strokeGlass, lineWidth: 0.5).allowsHitTesting(false) }
    }
}

struct ArcSpringPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.93 : 1)
            .opacity(configuration.isPressed ? 0.86 : 1)
            .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.72), value: configuration.isPressed)
    }
}

struct ArcPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var width: CGFloat? = nil
    var height: CGFloat = 50

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.headline).frame(minWidth: width, maxWidth: width ?? .infinity, minHeight: height)
            .foregroundStyle(Color(hex: 0x08090C))
            .background(.white, in: Capsule())
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .opacity(isEnabled ? 1 : 0.48)
            .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.72), value: configuration.isPressed)
    }
}

struct ArcHairlineProgress: View {
    let value: Double

    var body: some View {
        let fraction = min(1, max(0, value))
        GeometryReader { proxy in
            Capsule().fill(.white.opacity(0.24))
                .overlay(alignment: .leading) {
                    Capsule().fill(ArcTheme.accent).frame(width: proxy.size.width * fraction)
                }
        }
        .frame(height: 3)
        .accessibilityLabel("播放进度")
        .accessibilityValue(fraction.formatted(.percent.precision(.fractionLength(0))))
    }
}

struct ArcShimmerModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.overlay {
            if !reduceMotion {
                PhaseAnimator([false, true]) { phase in
                    GeometryReader { proxy in
                        Rectangle().fill(LinearGradient(colors: [.clear, .white.opacity(0.12), .clear],
                                                       startPoint: .leading, endPoint: .trailing))
                            .frame(width: proxy.size.width * 0.55, height: proxy.size.height * 2)
                            .rotationEffect(.degrees(20))
                            .position(x: proxy.size.width * (phase ? 1.75 : -0.75), y: proxy.size.height / 2)
                    }
                } animation: { phase in
                    phase ? .linear(duration: 1.35) : .linear(duration: 0)
                }
                .clipped().allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }
}

struct ArcSettingRowIcon: View {
    let symbol: String
    let tint: Color

    var body: some View {
        Image(systemName: symbol).font(.system(size: 14, weight: .semibold))
            .foregroundStyle(tint).frame(width: 28, height: 28)
            .background(tint.opacity(0.20), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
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
    @State private var dragAnchor: DragAnchor?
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
            let height: CGFloat = editing ? 8 : 4
            let knob: CGFloat = editing ? 15 : 8
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.24)).frame(height: height)
                if hasDuration {
                    Capsule().fill(.white.opacity(0.48)).frame(width: width * fraction(buffered), height: height)
                    Capsule().fill(ArcTheme.accent).frame(width: width * fraction(position), height: height)
                    ForEach(Array(chapters.enumerated()), id: \.offset) { _, time in
                        Capsule().fill(.black.opacity(0.72)).frame(width: 2, height: height)
                            .offset(x: min(max(0, width - 2), width * fraction(time)))
                    }
                    Circle().fill(.white).frame(width: knob)
                        .shadow(color: editing ? ArcTheme.accent.opacity(0.75) : .clear, radius: 5)
                        .offset(x: width * fraction(position) - knob / 2)
                }
            }
            .frame(maxHeight: .infinity).contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($trackingDrag) { _, tracking, _ in tracking = enabled }
                .onChanged { value in
                    guard enabled, width > 0 else { return }
                    let wasDragging = dragAnchor != nil
                    let target = dragTarget(value, width: width)
                    if wasDragging, chapters.contains(where: { min(position, target) < $0 && $0 <= max(position, target) }) {
                        UISelectionFeedbackGenerator().selectionChanged()
                    }
                    onChange(target, min(1, max(0, value.location.x / width)))
                }
                .onEnded { value in
                    defer { dragAnchor = nil }
                    if enabled, width > 0, hasDuration || value.translation.width != 0 {
                        onCommit(dragTarget(value, width: width))
                    } else {
                        onCancel()
                    }
                })
        }
        .frame(height: 44)
        .onChange(of: trackingDrag) { _, tracking in
            if !tracking, dragAnchor != nil {
                dragAnchor = nil
                onCancel()
            }
        }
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
            let first = dragAnchor == nil
            let initial = first && hasDuration ? Double(min(1, max(0, x / width))) * duration : position
            let anchorX = first && !hasDuration ? value.startLocation.x : x
            anchor = DragAnchor(position: initial, x: anchorX, fine: fine)
            dragAnchor = anchor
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
