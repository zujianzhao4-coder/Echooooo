import SwiftUI

struct CalendarMonthPopoverView: View {
    @ObservedObject var appState: AppState
    @Binding var isPresented: Bool

    @State private var displayedMonthStart: Date
    @State private var hoveredDateStr: String? = nil

    private static let isoFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = .current
        fmt.dateFormat = "yyyy-MM-dd"
        return fmt
    }()

    private static let monthTitleFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.locale = Locale(identifier: "zh_Hans_CN")
        fmt.timeZone = .current
        fmt.dateFormat = "yyyy年M月"
        return fmt
    }()

    private static var mondayCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.locale = Locale(identifier: "zh_Hans_CN")
        cal.timeZone = .current
        cal.firstWeekday = 2
        return cal
    }

    init(appState: AppState, isPresented: Binding<Bool>) {
        self.appState = appState
        self._isPresented = isPresented
        let anchor = Self.isoFormatter.date(from: appState.selectedDate) ?? Date()
        let cal = Self.mondayCalendar
        let comps = cal.dateComponents([.year, .month], from: anchor)
        self._displayedMonthStart = State(initialValue: cal.date(from: comps) ?? anchor)
    }

    private var activityByDate: [String: ActivityDayItem] {
        Dictionary((appState.activity?.items ?? []).map { ($0.date, $0) }, uniquingKeysWith: { _, latest in latest })
    }

    private var todayStr: String {
        EchoTheme.todayString()
    }

    private var currentMonthStart: Date {
        let cal = Self.mondayCalendar
        let comps = cal.dateComponents([.year, .month], from: Date())
        return cal.date(from: comps) ?? Date()
    }

    private var canAdvanceMonth: Bool {
        displayedMonthStart < currentMonthStart
    }

    private var monthGridCells: [CalendarDayCell?] {
        let cal = Self.mondayCalendar
        guard let dayRange = cal.range(of: .day, in: .month, for: displayedMonthStart) else {
            return []
        }
        let weekday = cal.component(.weekday, from: displayedMonthStart)
        let leadingEmpty = (weekday - cal.firstWeekday + 7) % 7

        var cells: [CalendarDayCell?] = Array(repeating: nil, count: leadingEmpty)
        let activityMap = activityByDate
        let today = todayStr

        for day in dayRange {
            if let date = cal.date(byAdding: .day, value: day - 1, to: displayedMonthStart) {
                let dateStr = Self.isoFormatter.string(from: date)
                cells.append(
                    CalendarDayCell(
                        dateStr: dateStr,
                        dayNumber: day,
                        isFuture: dateStr > today,
                        isToday: dateStr == today,
                        activity: activityMap[dateStr]
                    )
                )
            }
        }

        let remainder = cells.count % 7
        if remainder != 0 {
            cells.append(contentsOf: Array(repeating: nil, count: 7 - remainder))
        }
        return cells
    }

    private var monthStats: (records: Int, speechSec: Double, activeDays: Int) {
        let cal = Self.mondayCalendar
        guard let dayRange = cal.range(of: .day, in: .month, for: displayedMonthStart) else {
            return (0, 0, 0)
        }
        let map = activityByDate
        var totalRec = 0
        var totalSec: Double = 0
        var active = 0
        for day in dayRange {
            if let date = cal.date(byAdding: .day, value: day - 1, to: displayedMonthStart) {
                let key = Self.isoFormatter.string(from: date)
                if let item = map[key] {
                    let count = max(item.count, item.clips)
                    if count > 0 || item.speechSec > 0 {
                        active += 1
                    }
                    totalRec += count
                    totalSec += item.speechSec
                }
            }
        }
        return (totalRec, totalSec, active)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerBar

            weekdayHeader

            let cols = Array(repeating: GridItem(.flexible(), spacing: 4), count: 7)
            LazyVGrid(columns: cols, spacing: 5) {
                ForEach(Array(monthGridCells.enumerated()), id: \.offset) { _, cell in
                    if let cell {
                        dayCellView(cell)
                    } else {
                        Color.clear
                            .frame(height: 36)
                    }
                }
            }

            Divider()
                .overlay(DesignTokens.Colors.hairlineBorder)

            footerSummaryBar
        }
        .padding(16)
        .frame(width: 332)
        .background(DesignTokens.Colors.cardBackground)
        .onAppear {
            syncMonthToSelection()
            if (appState.activity?.days ?? 0) < 365 {
                Task { await appState.refreshActivity(days: 365) }
            }
        }
        .onChange(of: appState.selectedDate) { _, _ in
            syncMonthToSelection()
        }
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Button {
                shiftMonth(by: -1)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 26)
                    .background(DesignTokens.Colors.subtleSurface)
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help("上个月")

            Text(Self.monthTitleFormatter.string(from: displayedMonthStart))
                .font(.system(size: 14, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.primary)

            Button {
                shiftMonth(by: 1)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 26)
                    .background(DesignTokens.Colors.subtleSurface)
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(!canAdvanceMonth)
            .opacity(canAdvanceMonth ? 1.0 : 0.35)
            .help("下个月")

            Spacer()

            Button {
                appState.goToToday()
                isPresented = false
            } label: {
                Text("今天")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(appState.isSelectedDateToday ? .secondary : DesignTokens.Colors.accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                        Capsule()
                            .fill(appState.isSelectedDateToday
                                  ? DesignTokens.Colors.subtleSurface
                                  : DesignTokens.Colors.accent.opacity(0.12))
                    )
            }
            .buttonStyle(.plain)
            .help("回到今天")
        }
    }

    private var weekdayHeader: some View {
        let weekdays = ["一", "二", "三", "四", "五", "六", "日"]
        return HStack(spacing: 4) {
            ForEach(weekdays, id: \.self) { label in
                Text(label)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    private func dayCellView(_ cell: CalendarDayCell) -> some View {
        let isSelected = cell.dateStr == appState.selectedDate
        let isHovered = cell.dateStr == hoveredDateStr
        let count = cell.activity.map { max($0.count, $0.clips) } ?? 0
        let hasActivity = count > 0 || (cell.activity?.speechSec ?? 0) > 0
        let hasHighlight = (cell.activity?.highlights ?? 0) > 0
        let levelOpacity: Double = {
            switch cell.activity?.level ?? 0 {
            case 4: return 1.0
            case 3: return 0.85
            case 2: return 0.65
            case 1: return 0.45
            default: return hasActivity ? 0.5 : 0.0
            }
        }()

        return Button {
            guard !cell.isFuture else { return }
            appState.selectDate(cell.dateStr)
            isPresented = false
        } label: {
            VStack(spacing: 3) {
                Text("\(cell.dayNumber)")
                    .font(.system(size: 12.5, weight: isSelected || cell.isToday ? .bold : .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(
                        isSelected
                            ? Color.white
                            : (cell.isFuture ? .secondary.opacity(0.4) : (cell.isToday ? DesignTokens.Colors.accent : .primary))
                    )

                HStack(spacing: 2) {
                    if hasActivity {
                        Circle()
                            .fill(isSelected ? Color.white.opacity(0.95) : DesignTokens.Colors.accent.opacity(levelOpacity))
                            .frame(width: 4.5, height: 4.5)
                    }
                    if hasHighlight {
                        Circle()
                            .fill(isSelected ? DesignTokens.Colors.amber : DesignTokens.Colors.amber)
                            .frame(width: 4.5, height: 4.5)
                    }
                }
                .frame(height: 5)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 36)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        isSelected
                            ? DesignTokens.Colors.accent
                            : (isHovered && !cell.isFuture
                                ? DesignTokens.Colors.subtleSurface
                                : (hasActivity ? DesignTokens.Colors.accent.opacity(0.06) : Color.clear))
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        cell.isToday && !isSelected ? DesignTokens.Colors.accent.opacity(0.65) : Color.clear,
                        lineWidth: 1.2
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(cell.isFuture)
        .opacity(cell.isFuture ? 0.35 : 1.0)
        .onHover { hovering in
            hoveredDateStr = hovering ? cell.dateStr : (hoveredDateStr == cell.dateStr ? nil : hoveredDateStr)
        }
    }

    private var footerSummaryBar: some View {
        let previewDate = hoveredDateStr ?? appState.selectedDate
        let item = activityByDate[previewDate]
        let count = item.map { max($0.count, $0.clips) } ?? 0
        let speech = EchoTheme.formatDurationMMSS(item?.speechSec ?? 0)
        let highlights = item?.highlights ?? 0
        let stats = monthStats

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(EchoTheme.friendlyStepperDateTitle(previewDate))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.primary)
                if count > 0 || (item?.speechSec ?? 0) > 0 {
                    Text("· \(count) 条 · \(speech)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                    if highlights > 0 {
                        Text("· \(highlights) 高亮")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(DesignTokens.Colors.amber)
                    }
                } else {
                    Text("· 暂无录音")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
                Spacer()
            }

            if stats.activeDays > 0 {
                Text("本月累计活跃 \(stats.activeDays) 天 · \(stats.records) 条 · \(EchoTheme.formatDurationMMSS(stats.speechSec))")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func shiftMonth(by delta: Int) {
        let cal = Self.mondayCalendar
        if let next = cal.date(byAdding: .month, value: delta, to: displayedMonthStart) {
            if next <= currentMonthStart || delta < 0 {
                displayedMonthStart = next
            }
        }
    }

    private func syncMonthToSelection() {
        let anchor = Self.isoFormatter.date(from: appState.selectedDate) ?? Date()
        let cal = Self.mondayCalendar
        let comps = cal.dateComponents([.year, .month], from: anchor)
        if let targetMonth = cal.date(from: comps) {
            displayedMonthStart = targetMonth
        }
    }
}

private struct CalendarDayCell {
    let dateStr: String
    let dayNumber: Int
    let isFuture: Bool
    let isToday: Bool
    let activity: ActivityDayItem?
}
