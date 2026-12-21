#if os(iOS) && canImport(ActivityKit)
import ActivityKit
import AppIntents
import EchoBeanCore
import SwiftUI
import UIKit
import WidgetKit

// MARK: - Echooooo Adaptive Ceramic Palette for Live Activities

private enum EchoLivePalette {
    // Light Mode Warm Ceramic
    static let ceramicCanvas = Color(red: 246.0 / 255.0, green: 246.0 / 255.0, blue: 243.0 / 255.0)
    static let ceramicWell = Color(red: 237.0 / 255.0, green: 237.0 / 255.0, blue: 232.0 / 255.0)
    static let inkPrimary = Color(red: 17.0 / 255.0, green: 24.0 / 255.0, blue: 39.0 / 255.0)
    static let inkSecondary = Color(red: 75.0 / 255.0, green: 85.0 / 255.0, blue: 99.0 / 255.0)
    static let hairlineLight = Color(red: 17.0 / 255.0, green: 24.0 / 255.0, blue: 39.0 / 255.0).opacity(0.14)

    // Dark Mode Deep Ceramic
    static let darkCanvasTop = Color(red: 28.0 / 255.0, green: 33.0 / 255.0, blue: 44.0 / 255.0)
    static let darkCanvasBottom = Color(red: 20.0 / 255.0, green: 24.0 / 255.0, blue: 33.0 / 255.0)
    static let darkWell = Color.white.opacity(0.08)
    static let darkInkPrimary = Color.white.opacity(0.95)
    static let darkInkSecondary = Color.white.opacity(0.68)
    static let hairlineDark = Color.white.opacity(0.18)

    // Echooooo Brand Accents
    static let emerald = Color(red: 13.0 / 255.0, green: 148.0 / 255.0, blue: 136.0 / 255.0)       // #0D9488
    static let emeraldBright = Color(red: 45.0 / 255.0, green: 212.0 / 255.0, blue: 191.0 / 255.0) // #2DD4BF
    static let coral = Color(red: 229.0 / 255.0, green: 72.0 / 255.0, blue: 77.0 / 255.0)          // #E5484D
    static let coralBright = Color(red: 251.0 / 255.0, green: 113.0 / 255.0, blue: 133.0 / 255.0)  // #FB7185
    static let amber = Color(red: 217.0 / 255.0, green: 119.0 / 255.0, blue: 6.0 / 255.0)          // #D97706
    static let amberBright = Color(red: 251.0 / 255.0, green: 191.0 / 255.0, blue: 36.0 / 255.0)   // #FBBF24
    static let amberSoftBg = Color(red: 254.0 / 255.0, green: 243.0 / 255.0, blue: 199.0 / 255.0)  // #FEF3C7
    static let emeraldSoftBg = Color(red: 204.0 / 255.0, green: 251.0 / 255.0, blue: 241.0 / 255.0)
    static let coralSoftBg = Color(red: 255.0 / 255.0, green: 228.0 / 255.0, blue: 230.0 / 255.0)

    static func accent(for phase: EchoLiveActivityPhase, onDarkCutout: Bool) -> Color {
        switch phase {
        case .recording:
            return onDarkCutout ? coralBright : coral
        case .paused:
            return onDarkCutout ? amberBright : amber
        case .transcribing, .syncing, .completed:
            return onDarkCutout ? emeraldBright : emerald
        }
    }

    static func softPillBackground(for phase: EchoLiveActivityPhase, isDark: Bool) -> Color {
        if isDark {
            switch phase {
            case .recording: return coralBright.opacity(0.18)
            case .paused: return amberBright.opacity(0.18)
            case .transcribing, .syncing, .completed: return emeraldBright.opacity(0.18)
            }
        }
        switch phase {
        case .recording: return coralSoftBg
        case .paused: return amberSoftBg
        case .transcribing, .syncing, .completed: return emeraldSoftBg
        }
    }
}

private enum EchoLiveTimeFormatter {
    static func mmss(_ seconds: Int) -> String {
        let clamped = max(0, seconds)
        let hours = clamped / 3600
        let mins = (clamped % 3600) / 60
        let secs = clamped % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, mins, secs)
        }
        return String(format: "%d:%02d", mins, secs)
    }

    static func showsHours(for state: EchoRecordingActivityAttributes.ContentState) -> Bool {
        if state.phase == .recording {
            return Date().timeIntervalSince(state.timerAnchorDate) >= 3600
        }
        return state.frozenElapsedSeconds >= 3600
    }

    static func timerRange(from anchor: Date) -> ClosedRange<Date> {
        let safeAnchor = min(anchor, Date())
        return safeAnchor...safeAnchor.addingTimeInterval(24 * 3600)
    }
}

// MARK: - Reusable Acoustic Visualizers

/// Crisp 5-bar miniature acoustic crest mark (pure SwiftUI capsules, zero clipping).
private struct EchoIslandCrestGlyph: View {
    let phase: EchoLiveActivityPhase
    let onDarkCutout: Bool
    var height: CGFloat = 14
    var barWidth: CGFloat = 2.2
    var spacing: CGFloat = 1.8

    private var ratios: [CGFloat] {
        switch phase {
        case .recording: return [0.45, 0.84, 1.0, 0.72, 0.48]
        case .paused: return [0.36, 0.44, 0.52, 0.44, 0.36]
        case .transcribing, .syncing: return [0.50, 0.92, 0.65, 0.90, 0.50]
        case .completed: return [0.42, 0.68, 0.94, 0.68, 0.42]
        }
    }

    var body: some View {
        HStack(spacing: spacing) {
            ForEach(Array(ratios.enumerated()), id: \.offset) { idx, ratio in
                Capsule(style: .continuous)
                    .fill(barColor(index: idx))
                    .frame(width: barWidth, height: max(3.5, height * ratio))
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }

    private func barColor(index: Int) -> Color {
        switch phase {
        case .recording:
            if index == 2 {
                return onDarkCutout ? EchoLivePalette.coralBright : EchoLivePalette.coral
            }
            return onDarkCutout ? EchoLivePalette.emeraldBright : EchoLivePalette.emerald
        case .paused:
            return onDarkCutout ? EchoLivePalette.amberBright : EchoLivePalette.amber
        case .transcribing, .syncing, .completed:
            return onDarkCutout ? EchoLivePalette.emeraldBright : EchoLivePalette.emerald
        }
    }
}

/// Multi-bar acoustic level meter rendered cleanly on both the Lock Screen ceramic tray
/// and the Expanded Dynamic Island cutout.
private struct EchoLiveAcousticBarStrip: View {
    let state: EchoRecordingActivityAttributes.ContentState
    let barCount: Int
    let barHeight: CGFloat
    let onDarkCutout: Bool

    var body: some View {
        HStack(alignment: .center, spacing: onDarkCutout ? 3.0 : 3.2) {
            ForEach(0..<barCount, id: \.self) { index in
                let level = barLevel(at: index)
                Capsule(style: .continuous)
                    .fill(barFill(at: index, level: level))
                    .frame(maxWidth: .infinity)
                    .frame(height: max(4, barHeight * level))
            }
        }
        .frame(height: barHeight)
        .accessibilityHidden(true)
    }

    private func barLevel(at index: Int) -> CGFloat {
        let half = Double(max(1, barCount - 1)) * 0.5
        let dist = abs(Double(index) - half) / max(1.0, half)
        let bell = 0.28 + 0.72 * cos(dist * .pi * 0.5)

        switch state.phase {
        case .recording:
            let samples = state.levelBars.isEmpty
                ? [0.28, 0.52, 0.78, 0.92, 0.74, 0.48, 0.26]
                : state.levelBars
            let scaledPos = (Double(index) / Double(max(1, barCount - 1))) * Double(max(0, samples.count - 1))
            let lowIdx = Int(floor(scaledPos))
            let highIdx = min(samples.count - 1, lowIdx + 1)
            let frac = scaledPos - Double(lowIdx)
            let interpolated = samples[lowIdx] * (1.0 - frac) + samples[highIdx] * frac
            let base = state.isSpeechActive ? max(0.24, min(1.0, interpolated)) : 0.22
            return CGFloat(max(0.16, min(1.0, base * bell)))

        case .paused:
            return CGFloat(0.18 + 0.16 * bell)

        case .transcribing, .syncing:
            let wave = 0.45 + 0.45 * sin(Double(index) * 0.75)
            return CGFloat(max(0.20, min(0.92, wave * bell)))

        case .completed:
            return CGFloat(0.24 + 0.34 * bell)
        }
    }

    private func barFill(at index: Int, level: CGFloat) -> AnyShapeStyle {
        switch state.phase {
        case .recording:
            if state.isSpeechActive {
                let isCenterAccent = level > 0.72
                if onDarkCutout {
                    return AnyShapeStyle(
                        LinearGradient(
                            colors: isCenterAccent
                                ? [EchoLivePalette.emeraldBright, EchoLivePalette.coralBright]
                                : [EchoLivePalette.emerald.opacity(0.9), EchoLivePalette.emeraldBright],
                            startPoint: .bottom,
                            endPoint: .top
                        )
                    )
                } else {
                    return AnyShapeStyle(
                        LinearGradient(
                            colors: isCenterAccent
                                ? [EchoLivePalette.emerald, EchoLivePalette.coral]
                                : [EchoLivePalette.emerald, EchoLivePalette.emeraldBright],
                            startPoint: .bottom,
                            endPoint: .top
                        )
                    )
                }
            }
            return AnyShapeStyle(
                onDarkCutout
                    ? Color.white.opacity(0.32)
                    : EchoLivePalette.inkPrimary.opacity(0.20)
            )

        case .paused:
            return AnyShapeStyle(
                (onDarkCutout ? EchoLivePalette.amberBright : EchoLivePalette.amber).opacity(0.55)
            )

        case .transcribing, .syncing:
            return AnyShapeStyle(
                (onDarkCutout ? EchoLivePalette.emeraldBright : EchoLivePalette.emerald).opacity(0.82)
            )

        case .completed:
            return AnyShapeStyle(
                (onDarkCutout ? EchoLivePalette.emeraldBright : EchoLivePalette.emerald).opacity(0.68)
            )
        }
    }
}

/// Crisp live timer text that ticks natively at 60fps via `Text(timerInterval:)` while recording,
/// switches automatically to `H:MM:SS` past 60 minutes, and degrades honestly when `isStale`.
private struct EchoLiveTimerText: View {
    let state: EchoRecordingActivityAttributes.ContentState
    let fontSize: CGFloat
    let color: Color
    var isStale: Bool = false
    var compactMinWidth: CGFloat? = nil
    var compactMaxWidth: CGFloat? = nil

    var body: some View {
        Group {
            if isStale && state.phase == .recording {
                Text("待刷新")
                    .font(.system(size: max(11, fontSize - 2), weight: .semibold, design: .rounded))
                    .foregroundStyle(color.opacity(0.62))
            } else if state.phase == .recording {
                Text(
                    timerInterval: EchoLiveTimeFormatter.timerRange(from: state.timerAnchorDate),
                    countsDown: false,
                    showsHours: EchoLiveTimeFormatter.showsHours(for: state)
                )
                .font(.system(size: fontSize, weight: .semibold, design: .rounded))
                .foregroundStyle(color)
            } else {
                Text(EchoLiveTimeFormatter.mmss(state.frozenElapsedSeconds))
                    .font(.system(size: fontSize, weight: .semibold, design: .rounded))
                    .foregroundStyle(color)
            }
        }
        .monospacedDigit()
        .multilineTextAlignment(.trailing)
        .lineLimit(1)
        .minimumScaleFactor(0.72)
        .modifier(OptionalCompactFrame(minWidth: compactMinWidth, maxWidth: compactMaxWidth))
    }
}

private struct OptionalCompactFrame: ViewModifier {
    let minWidth: CGFloat?
    let maxWidth: CGFloat?

    func body(content: Content) -> some View {
        if minWidth != nil || maxWidth != nil {
            content.frame(minWidth: minWidth, maxWidth: maxWidth, alignment: .trailing)
        } else {
            content
        }
    }
}

/// Status badge shown instead of a meaningless `0:00` timer for transient sync/clip pulses.
private struct EchoTransientStatusBadge: View {
    let phase: EchoLiveActivityPhase
    let onDarkCutout: Bool

    private var symbolName: String {
        switch phase {
        case .transcribing: return "sparkles"
        case .syncing: return "arrow.triangle.2.circlepath"
        case .completed: return "checkmark.circle.fill"
        case .recording: return "waveform"
        case .paused: return "pause.fill"
        }
    }

    var body: some View {
        let tint = EchoLivePalette.accent(for: phase, onDarkCutout: onDarkCutout)
        HStack(spacing: 4) {
            Image(systemName: symbolName)
                .font(.system(size: 11.5, weight: .bold))
            Text(phase.shortTitle)
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(
            EchoLivePalette.softPillBackground(for: phase, isDark: onDarkCutout),
            in: Capsule()
        )
    }
}

// MARK: - Lock Screen / StandBy Live Activity Card (Adaptive Light/Dark + Always-On Display)

private struct EchoLockScreenLiveBannerView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced

    let state: EchoRecordingActivityAttributes.ContentState
    let isStale: Bool

    private var isDark: Bool { colorScheme == .dark }
    private var inkPrimary: Color { isDark ? EchoLivePalette.darkInkPrimary : EchoLivePalette.inkPrimary }
    private var inkSecondary: Color { isDark ? EchoLivePalette.darkInkSecondary : EchoLivePalette.inkSecondary }
    private var hairlineColor: Color { isDark ? EchoLivePalette.hairlineDark : EchoLivePalette.hairlineLight }
    private var accentColor: Color {
        EchoLivePalette.accent(for: state.phase, onDarkCutout: isDark)
    }
    private var emeraldAccent: Color {
        isDark ? EchoLivePalette.emeraldBright : EchoLivePalette.emerald
    }
    private var amberAccent: Color {
        isDark ? EchoLivePalette.amberBright : EchoLivePalette.amber
    }
    private var showsTransientStatus: Bool {
        state.isTransient || state.phase == .syncing || state.phase == .transcribing
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            // Row 1: Brand Crest + Live Status + Engine Badge | 60fps Timer (or Transient Badge) + Highlight Counter
            HStack(alignment: .center, spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(
                            isLuminanceReduced
                                ? Color.clear
                                : EchoLivePalette.softPillBackground(for: state.phase, isDark: isDark)
                        )
                        .frame(width: 34, height: 34)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(accentColor.opacity(isLuminanceReduced ? 0.35 : 0.26), lineWidth: 0.9)
                        )
                    EchoIslandCrestGlyph(
                        phase: state.phase,
                        onDarkCutout: isDark,
                        height: 15,
                        barWidth: 2.3,
                        spacing: 1.8
                    )
                    .opacity(isLuminanceReduced ? 0.65 : 1.0)
                }

                VStack(alignment: .leading, spacing: 2.5) {
                    HStack(spacing: 6) {
                        Text("Echooooo")
                            .font(.system(size: 14, weight: .bold, design: .rounded))
                            .foregroundStyle(inkPrimary)
                            .lineLimit(1)

                        HStack(spacing: 4) {
                            Circle()
                                .fill(isStale && state.phase == .recording ? inkSecondary : accentColor)
                                .frame(width: 6, height: 6)
                            Text(isStale && state.phase == .recording ? "待刷新" : state.phase.shortTitle)
                                .font(.system(size: 10.5, weight: .bold, design: .rounded))
                                .foregroundStyle(isStale && state.phase == .recording ? inkSecondary : accentColor)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(
                            isLuminanceReduced
                                ? Color.clear
                                : EchoLivePalette.softPillBackground(for: state.phase, isDark: isDark),
                            in: Capsule()
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(
                                    isLuminanceReduced ? accentColor.opacity(0.35) : Color.clear,
                                    lineWidth: 0.75
                                )
                        )
                    }

                    HStack(spacing: 4) {
                        Image(systemName: state.isMacConnected ? "laptopcomputer" : "waveform.circle")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(emeraldAccent)
                        Text(state.engineBadge)
                            .font(.system(size: 11, weight: .medium, design: .rounded))
                            .foregroundStyle(inkSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }

                Spacer(minLength: 4)

                VStack(alignment: .trailing, spacing: 3) {
                    if showsTransientStatus {
                        EchoTransientStatusBadge(phase: state.phase, onDarkCutout: isDark)
                    } else {
                        EchoLiveTimerText(
                            state: state,
                            fontSize: 21,
                            color: inkPrimary,
                            isStale: isStale
                        )
                    }

                    if state.highlightCount > 0 {
                        HStack(spacing: 3) {
                            Image(systemName: "star.fill")
                                .font(.system(size: 9, weight: .bold))
                            Text("\(state.highlightCount) 重点")
                                .font(.system(size: 10.5, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .lineLimit(1)
                        }
                        .foregroundStyle(amberAccent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            isLuminanceReduced
                                ? Color.clear
                                : (isDark ? EchoLivePalette.amberBright.opacity(0.18) : EchoLivePalette.amberSoftBg),
                            in: Capsule()
                        )
                    } else {
                        Text(state.sourceLabel)
                            .font(.system(size: 10, weight: .medium, design: .rounded))
                            .foregroundStyle(inkSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }

            // Row 2: Recessed Adaptive Ceramic Waveform Tray (protected waveform minWidth + trailing caption cap)
            HStack(spacing: 10) {
                EchoLiveAcousticBarStrip(
                    state: state,
                    barCount: 20,
                    barHeight: 22,
                    onDarkCutout: isDark
                )
                .frame(minWidth: 96, maxWidth: .infinity)
                .opacity(isLuminanceReduced ? 0.45 : 1.0)

                Text(waveformStatusCaption)
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(
                        state.phase == .recording && state.isSpeechActive
                            ? emeraldAccent
                            : inkSecondary
                    )
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 130, alignment: .trailing)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                (isLuminanceReduced ? Color.clear : (isDark ? EchoLivePalette.darkWell : EchoLivePalette.ceramicWell.opacity(0.88))),
                in: RoundedRectangle(cornerRadius: 13, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(
                        isDark ? Color.white.opacity(isLuminanceReduced ? 0.16 : 0.10) : Color.white.opacity(0.85),
                        lineWidth: 0.75
                    )
            )

            // Row 3: Interactive Native AppIntent Controls
            if state.phase.isSessionControllable {
                HStack(spacing: 8) {
                    Button(intent: MarkLiveActivityHighlightIntent()) {
                        HStack(spacing: 4) {
                            Image(systemName: "star.fill")
                                .font(.system(size: 11, weight: .bold))
                            Text(state.highlightCount > 0 ? "标重点 · \(state.highlightCount)" : "标重点")
                                .font(.system(size: 12, weight: .bold, design: .rounded))
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .foregroundStyle(amberAccent)
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .padding(.horizontal, 6)
                        .background(
                            isLuminanceReduced
                                ? Color.clear
                                : (isDark ? EchoLivePalette.amberBright.opacity(0.18) : EchoLivePalette.amberSoftBg),
                            in: Capsule()
                        )
                        .overlay(
                            Capsule().strokeBorder(amberAccent.opacity(0.32), lineWidth: 0.9)
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("标记重点")
                    .accessibilityHint("在不打开 App 的情况下为当前录音打星标重点")

                    if !state.isRemotePassport {
                        if state.phase == .recording {
                            Button(intent: PauseLiveActivityRecordingIntent()) {
                                HStack(spacing: 4) {
                                    Image(systemName: "pause.fill")
                                        .font(.system(size: 11, weight: .bold))
                                    Text("暂停")
                                        .font(.system(size: 12, weight: .bold, design: .rounded))
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.8)
                                }
                                .foregroundStyle(inkPrimary)
                                .frame(maxWidth: .infinity, minHeight: 40)
                                .padding(.horizontal, 6)
                                .background(
                                    isLuminanceReduced
                                        ? Color.clear
                                        : (isDark ? Color.white.opacity(0.16) : Color.white),
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule().strokeBorder(hairlineColor, lineWidth: 1.0)
                                )
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("暂停录音")
                            .accessibilityHint("在后台暂停当前录音并保存已录片段")
                        } else {
                            Button(intent: ResumeLiveActivityRecordingIntent()) {
                                HStack(spacing: 4) {
                                    Image(systemName: "play.fill")
                                        .font(.system(size: 11, weight: .bold))
                                    Text("继续")
                                        .font(.system(size: 12, weight: .bold, design: .rounded))
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.8)
                                }
                                .foregroundStyle(inkPrimary)
                                .frame(maxWidth: .infinity, minHeight: 40)
                                .padding(.horizontal, 6)
                                .background(
                                    isLuminanceReduced
                                        ? Color.clear
                                        : (isDark ? Color.white.opacity(0.16) : Color.white),
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule().strokeBorder(hairlineColor, lineWidth: 1.0)
                                )
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("继续录音")
                            .accessibilityHint("打开 Echooooo 并恢复已暂停的录音")
                        }
                    }

                    Button(intent: StopLiveActivityRecordingIntent()) {
                        HStack(spacing: 4) {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 10.5, weight: .bold))
                            Text(state.isRemotePassport ? "停止工牌" : "停止归档")
                                .font(.system(size: 12, weight: .bold, design: .rounded))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .foregroundStyle(isLuminanceReduced ? EchoLivePalette.coralBright : .white)
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .padding(.horizontal, 6)
                        .background(
                            isLuminanceReduced ? Color.clear : EchoLivePalette.coral,
                            in: Capsule()
                        )
                        .overlay(
                            Capsule().strokeBorder(
                                isLuminanceReduced ? EchoLivePalette.coralBright.opacity(0.55) : Color.clear,
                                lineWidth: 0.9
                            )
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(state.isRemotePassport ? "停止工牌录音" : "停止并归档录音")
                    .accessibilityHint("结束当前录音并保存至同步队列")
                }
            } else {
                HStack(spacing: 8) {
                    Image(systemName: state.phase == .completed ? "checkmark.circle.fill" : "sparkles")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(emeraldAccent)
                    Text(state.detailLine.isEmpty ? "已安全归档至 Echooooo，点击查看纪要" : state.detailLine)
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .foregroundStyle(inkSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    Button(intent: OpenEchoRecordsFromIslandIntent()) {
                        Text("查看记录")
                            .font(.system(size: 11.5, weight: .bold, design: .rounded))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 36)
                            .background(
                                isLuminanceReduced ? Color.clear : EchoLivePalette.emerald,
                                in: Capsule()
                            )
                            .overlay(
                                Capsule().strokeBorder(
                                    isLuminanceReduced ? emeraldAccent.opacity(0.6) : Color.clear,
                                    lineWidth: 0.9
                                )
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("查看记录")
                    .accessibilityHint("打开 Echooooo 查看今日记录与转写")
                }
            }
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 14)
        .background {
            if isLuminanceReduced {
                Color.clear
            } else if isDark {
                LinearGradient(
                    colors: [EchoLivePalette.darkCanvasTop.opacity(0.95), EchoLivePalette.darkCanvasBottom.opacity(0.95)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            } else {
                LinearGradient(
                    colors: [Color.white.opacity(0.94), EchoLivePalette.ceramicCanvas.opacity(0.92)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
        }
    }

    private var waveformStatusCaption: String {
        if !state.detailLine.isEmpty {
            return state.detailLine
        }
        switch state.phase {
        case .recording:
            return state.isSpeechActive ? "实时拾音" : "静音待命"
        case .paused:
            return "前段已存"
        case .transcribing:
            return "本地转写"
        case .syncing:
            return "静默回传"
        case .completed:
            return "归档完成"
        }
    }
}

// MARK: - ActivityKit Live Activity Widget Configuration

@available(iOS 17.0, *)
struct EchoRecordingLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: EchoRecordingActivityAttributes.self) { context in
            // Lock Screen / StandBy Adaptive Ceramic Live Activity Card
            EchoLockScreenLiveBannerView(state: context.state, isStale: context.isStale)
                .activityBackgroundTint(Color(uiColor: .secondarySystemBackground).opacity(0.88))
                .activitySystemActionForegroundColor(Color(uiColor: .label))
                .widgetURL(liveActivityURL(for: context.state, source: "lockscreen_live"))
        } dynamicIsland: { context in
            let state = context.state
            let accent = EchoLivePalette.accent(for: state.phase, onDarkCutout: true)
            let showsTransientStatus = state.isTransient || state.phase == .syncing || state.phase == .transcribing

            return DynamicIsland {
                // Expanded Top Leading: Echooooo acoustic mark + brand + live status
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 8) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.white.opacity(0.12))
                                .frame(width: 28, height: 28)
                            EchoIslandCrestGlyph(
                                phase: state.phase,
                                onDarkCutout: true,
                                height: 13,
                                barWidth: 2.0,
                                spacing: 1.6
                            )
                        }

                        VStack(alignment: .leading, spacing: 1.5) {
                            Text("Echooooo")
                                .font(.system(size: 13.5, weight: .bold, design: .rounded))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(context.isStale && state.phase == .recording ? Color.white.opacity(0.5) : accent)
                                    .frame(width: 5.5, height: 5.5)
                                Text(context.isStale && state.phase == .recording ? "待刷新" : state.phase.shortTitle)
                                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                    .foregroundStyle(context.isStale && state.phase == .recording ? .white.opacity(0.65) : accent)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .padding(.leading, 2)
                }

                // Expanded Top Trailing: Crisp monospaced 60fps timer (or transient status) + highlight counter
                DynamicIslandExpandedRegion(.trailing) {
                    VStack(alignment: .trailing, spacing: 2.5) {
                        if showsTransientStatus {
                            EchoTransientStatusBadge(phase: state.phase, onDarkCutout: true)
                        } else {
                            EchoLiveTimerText(
                                state: state,
                                fontSize: 19,
                                color: .white,
                                isStale: context.isStale
                            )
                        }

                        if state.highlightCount > 0 {
                            HStack(spacing: 3) {
                                Image(systemName: "star.fill")
                                    .font(.system(size: 9, weight: .bold))
                                Text("\(state.highlightCount) 重点")
                                    .font(.system(size: 10.5, weight: .bold, design: .rounded))
                                    .monospacedDigit()
                                    .lineLimit(1)
                            }
                            .foregroundStyle(EchoLivePalette.amberBright)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 1.5)
                            .background(EchoLivePalette.amberBright.opacity(0.18), in: Capsule())
                        } else {
                            Text(state.sourceLabel)
                                .font(.system(size: 10, weight: .medium, design: .rounded))
                                .foregroundStyle(.white.opacity(0.65))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    .padding(.trailing, 2)
                }

                // Expanded Center: Full-width Mac SenseVoice badge + 21-bar organic acoustic meter
                DynamicIslandExpandedRegion(.center) {
                    VStack(spacing: 6) {
                        HStack(spacing: 5) {
                            Image(systemName: state.isMacConnected ? "laptopcomputer" : "waveform.circle")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(EchoLivePalette.emeraldBright)
                            Text(state.engineBadge)
                                .font(.system(size: 11, weight: .medium, design: .rounded))
                                .foregroundStyle(.white.opacity(0.76))
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .minimumScaleFactor(0.85)
                            Spacer(minLength: 6)
                            if !state.detailLine.isEmpty {
                                Text(state.detailLine)
                                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                    .foregroundStyle(
                                        state.detailLine.hasPrefix("重点")
                                            ? EchoLivePalette.amberBright
                                            : EchoLivePalette.emeraldBright
                                    )
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .minimumScaleFactor(0.85)
                                    .layoutPriority(1)
                            }
                        }

                        EchoLiveAcousticBarStrip(
                            state: state,
                            barCount: 21,
                            barHeight: 16,
                            onDarkCutout: true
                        )
                    }
                    .padding(.horizontal, 4)
                    .padding(.top, 2)
                }

                // Expanded Bottom: Interactive native iOS 17+ AppIntent pill buttons
                DynamicIslandExpandedRegion(.bottom) {
                    if state.phase.isSessionControllable {
                        HStack(spacing: 8) {
                            Button(intent: MarkLiveActivityHighlightIntent()) {
                                HStack(spacing: 4) {
                                    Image(systemName: "star.fill")
                                        .font(.system(size: 11, weight: .bold))
                                    Text(state.highlightCount > 0 ? "标重点 \(state.highlightCount)" : "标重点")
                                        .font(.system(size: 12, weight: .bold, design: .rounded))
                                        .monospacedDigit()
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.8)
                                }
                                .foregroundStyle(EchoLivePalette.amberBright)
                                .frame(maxWidth: .infinity, minHeight: 36)
                                .padding(.horizontal, 6)
                                .background(EchoLivePalette.amberBright.opacity(0.18), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("标记重点")
                            .accessibilityHint("在不打开 App 的情况下为当前录音打星标重点")

                            if !state.isRemotePassport {
                                if state.phase == .recording {
                                    Button(intent: PauseLiveActivityRecordingIntent()) {
                                        HStack(spacing: 4) {
                                            Image(systemName: "pause.fill")
                                                .font(.system(size: 11, weight: .bold))
                                            Text("暂停")
                                                .font(.system(size: 12, weight: .bold, design: .rounded))
                                                .lineLimit(1)
                                                .minimumScaleFactor(0.8)
                                        }
                                        .foregroundStyle(.white)
                                        .frame(maxWidth: .infinity, minHeight: 36)
                                        .padding(.horizontal, 6)
                                        .background(Color.white.opacity(0.16), in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("暂停录音")
                                    .accessibilityHint("在后台暂停当前录音并保存前段")
                                } else {
                                    Button(intent: ResumeLiveActivityRecordingIntent()) {
                                        HStack(spacing: 4) {
                                            Image(systemName: "play.fill")
                                                .font(.system(size: 11, weight: .bold))
                                            Text("继续")
                                                .font(.system(size: 12, weight: .bold, design: .rounded))
                                                .lineLimit(1)
                                                .minimumScaleFactor(0.8)
                                        }
                                        .foregroundStyle(.white)
                                        .frame(maxWidth: .infinity, minHeight: 36)
                                        .padding(.horizontal, 6)
                                        .background(Color.white.opacity(0.16), in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("继续录音")
                                    .accessibilityHint("打开 Echooooo 并恢复已暂停的录音")
                                }
                            }

                            Button(intent: StopLiveActivityRecordingIntent()) {
                                HStack(spacing: 4) {
                                    Image(systemName: "stop.fill")
                                        .font(.system(size: 10, weight: .bold))
                                    Text(state.isRemotePassport ? "停止工牌" : "停止归档")
                                        .font(.system(size: 12, weight: .bold, design: .rounded))
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.8)
                                }
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity, minHeight: 36)
                                .padding(.horizontal, 6)
                                .background(EchoLivePalette.coral, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(state.isRemotePassport ? "停止工牌录音" : "停止并归档录音")
                            .accessibilityHint("结束当前录音并保存至同步队列")
                        }
                        .padding(.top, 4)
                    } else {
                        HStack(spacing: 8) {
                            Image(systemName: state.phase == .completed ? "checkmark.circle.fill" : "sparkles")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(EchoLivePalette.emeraldBright)
                            Text(state.detailLine.isEmpty ? state.engineBadge : state.detailLine)
                                .font(.system(size: 11.5, weight: .medium, design: .rounded))
                                .foregroundStyle(.white.opacity(0.82))
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 4)
                            Button(intent: OpenEchoRecordsFromIslandIntent()) {
                                Text("查看记录")
                                    .font(.system(size: 11, weight: .bold, design: .rounded))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 10)
                                    .frame(minHeight: 32)
                                    .background(EchoLivePalette.emerald, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("查看记录")
                            .accessibilityHint("打开 Echooooo 查看今日记录与转写")
                        }
                        .padding(.top, 4)
                    }
                }
            } compactLeading: {
                // Compact Leading: Clean live orb + sleek 5-bar acoustic wave glyph (zero clipping)
                HStack(spacing: 4.5) {
                    Circle()
                        .fill(accent)
                        .frame(width: 7, height: 7)
                    EchoIslandCrestGlyph(
                        phase: state.phase,
                        onDarkCutout: true,
                        height: 12,
                        barWidth: 1.9,
                        spacing: 1.4
                    )
                }
                .padding(.leading, 3)
            } compactTrailing: {
                // Compact Trailing: Crisp 60fps monospaced timer OR concise status badge
                Group {
                    switch state.phase {
                    case .recording:
                        EchoLiveTimerText(
                            state: state,
                            fontSize: 12.5,
                            color: .white,
                            isStale: context.isStale,
                            compactMinWidth: 38,
                            compactMaxWidth: 54
                        )
                    case .paused:
                        Text(EchoLiveTimeFormatter.mmss(state.frozenElapsedSeconds))
                            .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.72)
                            .foregroundStyle(EchoLivePalette.amberBright)
                            .frame(minWidth: 38, maxWidth: 54, alignment: .trailing)
                    case .syncing:
                        Text("同步中")
                            .font(.system(size: 11, weight: .bold, design: .rounded))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .foregroundStyle(EchoLivePalette.emeraldBright)
                    case .transcribing:
                        Text("转写中")
                            .font(.system(size: 11, weight: .bold, design: .rounded))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .foregroundStyle(EchoLivePalette.emeraldBright)
                    case .completed:
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(EchoLivePalette.emeraldBright)
                    }
                }
                .padding(.trailing, 3)
            } minimal: {
                // Minimal: Clean live ring icon
                ZStack {
                    Circle()
                        .strokeBorder(accent.opacity(0.85), lineWidth: 1.6)
                        .frame(width: 20, height: 20)
                    Image(systemName: minimalSymbol(for: state.phase))
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(accent)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Echooooo \(state.phase.shortTitle)")
            }
            .widgetURL(liveActivityURL(for: state, source: "dynamic_island"))
            .keylineTint(accent)
        }
    }

    private func liveActivityURL(for state: EchoRecordingActivityAttributes.ContentState, source: String) -> URL {
        switch state.phase {
        case .completed, .transcribing, .syncing:
            return EchoDeepLink.todayURL
        case .recording, .paused:
            // Always navigate in inspect-only mode so tapping the island/card never starts or resumes unexpectedly.
            return EchoDeepLink.recordURL(source: "\(source)_inspect")
        }
    }

    private func minimalSymbol(for phase: EchoLiveActivityPhase) -> String {
        switch phase {
        case .recording: return "waveform"
        case .paused: return "pause.fill"
        case .transcribing: return "sparkles"
        case .syncing: return "arrow.triangle.2.circlepath"
        case .completed: return "checkmark"
        }
    }
}
#endif
