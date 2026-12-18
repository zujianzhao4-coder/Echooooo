import SwiftUI

/// Cohesive motion curves, tactile button styles, and subtle GPU shimmer / halo helpers
/// that honor macOS `accessibilityReduceMotion`.
enum MotionTokens {
    static let snappySpring = Animation.spring(response: 0.26, dampingFraction: 0.82)
    static let fluidSpring = Animation.spring(response: 0.34, dampingFraction: 0.84)
    static let gentleSpring = Animation.spring(response: 0.42, dampingFraction: 0.86)
    static let cardSpring = fluidSpring
    static let tabSpring = snappySpring
    static let pillSpring = snappySpring
    static let quickFade = Animation.easeOut(duration: 0.16)
}

/// Tactile pressable button style that compresses gently on click without feeling sluggish.
struct TactilePressButtonStyle: ButtonStyle {
    var scale: CGFloat = 0.965
    var background: Color? = nil
    var cornerRadius: CGFloat = 8
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        Group {
            if let background {
                configuration.label
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5.5)
                    .background(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(background)
                    )
            } else {
                configuration.label
            }
        }
        .scaleEffect(configuration.isPressed && !reduceMotion ? scale : 1.0)
        .opacity(configuration.isPressed ? 0.90 : 1.0)
        .animation(reduceMotion ? nil : MotionTokens.snappySpring, value: configuration.isPressed)
    }
}

/// Subtle animated traveling pulse dot used along active sync pipelines.
struct PipelineFlowPulseConnector: View {
    let isActive: Bool
    var tint: Color = DesignTokens.Colors.accent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(isActive: Bool, tint: Color = DesignTokens.Colors.accent) {
        self.isActive = isActive
        self.tint = tint
    }

    init(isActive: Bool, color: Color) {
        self.isActive = isActive
        self.tint = color
    }

    var body: some View {
        if isActive && !reduceMotion {
            TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                let phase = (t * 0.9).truncatingRemainder(dividingBy: 1.0)
                ZStack(alignment: .leading) {
                    Capsule(style: .continuous)
                        .fill(tint.opacity(0.18))
                        .frame(width: 18, height: 2.5)
                    Circle()
                        .fill(tint)
                        .frame(width: 4.5, height: 4.5)
                        .offset(x: CGFloat(phase) * 13.5)
                }
                .frame(width: 18, height: 10)
            }
            .accessibilityHidden(true)
        } else {
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
    }
}

/// Concentric soft acoustic ripples for empty states and active discovery indicators.
struct AcousticRippleRings: View {
    var tint: Color = DesignTokens.Colors.accent
    var size: CGFloat = 120
    var active: Bool = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var animate = false

    init(tint: Color = DesignTokens.Colors.accent, size: CGFloat = 120, active: Bool = true) {
        self.tint = tint
        self.size = size
        self.active = active
    }

    init(color: Color, isActive: Bool = true, baseSize: CGFloat = 120) {
        self.tint = color
        self.size = baseSize
        self.active = isActive
    }

    var body: some View {
        ZStack {
            ForEach(0..<3, id: \.self) { ring in
                Circle()
                    .strokeBorder(tint.opacity(active ? (animate ? 0.04 : 0.24) : 0.14), lineWidth: 1.2)
                    .frame(width: size * (0.56 + CGFloat(ring) * 0.22), height: size * (0.56 + CGFloat(ring) * 0.22))
                    .scaleEffect(active && !reduceMotion ? (animate ? 1.10 : 0.94) : 1.0)
                    .animation(
                        active && !reduceMotion
                            ? .easeInOut(duration: 2.4).repeatForever(autoreverses: true).delay(Double(ring) * 0.35)
                            : nil,
                        value: animate
                    )
            }
        }
        .onAppear {
            if active && !reduceMotion {
                animate = true
            }
        }
    }
}
