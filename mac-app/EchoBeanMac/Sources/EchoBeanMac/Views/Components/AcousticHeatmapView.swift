import SwiftUI

struct AcousticHeatmapTriggerButton: View {
    @ObservedObject var appState: AppState
    @State private var showPopover: Bool = false
    @State private var isHovered: Bool = false

    private var streakDays: Int {
        appState.activity?.streakDays ?? 0
    }

    private var activeDays: Int {
        appState.activity?.activeDays ?? 0
    }

    var body: some View {
        Button {
            showPopover.toggle()
            if showPopover {
                Task { await appState.refreshActivity(days: 84) }
            }
        } label: {
            HStack(spacing: 6) {
                miniMatrixGlyph

                if streakDays > 0 {
                    HStack(spacing: 3) {
                        Image(systemName: "flame.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(DesignTokens.Colors.amber)
                        Text("\(streakDays)天")
                            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.primary)
                    }
                } else if activeDays > 0 {
                    Text("\(activeDays)天")
                        .font(.system(size: 11.5, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 9)
            .frame(height: DesignTokens.Layout.controlHeight)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isHovered || showPopover ? DesignTokens.Colors.subtleSurface : DesignTokens.Colors.cardBackground)
                    .shadow(color: DesignTokens.Elevation.cardShadowColor, radius: 5, y: 1.5)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        showPopover ? DesignTokens.Colors.accent.opacity(0.45) : DesignTokens.Colors.hairlineBorder,
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
        .help(streakDays > 0 ? "声纹记忆热力图 · 连续记录 \(streakDays) 天" : "声纹记忆热力图（近 12 周）")
        .accessibilityLabel("声纹记忆热力图")
        .popover(isPresented: $showPopover, arrowEdge: .bottom) {
            AcousticHeatmapPopoverView(
                activity: appState.activity,
                selectedDate: appState.selectedDate,
                onSelectDate: { dateStr in
                    showPopover = false
                    appState.selectDate(dateStr)
                },
                onJumpToday: {
                    showPopover = false
                    appState.goToToday()
                }
            )
        }
    }

    private var miniMatrixGlyph: some View {
        let levels = recentSixLevels
        return VStack(spacing: 2) {
            HStack(spacing: 2) {
                ForEach(0..<3, id: \.self) { idx in
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(Self.cellColor(for: levels[idx], isMini: true))
                        .frame(width: 4.5, height: 4.5)
                }
            }
            HStack(spacing: 2) {
                ForEach(3..<6, id: \.self) { idx in
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(Self.cellColor(for: levels[idx], isMini: true))
                        .frame(width: 4.5, height: 4.5)
                }
            }
        }
    }

    private var recentSixLevels: [Int] {
        guard let items = appState.activity?.items, !items.isEmpty else {
            return [1, 2, 0, 2, 3, 1]
        }
        let tail = Array(items.suffix(6)).map(\.level)
        if tail.count < 6 {
            return Array(repeating: 0, count: 6 - tail.count) + tail
        }
        return tail
    }

    static func cellColor(for level: Int, isMini: Bool = false) -> Color {
        switch level {
        case 1: return DesignTokens.Colors.accent.opacity(0.28)
        case 2: return DesignTokens.Colors.accent.opacity(0.50)
        case 3: return DesignTokens.Colors.accent.opacity(0.75)
        case 4...: return DesignTokens.Colors.accent
        default:
            return isMini ? Color.primary.opacity(0.11) : DesignTokens.Colors.subtleSurface
        }
    }
}

private struct HeatmapWeekColumn: Identifiable {
    let id: Int
    let monthLabel: String?
    let slots: [ActivityDayItem?] // 7 slots: Mon(0) ... Sun(6)
}

struct AcousticHeatmapPopoverView: View {
    let activity: ActivityResponse?
    let selectedDate: String
    let onSelectDate: (String) -> Void
    let onJumpToday: () -> Void

    @State private var hoveredItem: ActivityDayItem?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let dateParser: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private static let shortMDFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日"
        return f
    }()

    private var resolvedItems: [ActivityDayItem] {
        if let items = activity?.items, !items.isEmpty {
            return items
        }
        // Fallback empty 84-day grid while initial activity loads
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        return (0..<84).reversed().compactMap { offset in
            guard let d = cal.date(byAdding: .day, value: -offset, to: today) else { return nil }
            return ActivityDayItem(date: Self.dateParser.string(from: d))
        }
    }

    private var weekColumns: [HeatmapWeekColumn] {
        let items = resolvedItems
        guard !items.isEmpty else { return [] }

        var cal = Calendar(identifier: .gregorian)
        cal.firstWeekday = 2 // Monday

        // Build Monday-aligned columns
        var columns: [[ActivityDayItem?]] = []
        var colMonthLabels: [String?] = []
        var currentCol: [ActivityDayItem?] = Array(repeating: nil, count: 7)
        var lastLabeledMonth: Int? = nil
        var currentColMonth: String? = nil

        for item in items {
            guard let date = Self.dateParser.date(from: item.date) else { continue }
            let weekday = cal.component(.weekday, from: date) // 1=Sun, 2=Mon, ..., 7=Sat
            let rowIdx = (weekday + 5) % 7 // Mon=0 ... Sun=6

            if rowIdx == 0 && currentCol.contains(where: { $0 != nil }) {
                columns.append(currentCol)
                colMonthLabels.append(currentColMonth)
                currentCol = Array(repeating: nil, count: 7)
                currentColMonth = nil
            }

            currentCol[rowIdx] = item
            let month = cal.component(.month, from: date)
            let dayOfMonth = cal.component(.day, from: date)
            if lastLabeledMonth == nil || (month != lastLabeledMonth && dayOfMonth <= 7) {
                if currentColMonth == nil {
                    currentColMonth = "\(month)月"
                    lastLabeledMonth = month
                }
            }
        }

        if currentCol.contains(where: { $0 != nil }) {
            columns.append(currentCol)
            colMonthLabels.append(currentColMonth)
        }

        return columns.enumerated().map { idx, slots in
            HeatmapWeekColumn(id: idx, monthLabel: colMonthLabels[idx], slots: slots)
        }
    }

    private var todayStr: String {
        EchoTheme.todayString()
    }

    private var highlightedSummaryItem: ActivityDayItem? {
        if let hoveredItem {
            return hoveredItem
        }
        return resolvedItems.first(where: { $0.date == selectedDate }) ?? resolvedItems.last
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerSection
            statsStrip
            matrixSection
            footerSection
        }
        .padding(16)
        .frame(width: 404)
        .background(DesignTokens.Colors.cardBackground)
    }

    private var headerSection: some View {
        HStack(alignment: .center, spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(DesignTokens.Colors.accent.opacity(0.14))
                    .frame(width: 30, height: 30)
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(DesignTokens.Colors.accent)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("声纹记忆热力图")
                    .font(.system(size: 14.5, weight: .bold, design: .rounded))
                    .foregroundStyle(.primary)
                Text("近 12 周记录强度 · 点击任意日期跳转")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 6)

            if selectedDate != todayStr {
                Button {
                    onJumpToday()
                } label: {
                    Text("今天")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.accent)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(DesignTokens.Colors.accent.opacity(0.11))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var statsStrip: some View {
        let streak = activity?.streakDays ?? 0
        let active = activity?.activeDays ?? 0
        let total = activity?.totalRecords ?? 0
        let speechSec = activity?.totalSpeechSec ?? 0

        return HStack(spacing: 8) {
            metricChip(
                icon: "flame.fill",
                tint: DesignTokens.Colors.amber,
                label: "连续",
                value: "\(streak) 天"
            )
            metricChip(
                icon: "calendar.badge.checkmark",
                tint: DesignTokens.Colors.accent,
                label: "活跃",
                value: "\(active) 天"
            )
            metricChip(
                icon: "waveform",
                tint: DesignTokens.Colors.indigo,
                label: "累计",
                value: speechSec > 0 ? "\(total) 条 · \(EchoTheme.formatSeconds(speechSec))" : "\(total) 条"
            )
        }
    }

    private func metricChip(icon: String, tint: Color, label: String, value: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(tint)
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(DesignTokens.Colors.subtleSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(DesignTokens.Colors.nestedBorder, lineWidth: 1)
        )
    }

    private var matrixSection: some View {
        let cols = weekColumns
        let weekdayLabels = ["一", "", "三", "", "五", "", "日"]

        return VStack(alignment: .leading, spacing: 5) {
            // Month headers aligned with week columns
            HStack(spacing: 4) {
                Color.clear.frame(width: 16, height: 12)
                ForEach(cols) { col in
                    Text(col.monthLabel ?? "")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(width: 21, alignment: .leading)
                }
            }

            HStack(alignment: .top, spacing: 4) {
                VStack(spacing: 4) {
                    ForEach(0..<7, id: \.self) { row in
                        Text(weekdayLabels[row])
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 16, height: 21, alignment: .center)
                    }
                }

                HStack(alignment: .top, spacing: 4) {
                    ForEach(cols) { col in
                        VStack(spacing: 4) {
                            ForEach(0..<7, id: \.self) { row in
                                if let item = col.slots[row] {
                                    dayCell(item)
                                } else {
                                    Color.clear
                                        .frame(width: 21, height: 21)
                                }
                            }
                        }
                    }
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(DesignTokens.Colors.windowBackground.opacity(0.65))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(DesignTokens.Colors.nestedBorder, lineWidth: 1)
        )
    }

    private func dayCell(_ item: ActivityDayItem) -> some View {
        let isSelected = item.date == selectedDate
        let isToday = item.date == todayStr
        let isHovered = hoveredItem?.date == item.date

        return Button {
            onSelectDate(item.date)
        } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                    .fill(AcousticHeatmapTriggerButton.cellColor(for: item.level))
                    .frame(width: 21, height: 21)
                    .overlay(
                        RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                            .strokeBorder(
                                isSelected
                                    ? DesignTokens.Colors.indigo
                                    : (isHovered ? DesignTokens.Colors.accent : (item.level == 0 ? DesignTokens.Colors.nestedBorder : Color.clear)),
                                lineWidth: isSelected ? 1.8 : 1
                            )
                    )

                if isToday && !isSelected {
                    Circle()
                        .fill(item.level >= 3 ? Color.white.opacity(0.9) : DesignTokens.Colors.accent)
                        .frame(width: 4, height: 4)
                }
            }
            .scaleEffect(isHovered && !reduceMotion ? 1.12 : 1.0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isHovered)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                hoveredItem = item
            } else if hoveredItem?.date == item.date {
                hoveredItem = nil
            }
        }
        .help(tooltipText(for: item))
        .accessibilityLabel(tooltipText(for: item))
    }

    private var footerSection: some View {
        HStack(alignment: .center, spacing: 8) {
            if let focus = highlightedSummaryItem {
                Text(tooltipText(for: focus))
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(hoveredItem != nil ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else {
                Text("悬停查看当日统计")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 6)

            HStack(spacing: 3.5) {
                Text("少")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                ForEach(0..<5, id: \.self) { lv in
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                        .fill(AcousticHeatmapTriggerButton.cellColor(for: lv))
                        .frame(width: 10, height: 10)
                        .overlay(
                            RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                .strokeBorder(lv == 0 ? DesignTokens.Colors.nestedBorder : Color.clear, lineWidth: 0.75)
                        )
                }
                Text("多")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func tooltipText(for item: ActivityDayItem) -> String {
        let md: String = {
            if let d = Self.dateParser.date(from: item.date) {
                return Self.shortMDFormatter.string(from: d)
            }
            return item.date
        }()
        guard item.count > 0 else {
            return "\(md) · 暂无记录"
        }
        var parts = ["\(md)", "\(item.count) 条记录"]
        if item.speechSec > 0 {
            parts.append(EchoTheme.formatDurationMMSS(item.speechSec))
        }
        if item.highlights > 0 {
            parts.append("\(item.highlights) 重点")
        }
        return parts.joined(separator: " · ")
    }
}
