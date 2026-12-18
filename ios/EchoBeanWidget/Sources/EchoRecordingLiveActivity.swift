#if os(iOS) && canImport(ActivityKit)
import ActivityKit
import AppIntents
import EchoBeanCore
import SwiftUI
import WidgetKit

// MARK: - Echooooo Bright Daylight / Ceramic Palette for Live Activities

private enum EchoLivePalette {
    // Bright Apple Daylight / Warm Ceramic Liquid Glass (Lock Screen / StandBy)
    static let ceramicTint = Color(red: 248.0 / 255.0, green: 248.0 / 255.0, blue: 245.0 / 255.0)
    static let ceramicCanvas = Color(red: 246.0 / 255.0, green: 246.0 / 255.0, blue: 243.0 / 255.0)
    static let ceramicWell = Color(red: 237.0 / 255.0, green: 237.0 / 255.0, blue: 232.0 / 255.0)
    static let inkPrimary = Color(red: 17.0 / 255.0, green: 24.0 / 255.0, blue: 39.0 / 255.0)
    static let inkSecondary = Color(red: 75.0 / 255.0, green: 85.0 / 255.0, blue: 99.0 / 255.0)
    static let hairlineLight = Color(red: 17.0 / 255.0, green: 24.0 / 255.0, blue: 39.0 / 255.0).opacity(0.08)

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

    static func softPillBackground(for phase: EchoLiveActivityPhase) -> Color {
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
        return String(format: "%02d:%02d", mins, secs)
    }

    static func timerRange(from anchor: Date) -> ClosedRange<Date> {
        let safeAnchor = min(anchor, Date())
        return safeAnchor...safeAnchor.addingTimeInterval(12 * 3600)
    }
}

// MARK: - Reusable Acoustic Visualizers

/// Crisp miniature acoustic crest mark (pure SwiftUI capsules, zero clipping).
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

/// Crisp live timer text that ticks natively at 60fps via `Text(timerInterval:)` while recording.
private struct EchoLiveTimerText: View {
    let state: EchoRecordingActivityAttributes.ContentState
    let fontSize: CGFloat
    let color: Color
    var compactWidth: CGFloat? = nil

    var body: some View {
        Group {
            if state.phase == .recording {
                Text(
                    timerInterval: EchoLiveTimeFormatter.timerRange(from: state.timerAnchorDate),
                    countsDown: false,
                    showsHours: false
                )
            } else {
                Text(EchoLiveTimeFormatter.mmss(state.frozenElapsedSeconds))
            }
        }
        .font(.system(size: fontSize, weight: .semibold, design: .rounded))
        .monospacedDigit()
        .foregroundStyle(color)
        .multilineTextAlignment(.trailing)
        .lineLimit(1)
        .minimumScaleFactor(0.82)
        .frame(width: compactWidth, alignment: .trailing)
    }
}

// MARK: - Lock Screen / StandBy Live Activity Card (100% Bright Apple Daylight Ceramic Liquid Glass)

private struct EchoLockScreenLiveBannerView: View {
    let state: EchoRecordingActivityAttributes.ContentState

    private var accentColor: Color {
        EchoLivePalette.accent(for: state.phase, onDarkCutout: false)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            // Row 1: Brand Crest + Live Status + Engine Badge | 60fps Timer + Highlight Counter
            HStack(alignment: .center, spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(EchoLivePalette.softPillBackground(for: state.phase))
                        .frame(width: 34, height: 34)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(accentColor.opacity(0.22), lineWidth: 0.8)
                        )
                    EchoIslandCrestGlyph(phase: state.phase, onDarkCutout: false, height: 15, barWidth: 2.3, spacing: 1.8)
                }

                VStack(alignment: .leading, spacing: 2.5) {
                    HStack(spacing: 6) {
                        Text("Echooooo")
                            .font(.system(size: 14, weight: .bold, design: .rounded))
                            .foregroundStyle(EchoLivePalette.inkPrimary)

                        HStack(spacing: 4) {
                            Circle()
                                .fill(accentColor)
                                .frame(width: 6, height: 6)
                            Text(state.phase.shortTitle)
                                .font(.system(size: 10.5, weight: .bold, design: .rounded))
                                .foregroundStyle(accentColor)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(EchoLivePalette.softPillBackground(for: state.phase), in: Capsule())
                    }

                    HStack(spacing: 4) {
                        Image(systemName: state.isMacConnected ? "laptopcomputer" : "waveform.circle")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(EchoLivePalette.emerald)
                        Text(state.engineBadge)
                            .font(.system(size: 11, weight: .medium, design: .rounded))
                            .foregroundStyle(EchoLivePalette.inkSecondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                VStack(alignment: .trailing, spacing: 3) {
                    EchoLiveTimerText(
                        state: state,
                        fontSize: 21,
                        color: EchoLivePalette.inkPrimary
                    )

                    if state.highlightCount > 0 {
                        HStack(spacing: 3) {
                            Image(systemName: "star.fill")
                                .font(.system(size: 9, weight: .bold))
                            Text("\(state.highlightCount) 重点")
                                .font(.system(size: 10.5, weight: .bold, design: .rounded))
                                .monospacedDigit()
                        }
                        .foregroundStyle(EchoLivePalette.amber)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(EchoLivePalette.amberSoftBg, in: Capsule())
                    } else {
                        Text(state.sourceLabel)
                            .font(.system(size: 10, weight: .medium, design: .rounded))
                            .foregroundStyle(EchoLivePalette.inkSecondary)
                            .lineLimit(1)
                    }
                }
            }

            // Row 2: Recessed Ceramic Liquid Glass Waveform Tray
            HStack(spacing: 10) {
                EchoLiveAcousticBarStrip(
                    state: state,
                    barCount: 20,
                    barHeight: 22,
                    onDarkCutout: false
                )

                Text(waveformStatusCaption)
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(
                        state.phase == .recording && state.isSpeechActive
                            ? EchoLivePalette.emerald
                            : EchoLivePalette.inkSecondary
                    )
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                EchoLivePalette.ceramicWell.opacity(0.85),
                in: RoundedRectangle(cornerRadius: 13, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.85), lineWidth: 0.75)
            )

            // Row 3: Interactive Native AppIntent Controls (Bright Ceramic Pills)
            if state.phase.isSessionControllable {
                HStack(spacing: 8) {
                    Button(intent: MarkLiveActivityHighlightIntent()) {
                        HStack(spacing: 4) {
                            Image(systemName: "star.fill")
                                .font(.system(size: 11, weight: .bold))
                            Text(state.highlightCount > 0 ? "标重点 · \(state.highlightCount)" : "标重点")
                                .font(.system(size: 12, weight: .bold, design: .rounded))
                                .monospacedDigit()
                        }
                        .foregroundStyle(EchoLivePalette.amber)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(EchoLivePalette.amberSoftBg, in: Capsule())
                        .overlay(
                            Capsule().strokeBorder(EchoLivePalette.amber.opacity(0.24), lineWidth: 0.8)
                        )
                    }
                    .buttonStyle(.plain)

                    if !state.isRemotePassport {
                        Button(intent: ToggleLiveActivityPauseIntent()) {
                            HStack(spacing: 4) {
                                Image(systemName: state.phase == .recording ? "pause.fill" : "play.fill")
                                    .font(.system(size: 11, weight: .bold))
                                Text(state.phase == .recording ? "暂停" : "继续")
                                    .font(.system(size: 12, weight: .bold, design: .rounded))
                            }
                            .foregroundStyle(EchoLivePalette.inkPrimary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(Color.white.opacity(0.92), in: Capsule())
                            .overlay(
                                Capsule().strokeBorder(EchoLivePalette.hairlineLight, lineWidth: 0.9)
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    Button(intent: StopLiveActivityRecordingIntent()) {
                        HStack(spacing: 4) {
                            Image(systemName: "stop.fill")
                                .font(.system(size: 10.5, weight: .bold))
                            Text(state.isRemotePassport ? "停止工牌" : "停止归档")
                                .font(.system(size: 12, weight: .bold, design: .rounded))
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(EchoLivePalette.coral, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            } else {
                HStack(spacing: 8) {
                    Image(systemName: state.phase == .completed ? "checkmark.circle.fill" : "sparkles")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(EchoLivePalette.emerald)
                    Text(state.detailLine.isEmpty ? "已安全归档至 Echooooo，点击查看纪要" : state.detailLine)
                        .font(.system(size: 12, weight: .medium, design: .rounded))
                        .foregroundStyle(EchoLivePalette.inkSecondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button(intent: OpenEchoRecordsFromIslandIntent()) {
                        Text("查看记录")
                            .font(.system(size: 11.5, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(EchoLivePalette.emerald, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 14)
        .background(
            LinearGradient(
                colors: [Color.white.opacity(0.92), EchoLivePalette.ceramicCanvas.opacity(0.90)],
                startPoint: .top,
                endPoint: .bottom
            )
        )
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
            // Lock Screen / StandBy Bright Apple Daylight Ceramic Liquid Glass Card
            EchoLockScreenLiveBannerView(state: context.state)
                .activityBackgroundTint(EchoLivePalette.ceramicTint.opacity(0.92))
                .activitySystemActionForegroundColor(EchoLivePalette.inkPrimary)
                .widgetURL(liveActivityURL(for: context.state, source: "lockscreen_live"))
        } dynamicIsland: { context in
            let state = context.state
            let accent = EchoLivePalette.accent(for: state.phase, onDarkCutout: true)

            return DynamicIsland {
                // Expanded Top Leading: Echooooo acoustic mark + brand + live status (fits cleanly beside camera pill)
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
                                    .fill(accent)
                                    .frame(width: 5.5, height: 5.5)
                                Text(state.phase.shortTitle)
                                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                    .foregroundStyle(accent)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .padding(.leading, 2)
                }

                // Expanded Top Trailing: Crisp monospaced 60fps timer + highlight star counter
                DynamicIslandExpandedRegion(.trailing) {
                    VStack(alignment: .trailing, spacing: 2.5) {
                        EchoLiveTimerText(
                            state: state,
                            fontSize: 19,
                            color: .white
                        )

                        if state.highlightCount > 0 {
                            HStack(spacing: 3) {
                                Image(systemName: "star.fill")
                                    .font(.system(size: 9, weight: .bold))
                                Text("\(state.highlightCount) 重点")
                                    .font(.system(size: 10.5, weight: .bold, design: .rounded))
                                    .monospacedDigit()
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
                                }
                                .foregroundStyle(EchoLivePalette.amberBright)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(EchoLivePalette.amberBright.opacity(0.18), in: Capsule())
                            }
                            .buttonStyle(.plain)

                            if !state.isRemotePassport {
                                Button(intent: ToggleLiveActivityPauseIntent()) {
                                    HStack(spacing: 4) {
                                        Image(systemName: state.phase == .recording ? "pause.fill" : "play.fill")
                                            .font(.system(size: 11, weight: .bold))
                                        Text(state.phase == .recording ? "暂停" : "继续")
                                            .font(.system(size: 12, weight: .bold, design: .rounded))
                                    }
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                    .background(Color.white.opacity(0.16), in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }

                            Button(intent: StopLiveActivityRecordingIntent()) {
                                HStack(spacing: 4) {
                                    Image(systemName: "stop.fill")
                                        .font(.system(size: 10, weight: .bold))
                                    Text(state.isRemotePassport ? "停止工牌" : "停止归档")
                                        .font(.system(size: 12, weight: .bold, design: .rounded))
                                }
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(EchoLivePalette.coral, in: Capsule())
                            }
                            .buttonStyle(.plain)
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
                            Spacer(minLength: 4)
                            Button(intent: OpenEchoRecordsFromIslandIntent()) {
                                Text("查看记录")
                                    .font(.system(size: 11, weight: .bold, design: .rounded))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(EchoLivePalette.emerald, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.top, 4)
                    }
                }
            } compactLeading: {
                // Compact Leading: Clean live orb + sleek 4-bar acoustic wave glyph (zero clipping)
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
                            compactWidth: 44
                        )
                    case .paused:
                        Text(EchoLiveTimeFormatter.mmss(state.frozenElapsedSeconds))
                            .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(EchoLivePalette.amberBright)
                            .frame(width: 44, alignment: .trailing)
                    case .syncing:
                        Text("同步中")
                            .font(.system(size: 11, weight: .bold, design: .rounded))
                            .foregroundStyle(EchoLivePalette.emeraldBright)
                    case .transcribing:
                        Text("转写中")
                            .font(.system(size: 11, weight: .bold, design: .rounded))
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
            }
            .widgetURL(liveActivityURL(for: state, source: "dynamic_island"))
            .keylineTint(accent)
        }
    }

    private func liveActivityURL(for state: EchoRecordingActivityAttributes.ContentState, source: String) -> URL {
        switch state.phase {
        case .completed, .transcribing, .syncing:
            return EchoDeepLink.todayURL
        case .paused:
            return EchoDeepLink.recordURL(source: "\(source)_inspect")
        case .recording:
            return state.isRemotePassport
                ? EchoDeepLink.recordURL(source: "\(source)_inspect")
                : EchoDeepLink.recordURL(source: source)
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
