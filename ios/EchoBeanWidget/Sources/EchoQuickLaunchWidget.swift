import EchoBeanCore
import SwiftUI
import WidgetKit

// MARK: - Timeline Entry & Provider (Zero Paid Entitlements Required)

struct EchoWidgetEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetQuickSnapshot?
}

struct EchoWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> EchoWidgetEntry {
        EchoWidgetEntry(date: Date(), snapshot: nil)
    }

    func getSnapshot(in context: Context, completion: @escaping (EchoWidgetEntry) -> Void) {
        let snapshot = context.isPreview ? nil : SharedWidgetSnapshotStore.load()
        completion(EchoWidgetEntry(date: Date(), snapshot: snapshot))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<EchoWidgetEntry>) -> Void) {
        let now = Date()
        let snapshot = SharedWidgetSnapshotStore.load()
        let entry = EchoWidgetEntry(date: now, snapshot: snapshot)
        let nextRefresh = Calendar.current.date(byAdding: .minute, value: 30, to: now) ?? now.addingTimeInterval(1800)
        completion(Timeline(entries: [entry], policy: .after(nextRefresh)))
    }
}

// MARK: - Echooooo Studio Widget Palette

private enum EchoWidgetPalette {
    static let midnightIndigo = Color(red: 17.0 / 255.0, green: 24.0 / 255.0, blue: 39.0 / 255.0)
    static let deepTeal = Color(red: 13.0 / 255.0, green: 148.0 / 255.0, blue: 136.0 / 255.0)
    static let luminousTeal = Color(red: 45.0 / 255.0, green: 212.0 / 255.0, blue: 191.0 / 255.0)
    static let softIndigo = Color(red: 13.0 / 255.0, green: 148.0 / 255.0, blue: 136.0 / 255.0)
    static let studioCoral = Color(red: 229.0 / 255.0, green: 72.0 / 255.0, blue: 77.0 / 255.0)

    static let lightCanvas = Color(red: 246.0 / 255.0, green: 246.0 / 255.0, blue: 243.0 / 255.0)
    static let darkCanvas = Color(red: 14.0 / 255.0, green: 18.0 / 255.0, blue: 27.0 / 255.0)
    static let lightSurface = Color.white
    static let darkSurface = Color(red: 24.0 / 255.0, green: 32.0 / 255.0, blue: 49.0 / 255.0)

    static let recordHeroGradient = LinearGradient(
        colors: [
            Color(red: 13.0 / 255.0, green: 148.0 / 255.0, blue: 136.0 / 255.0),
            Color(red: 20.0 / 255.0, green: 184.0 / 255.0, blue: 166.0 / 255.0)
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    static let recordingActiveGradient = LinearGradient(
        colors: [
            Color(red: 229.0 / 255.0, green: 72.0 / 255.0, blue: 77.0 / 255.0),
            Color(red: 209.0 / 255.0, green: 41.0 / 255.0, blue: 87.0 / 255.0)
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
}

/// Crisp 5-bar Echooooo acoustic crest rendered as pure SwiftUI vector capsules.
private struct EchoAcousticCrestMark: View {
    let color: Color
    var height: CGFloat = 14

    private let ratios: [CGFloat] = [0.42, 0.78, 1.0, 0.70, 0.48]

    var body: some View {
        HStack(spacing: 2.2) {
            ForEach(Array(ratios.enumerated()), id: \.offset) { _, ratio in
                Capsule(style: .continuous)
                    .fill(color)
                    .frame(width: 2.4, height: max(4, height * ratio))
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

// MARK: - Main Widget Entry View

struct EchoQuickLaunchWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.widgetRenderingMode) private var renderingMode
    let entry: EchoWidgetEntry

    var body: some View {
        switch family {
        case .systemSmall:
            smallView
        case .systemMedium:
            mediumView
        case .accessoryCircular:
            accessoryCircularView
        case .accessoryRectangular:
            accessoryRectangularView
        default:
            smallView
        }
    }

    private var isDark: Bool { colorScheme == .dark }
    private var isFullColor: Bool { renderingMode == .fullColor }
    private var canvasColor: Color { isDark ? EchoWidgetPalette.darkCanvas : EchoWidgetPalette.lightCanvas }
    private var surfaceColor: Color { isDark ? EchoWidgetPalette.darkSurface : EchoWidgetPalette.lightSurface }
    private var accentTeal: Color { isDark ? EchoWidgetPalette.luminousTeal : EchoWidgetPalette.deepTeal }
    private var accentIndigo: Color { isDark ? EchoWidgetPalette.softIndigo : EchoWidgetPalette.midnightIndigo }
    private var hairlineColor: Color { isDark ? Color.white.opacity(0.09) : Color.black.opacity(0.07) }
    private var isRecordingNow: Bool { entry.snapshot?.isRecording == true }

    // MARK: - Home Screen Small (`systemSmall`)

    private var smallView: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center) {
                EchoAcousticCrestMark(
                    color: isFullColor ? (isRecordingNow ? EchoWidgetPalette.studioCoral : accentTeal) : .primary,
                    height: 15
                )
                .widgetAccentable()
                Text("Echooooo")
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .foregroundStyle(.primary.opacity(0.86))
                Spacer()
                Circle()
                    .fill(isFullColor ? (isRecordingNow ? EchoWidgetPalette.studioCoral : accentTeal) : .primary)
                    .frame(width: 6, height: 6)
                    .widgetAccentable()
            }

            Spacer(minLength: 10)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    ZStack {
                        Circle()
                            .fill(isFullColor ? Color.white.opacity(0.18) : Color.primary.opacity(0.14))
                            .frame(width: 30, height: 30)
                        Image(systemName: isRecordingNow ? "waveform" : "mic.fill")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(isFullColor ? Color.white : Color.primary)
                            .widgetAccentable()
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(isRecordingNow ? "正在录音" : "开始录音")
                            .font(.system(size: 15, weight: .bold, design: .rounded))
                            .foregroundStyle(isFullColor ? Color.white : Color.primary)
                        Text(smallSubtitle)
                            .font(.system(size: 10, weight: .medium, design: .rounded))
                            .foregroundStyle(isFullColor ? Color.white.opacity(0.80) : Color.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                if isFullColor {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(isRecordingNow ? EchoWidgetPalette.recordingActiveGradient : EchoWidgetPalette.recordHeroGradient)
                } else {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(.primary.opacity(0.12))
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(.primary.opacity(0.22), lineWidth: 1)
                        )
                }
            }
            .shadow(
                color: isFullColor ? EchoWidgetPalette.midnightIndigo.opacity(isDark ? 0.35 : 0.16) : .clear,
                radius: 8,
                y: 4
            )

            Spacer(minLength: 8)

            HStack {
                Text(smallFooterText)
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(isFullColor ? accentTeal : .primary)
                    .widgetAccentable()
            }
        }
        .padding(14)
        .widgetURL(EchoDeepLink.recordURL(source: "widget_small"))
        .containerBackground(for: .widget) {
            if isFullColor {
                canvasColor
            } else {
                Color.clear
            }
        }
    }

    private var smallSubtitle: String {
        if let snap = entry.snapshot {
            if snap.isRecording { return "轻点返回录音页" }
            if snap.todayChunksCount > 0 { return "今日 \(snap.formattedSpeechMinutes)" }
        }
        return "一键直达录音"
    }

    private var smallFooterText: String {
        if let snap = entry.snapshot, snap.todayChunksCount > 0 {
            return "今日 \(snap.todayChunksCount) 段 · 离线可录"
        }
        return "离线可录 · 自动转写"
    }

    // MARK: - Home Screen Medium (`systemMedium`)

    private var mediumView: some View {
        HStack(spacing: 11) {
            // Primary Left Hero: One-tap Instant Recording
            Link(destination: EchoDeepLink.recordURL(source: "widget_medium")) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 6) {
                        EchoAcousticCrestMark(
                            color: isFullColor ? EchoWidgetPalette.luminousTeal : .primary,
                            height: 13
                        )
                        .widgetAccentable()
                        Text("Echooooo")
                            .font(.system(size: 11.5, weight: .bold, design: .rounded))
                            .foregroundStyle(isFullColor ? Color.white.opacity(0.90) : Color.primary.opacity(0.90))
                        Spacer()
                    }

                    Spacer(minLength: 8)

                    ZStack {
                        Circle()
                            .fill(isFullColor ? Color.white.opacity(0.16) : Color.primary.opacity(0.14))
                            .frame(width: 40, height: 40)
                        Image(systemName: isRecordingNow ? "waveform" : "mic.fill")
                            .font(.system(size: 18, weight: .bold))
                            .foregroundStyle(isFullColor ? Color.white : Color.primary)
                            .widgetAccentable()
                    }

                    Spacer(minLength: 8)

                    Text(isRecordingNow ? "录音进行中" : "一键录音")
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                        .foregroundStyle(isFullColor ? Color.white : Color.primary)

                    Text(mediumRecordCaption)
                        .font(.system(size: 10.5, weight: .medium, design: .rounded))
                        .foregroundStyle(isFullColor ? Color.white.opacity(0.78) : Color.secondary)
                        .lineLimit(1)
                }
                .padding(13)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .background {
                    if isFullColor {
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(isRecordingNow ? EchoWidgetPalette.recordingActiveGradient : EchoWidgetPalette.recordHeroGradient)
                    } else {
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(.primary.opacity(0.12))
                            .overlay(
                                RoundedRectangle(cornerRadius: 18, style: .continuous)
                                    .strokeBorder(.primary.opacity(0.22), lineWidth: 1)
                            )
                    }
                }
            }
            .frame(width: 142)

            // Right Column: First-class AI & Clip Capsules + Today Footer
            VStack(spacing: 8) {
                Link(destination: EchoDeepLink.clipURL()) {
                    mediumActionPill(
                        title: "粘贴视频链接",
                        subtitle: "抖音 · B站 · YouTube · 播客",
                        symbol: "link.badge.plus",
                        tint: accentIndigo
                    )
                }

                Link(destination: EchoDeepLink.askURL()) {
                    mediumActionPill(
                        title: "问 AI 记忆",
                        subtitle: "跨录音与笔记秒查结论",
                        symbol: "sparkles",
                        tint: accentTeal
                    )
                }

                Link(destination: EchoDeepLink.todayURL) {
                    HStack(spacing: 5) {
                        Image(systemName: "doc.text.fill")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(isFullColor ? accentTeal : .primary)
                            .widgetAccentable()
                        Text(todayBarTitle)
                            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        isFullColor ? surfaceColor.opacity(isDark ? 0.72 : 0.85) : Color.primary.opacity(0.08),
                        in: Capsule()
                    )
                    .overlay(
                        Capsule().strokeBorder(
                            isFullColor ? hairlineColor : Color.primary.opacity(0.18),
                            lineWidth: 0.75
                        )
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(12)
        .containerBackground(for: .widget) {
            if isFullColor {
                canvasColor
            } else {
                Color.clear
            }
        }
    }

    private func mediumActionPill(title: String, subtitle: String, symbol: String, tint: Color) -> some View {
        HStack(spacing: 9) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isFullColor ? tint.opacity(isDark ? 0.20 : 0.11) : Color.primary.opacity(0.12))
                    .frame(width: 32, height: 32)
                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(isFullColor ? tint : .primary)
                    .widgetAccentable()
            }
            VStack(alignment: .leading, spacing: 1.5) {
                Text(title)
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(
            isFullColor ? surfaceColor : Color.primary.opacity(0.08),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    isFullColor ? hairlineColor : Color.primary.opacity(0.18),
                    lineWidth: 0.75
                )
        )
    }

    private var mediumRecordCaption: String {
        if let snap = entry.snapshot {
            if snap.isRecording { return "轻点查看实时波形" }
            if snap.todayChunksCount > 0 { return "今日已录 \(snap.formattedSpeechMinutes)" }
        }
        return "离线可录 · 静音剔除"
    }

    private var todayBarTitle: String {
        if let snap = entry.snapshot, (snap.todayChunksCount + snap.todayClipsCount) > 0 {
            return "今日 \(snap.todayChunksCount) 录音 · \(snap.todayClipsCount) 收藏"
        }
        return "查看今日纪要与待办"
    }

    // MARK: - Lock Screen Circular (`accessoryCircular`)

    private var accessoryCircularView: some View {
        ZStack {
            AccessoryWidgetBackground()
            VStack(spacing: 1) {
                Image(systemName: isRecordingNow ? "waveform" : "mic.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .widgetAccentable()
                Text("Echo")
                    .font(.system(size: 8.5, weight: .bold, design: .rounded))
                    .opacity(0.85)
            }
        }
        .widgetURL(EchoDeepLink.recordURL(source: "lockscreen_circular"))
        .containerBackground(.clear, for: .widget)
    }

    // MARK: - Lock Screen Rectangular (`accessoryRectangular`)

    private var accessoryRectangularView: some View {
        HStack(spacing: 9) {
            ZStack {
                Circle()
                    .fill(.primary.opacity(0.16))
                    .frame(width: 32, height: 32)
                Image(systemName: isRecordingNow ? "waveform" : "mic.fill")
                    .font(.system(size: 15, weight: .bold))
                    .widgetAccentable()
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(isRecordingNow ? "Echooooo 录音中" : "Echooooo 一键录音")
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .lineLimit(1)
                Text("轻点瞬间开录 · 离线自动同步")
                    .font(.system(size: 10.5, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .widgetURL(EchoDeepLink.recordURL(source: "lockscreen_rectangular"))
        .containerBackground(.clear, for: .widget)
    }
}

// MARK: - Widget Configuration

struct EchoQuickLaunchWidget: Widget {
    let kind: String = "EchoQuickLaunchWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: EchoWidgetProvider()) { entry in
            EchoQuickLaunchWidgetView(entry: entry)
        }
        .configurationDisplayName("Echooooo 快捷入口")
        .description("一键开始语音录制、粘贴视频链接收录或向 AI 记忆提问。")
        .supportedFamilies([
            .systemSmall,
            .systemMedium,
            .accessoryCircular,
            .accessoryRectangular
        ])
        .contentMarginsDisabled()
    }
}
