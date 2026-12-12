import EchoBeanCore
import SwiftUI
import UIKit

/// Main dashboard screen of EchoBean (录音豆) iOS app.
struct ContentView: View {
    @ObservedObject var recorder: AudioRecorderManager
    @ObservedObject var syncManager: BonjourSyncManager
    @Binding var toastMessage: String?

    @State private var showSettings = false
    @State private var showAddClipSheet = false
    @State private var showHighlightPrompt = false
    @State private var highlightNoteDraft = ""

    var body: some View {
        NavigationStack {
            ZStack(alignment: .top) {
                EchoBeanTheme.canvasBackground.ignoresSafeArea()

                ScrollView(showsIndicators: false) {
                    VStack(spacing: 16) {
                        headerSection
                        acousticMonitorCard
                        dailyMetricsGrid
                        primaryControlsSection
                        syncQueuePreviewCard
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 28)
                }

                if let toastMessage {
                    toastBanner(toastMessage)
                        .padding(.top, 8)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .navigationBarHidden(true)
            .sheet(isPresented: $showSettings) {
                SettingsView(
                    syncManager: syncManager,
                    recorder: recorder,
                    onScannedPairingURL: { code in
                        handleScannedPairingCode(code)
                    }
                )
            }
            .sheet(isPresented: $showAddClipSheet) {
                AddClipSheet { url, sourceApp, note in
                    syncManager.enqueueClip(url: url, sourceApp: sourceApp, note: note)
                    showToast("已保存\(EchoBeanTheme.sourceDisplayName(sourceApp))链接，正在同步")
                }
            }
            .alert("高光打标备注", isPresented: $showHighlightPrompt) {
                TextField("可选备注（如：关键结论、待办灵感）", text: $highlightNoteDraft)
                Button("打标") {
                    triggerHighlight(note: highlightNoteDraft)
                    highlightNoteDraft = ""
                }
                Button("取消", role: .cancel) {
                    highlightNoteDraft = ""
                }
            } message: {
                Text("将立即标记当前语音片段并发送时间戳至 Mac。")
            }
        }
    }

    // MARK: - Header & Connection Pill

    private var headerSection: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 2) {
                Text("录音豆")
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                Text("EchoBean · 智能静音过滤与知识捕获")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                showSettings = true
            } label: {
                HStack(spacing: 7) {
                    Circle()
                        .fill(connectionDotColor)
                        .frame(width: 8, height: 8)
                    Text(connectionPillText)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    Image(systemName: "slider.horizontal.3")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(EchoBeanTheme.cardBackground, in: Capsule())
                .overlay(
                    Capsule().strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
        }
    }

    private var connectionDotColor: Color {
        switch syncManager.connectionState {
        case .connected: return .green
        case .discovering, .connecting: return EchoBeanTheme.amber
        case .offline: return EchoBeanTheme.coral
        case .unconfigured: return .gray
        }
    }

    private var connectionPillText: String {
        switch syncManager.connectionState {
        case .unconfigured:
            return "未配对 Mac"
        case .discovering:
            return "搜索 Mac…"
        case .connecting:
            return "连接中…"
        case .connected(let macName, _, _):
            return macName
        case .offline(let macName, _, _, _):
            return "\(macName) · 离线"
        }
    }

    // MARK: - Live Acoustic Monitor & Waveform

    private var acousticMonitorCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                vadStatusBadge
                Spacer()
                HStack(spacing: 10) {
                    if recorder.state == .recording {
                        Text(String(format: "%.0f dBFS", recorder.currentDBFS))
                            .font(.caption.monospacedDigit().weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    if recorder.currentChunkDuration > 0 {
                        Text(EchoBeanTheme.formatDuration(recorder.currentChunkDuration))
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(EchoBeanTheme.teal.opacity(0.14), in: Capsule())
                            .foregroundStyle(EchoBeanTheme.teal)
                    }
                }
            }

            WaveformView(
                samples: recorder.waveformSamples,
                isRecording: recorder.state == .recording,
                isSpeechActive: recorder.isSpeechActive
            )
            .frame(height: 82)
            .padding(.vertical, 4)

            if recorder.currentChunkHighlighted {
                HStack(spacing: 6) {
                    Image(systemName: "star.fill")
                        .foregroundStyle(EchoBeanTheme.amber)
                    Text(recorder.currentHighlightNote.isEmpty ? "当前片段已标记高光" : "高光：\(recorder.currentHighlightNote)")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(EchoBeanTheme.amber)
                }
            }

            if let error = recorder.lastErrorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(EchoBeanTheme.coral)
            }
        }
        .padding(18)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
    }

    private var vadStatusBadge: some View {
        let (title, icon, tint): (String, String, Color) = {
            switch recorder.state {
            case .idle:
                return ("准备就绪 · 点击下方开始", "mic.slash", .secondary)
            case .pausedByUser:
                return ("已暂停拾音", "pause.circle.fill", .secondary)
            case .pausedByInterruption:
                return ("通话中断暂停 · 结束后自动恢复", "phone.fill", EchoBeanTheme.amber)
            case .recording:
                if recorder.isSpeechActive {
                    return ("检测到人声 · 正在写入 16kHz M4A", "waveform.circle.fill", EchoBeanTheme.teal)
                } else {
                    return ("静音过滤中 · 零写入省流", "ear.badge.checkmark", .secondary)
                }
            }
        }()

        return HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.caption.weight(.semibold))
            Text(title)
                .font(.caption.weight(.semibold))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(tint.opacity(0.14), in: Capsule())
        .foregroundStyle(tint)
    }

    // MARK: - Daily Metrics

    private var dailyMetricsGrid: some View {
        HStack(spacing: 12) {
            metricCard(
                title: "今日已省静音时长",
                value: EchoBeanTheme.formatChineseDuration(recorder.todaySavedSilenceSeconds),
                subtitle: savedPercentageText,
                icon: "sparkles",
                accent: EchoBeanTheme.teal
            )

            metricCard(
                title: "已录语音时长",
                value: EchoBeanTheme.formatChineseDuration(recorder.todaySpeechSeconds),
                subtitle: "16kHz · 自动分片",
                icon: "mic.fill",
                accent: EchoBeanTheme.amber
            )
        }
    }

    private var savedPercentageText: String {
        let total = recorder.todaySavedSilenceSeconds + recorder.todaySpeechSeconds
        guard total > 1 else { return "自动剔除无效静音" }
        let ratio = Int((recorder.todaySavedSilenceSeconds / total * 100).rounded())
        return "静音过滤率 \(ratio)%"
    }

    private func metricCard(
        title: String,
        value: String,
        subtitle: String,
        icon: String,
        accent: Color
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Image(systemName: icon)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(accent)
            }

            Text(value)
                .font(.system(size: 22, weight: .bold, design: .rounded))
                .monospacedDigit()
                .minimumScaleFactor(0.8)
                .lineLimit(1)

            Text(subtitle)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
    }

    // MARK: - Primary Controls

    private var primaryControlsSection: some View {
        VStack(spacing: 12) {
            HStack(spacing: 14) {
                Button {
                    let generator = UIImpactFeedbackGenerator(style: .medium)
                    generator.impactOccurred()
                    recorder.toggleRecording()
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: recorder.state == .recording ? "pause.fill" : "mic.fill")
                            .font(.title3.weight(.semibold))
                        Text(recorder.state == .recording ? "暂停录音" : "开始静音过滤录音")
                            .font(.headline.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 58)
                    .background(
                        recorder.state == .recording
                            ? AnyShapeStyle(EchoBeanTheme.coral)
                            : AnyShapeStyle(LinearGradient(
                                colors: [EchoBeanTheme.teal, EchoBeanTheme.tealBright],
                                startPoint: .leading,
                                endPoint: .trailing
                            )),
                        in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                    )
                    .foregroundStyle(.white)
                    .shadow(
                        color: (recorder.state == .recording ? EchoBeanTheme.coral : EchoBeanTheme.teal).opacity(0.28),
                        radius: 12,
                        y: 6
                    )
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 12) {
                Button {
                    triggerHighlight(note: "")
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "star.fill")
                        Text("高光打标")
                            .fontWeight(.semibold)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .background(EchoBeanTheme.amber.opacity(0.15), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(EchoBeanTheme.amber.opacity(0.35), lineWidth: 1)
                    )
                    .foregroundStyle(EchoBeanTheme.amber)
                }
                .buttonStyle(.plain)
                .simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.45).onEnded { _ in
                        showHighlightPrompt = true
                    }
                )

                Button {
                    showHighlightPrompt = true
                } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.body.weight(.semibold))
                        .frame(width: 48, height: 48)
                        .background(EchoBeanTheme.subtleSurface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .foregroundStyle(EchoBeanTheme.amber)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("带备注高光打标")

                Button {
                    showAddClipSheet = true
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "link.badge.plus")
                        Text("添加视频链接")
                            .fontWeight(.semibold)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .background(EchoBeanTheme.subtleSurface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .foregroundStyle(.primary)
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Live Sync Queue Preview

    private var syncQueuePreviewCard: some View {
        NavigationLink {
            SyncQueueView(syncManager: syncManager)
        } label: {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("同步队列", systemImage: "arrow.triangle.2.circlepath.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(EchoBeanTheme.teal)

                    Spacer()

                    if syncManager.isSyncing {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text(syncManager.totalPendingCount == 0 ? "全部已同步" : "待上传 \(syncManager.totalPendingCount) 项")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(syncManager.totalPendingCount == 0 ? .green : EchoBeanTheme.amber)
                    }

                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }

                if syncManager.recentAudioChunks.isEmpty && syncManager.recentClips.isEmpty {
                    Text("语音切片与抖音 / B站 / YouTube 链接将自动在此排队并静默传回 Mac。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    VStack(spacing: 8) {
                        ForEach(Array(syncManager.recentAudioChunks.prefix(2))) { chunk in
                            HStack(spacing: 8) {
                                Image(systemName: chunk.isHighlight ? "star.fill" : "waveform")
                                    .font(.caption)
                                    .foregroundStyle(chunk.isHighlight ? EchoBeanTheme.amber : EchoBeanTheme.teal)
                                Text("语音 \(EchoBeanTheme.formatChineseDuration(chunk.durationSec))")
                                    .font(.caption.weight(.medium))
                                Spacer()
                                Text(miniStatusText(chunk.status))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        ForEach(Array(syncManager.recentClips.prefix(2))) { clip in
                            HStack(spacing: 8) {
                                Image(systemName: EchoBeanTheme.sourceSymbolName(clip.sourceApp))
                                    .font(.caption)
                                    .foregroundStyle(EchoBeanTheme.teal)
                                Text("\(EchoBeanTheme.sourceDisplayName(clip.sourceApp)) · \(clip.url)")
                                    .font(.caption)
                                    .lineLimit(1)
                                Spacer()
                                Text(miniStatusText(clip.status))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .padding(16)
            .background(EchoBeanTheme.cardBackground, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private func miniStatusText(_ status: SyncItemStatus) -> String {
        switch status {
        case .pending: return "等待上传"
        case .uploading: return "上传中"
        case .uploaded: return "已同步"
        case .failed: return "等待重试"
        }
    }

    private func toastBanner(_ message: String) -> some View {
        Text(message)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(EchoBeanTheme.teal.opacity(0.95), in: Capsule())
            .shadow(color: .black.opacity(0.15), radius: 8, y: 4)
    }

    // MARK: - Actions

    private func triggerHighlight(note: String) {
        let generator = UINotificationFeedbackGenerator()
        generator.notificationOccurred(.success)
        if recorder.state == .recording && recorder.isSpeechActive {
            recorder.markCurrentChunkHighlight(note: note)
        }
        syncManager.enqueueHighlight(note: note)
        showToast(note.isEmpty ? "已添加高光打标" : "已添加高光打标：\(note)")
    }

    private func handleScannedPairingCode(_ code: String) {
        do {
            let route = try URLSchemeParser.parse(code)
            if case .pair(let payload) = route {
                syncManager.applyPairing(payload)
                showToast("已配对：\(payload.name)")
            } else {
                showToast("该二维码不是 Mac 配对码")
            }
        } catch {
            showToast("无法识别配对二维码")
        }
    }

    private func showToast(_ text: String) {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
            toastMessage = text
        }
        Task {
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            withAnimation(.easeOut(duration: 0.25)) {
                if toastMessage == text {
                    toastMessage = nil
                }
            }
        }
    }
}
