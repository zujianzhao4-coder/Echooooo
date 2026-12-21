import AppKit
import SwiftUI

struct AppleVoiceMemosSheet: View {
    enum SyncBaselineChoice: String, CaseIterable, Identifiable {
        case todayOnly = "今天及以后新增"
        case last7Days = "最近 7 天"
        case allRecent = "手动勾选导入"

        var id: String { rawValue }
    }

    @ObservedObject var appState: AppState
    let onDismiss: () -> Void

    @State private var enabledDraft: Bool = false
    @State private var preferAppleTranscriptDraft: Bool = true
    @State private var baselineChoice: SyncBaselineChoice = .todayOnly
    @State private var didInit = false
    @State private var isHydratingDraft = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            headerSection
            accessStatusBanner
            controlsSection
            recordingsListSection
            shortcutInboxBridgeFooter
        }
        .padding(20)
        .frame(width: 590)
        .onAppear {
            if !didInit {
                isHydratingDraft = true
                didInit = true
                enabledDraft = appState.config.voiceMemosEnabled ?? false
                preferAppleTranscriptDraft = appState.config.voiceMemosPreferAppleTranscript ?? true
                let ts = appState.config.voiceMemosSinceTs ?? 0
                let todayStart = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970
                if ts <= 0 {
                    baselineChoice = .allRecent
                } else if ts >= todayStart - 3600 {
                    baselineChoice = .todayOnly
                } else {
                    baselineChoice = .last7Days
                }
                Task { @MainActor in
                    isHydratingDraft = false
                }
            }
            Task { await appState.refreshVoiceMemosStatusAndList() }
        }
    }

    private var headerSection: some View {
        HStack(spacing: 12) {
            ZStack(alignment: .bottomTrailing) {
                EchoAssetImage(.deviceAppleVoiceMemos, size: 50, cornerRadius: 12)
                EchoAssetImage(.deviceAppleWatchIphone, size: 22, cornerRadius: 6)
                    .offset(x: 4, y: 4)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text("Apple 语音备忘录直连（iPhone / Watch）")
                        .font(.headline)
                    StatusPill(
                        text: appState.voiceMemosStatus?.readable == true ? "免上架可用" : "系统原生通道",
                        color: appState.voiceMemosStatus?.readable == true ? .green : DesignTokens.Colors.accent
                    )
                }
                Text("手机与手表暂不上架 App Store 时，用系统「语音备忘录」录音即可经 iCloud 自动汇总进 Echooooo，支持 .qta / .m4a 与 Apple 原生字幕。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer()

            Button("关闭", action: onDismiss)
                .buttonStyle(.bordered)
                .keyboardShortcut(.cancelAction)
        }
    }

    @ViewBuilder
    private var accessStatusBanner: some View {
        let st = appState.voiceMemosStatus
        if st?.permissionDenied == true {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "lock.shield.fill")
                        .foregroundStyle(.orange)
                    Text("macOS 隐私保护拦截了系统语音备忘录目录读取")
                        .font(.caption.weight(.semibold))
                }
                Text("请在「系统设置 -> 隐私与安全性 -> 完全磁盘访问权限」为终端/Echooooo 授权，或直接用下方 iCloud「Echooooo Inbox」快捷指令通道。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Button("打开系统磁盘权限设置") {
                        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                            NSWorkspace.shared.open(u)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    .controlSize(.small)

                    Button("重新检测") {
                        Task { await appState.refreshVoiceMemosStatusAndList() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(12)
            .background(Color.orange.opacity(0.10))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        } else if st?.readable == true {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.seal.fill")
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("已定位系统语音备忘录库 · 当前检测到 \(st?.audioCount ?? 0) 条录音")
                        .font(.caption.weight(.semibold))
                        .contentTransition(.numericText())
                    Text(EchoTheme.friendlyPathDisplay(st?.folder ?? ""))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button("刷新列表") {
                    Task { await appState.refreshVoiceMemosStatusAndList() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(10)
            .background(Color.green.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        } else {
            HStack(spacing: 8) {
                Image(systemName: "icloud.and.arrow.down")
                    .foregroundStyle(DesignTokens.Colors.accent)
                Text(st?.error.isEmpty == false ? (st?.error ?? "") : "请确认 Mac 与 iPhone / Watch 登录同一 Apple ID 并开启「语音备忘录 iCloud 同步」，或使用下方快捷指令收件箱。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(10)
            .background(DesignTokens.Colors.subtleSurface)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    private var controlsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Toggle("后台自动增量同步新录音（每 \(appState.voiceMemosStatus?.pollSec ?? 15) 秒检测）", isOn: $enabledDraft)
                    .font(.caption.weight(.medium))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .onChange(of: enabledDraft) { _, newValue in
                        guard !isHydratingDraft else { return }
                        let sinceVal: Double? = (baselineChoice == .todayOnly && (appState.config.voiceMemosSinceTs ?? 0) <= 0)
                            ? Date().timeIntervalSince1970 - 3600
                            : nil
                        Task { await appState.updateVoiceMemosSettings(enabled: newValue, sinceEpoch: sinceVal) }
                    }
                Spacer()
            }

            HStack {
                Toggle("优先复用 Apple 原生转写文本（tsrp），秒级完成且保留原音频回听", isOn: $preferAppleTranscriptDraft)
                    .font(.caption)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .onChange(of: preferAppleTranscriptDraft) { _, newValue in
                        guard !isHydratingDraft else { return }
                        Task { await appState.updateVoiceMemosSettings(preferAppleTranscript: newValue) }
                    }
                Spacer()
            }

            HStack(spacing: 8) {
                Text("自动同步范围")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("", selection: $baselineChoice) {
                    ForEach(SyncBaselineChoice.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 320)
                .onChange(of: baselineChoice) { _, choice in
                    guard !isHydratingDraft else { return }
                    let epoch: Double
                    switch choice {
                    case .todayOnly:
                        epoch = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970
                    case .last7Days:
                        epoch = Date().timeIntervalSince1970 - 7 * 86400
                    case .allRecent:
                        epoch = 0
                    }
                    Task { await appState.updateVoiceMemosSettings(sinceEpoch: epoch) }
                }

                Spacer()
            }
        }
        .padding(12)
        .background(DesignTokens.Colors.subtleSurface)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var recordingsListSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("最近语音备忘录（\(appState.voiceMemosList.count) 条）")
                    .font(.subheadline.weight(.semibold))
                    .contentTransition(.numericText())
                Spacer()
                Button {
                    Task { await appState.syncVoiceMemos(limit: 5) }
                } label: {
                    HStack(spacing: 4) {
                        if appState.isSyncingVoiceMemos {
                            ProgressView().controlSize(.small).scaleEffect(0.7)
                        }
                        Text(appState.isSyncingVoiceMemos ? "导入中…" : "导入最新 5 条")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(DesignTokens.Colors.accent)
                .controlSize(.small)
                .disabled(appState.isSyncingVoiceMemos || appState.voiceMemosList.isEmpty)
            }

            if appState.isLoadingVoiceMemos && appState.voiceMemosList.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在读取语音备忘录清单…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 110)
            } else if appState.voiceMemosList.isEmpty {
                Text("未发现新的语音备忘录。在 Apple Watch 抬腕录音或 iPhone 录音完成后会自动出现在这里。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 80)
                    .background(DesignTokens.Colors.subtleSurface.opacity(0.6))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(appState.voiceMemosList) { item in
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(item.title)
                                            .font(.caption.weight(.semibold))
                                            .lineLimit(1)
                                        Text(".\(item.fileExt)")
                                            .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Color.primary.opacity(0.06))
                                            .clipShape(Capsule())
                                    }
                                    HStack(spacing: 8) {
                                        if item.durationSec > 0 {
                                            Text(EchoTheme.formatSeconds(item.durationSec))
                                        }
                                        if !item.recordedAt.isEmpty {
                                            Text(String(item.recordedAt.prefix(16)).replacingOccurrences(of: "T", with: " "))
                                        }
                                        if !item.folderName.isEmpty {
                                            Text(item.folderName)
                                        }
                                    }
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                }

                                Spacer()

                                if item.alreadySynced {
                                    StatusPill(text: "已同步", color: .green)
                                } else {
                                    Button("导入") {
                                        Task { await appState.syncVoiceMemos(uniqueIds: [item.uniqueId]) }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(appState.isSyncingVoiceMemos)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(DesignTokens.Colors.subtleSurface)
                            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                        }
                    }
                }
                .frame(maxHeight: 200)
            }
        }
    }

    private var shortcutInboxBridgeFooter: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("备用通路：Apple 快捷指令 + iCloud 收件箱", systemImage: "square.and.arrow.up.on.square")
                    .font(.caption.weight(.semibold))
                Spacer()
            }
            Text("不开启全盘权限时，也可在 iPhone/Watch 任意一条语音备忘录点「共享 -> Echooooo 语音收件箱」，一键隔空投递至 iCloud。")
                .font(.caption2)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Button("启用 iCloud 收件箱监听") {
                    Task { await appState.enableICloudShortcutInboxWatcher() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("安装「语音备忘录直传」快捷指令") {
                    appState.openVoiceMemosInboxShortcutFile()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(12)
        .background(DesignTokens.Colors.subtleSurface.opacity(0.75))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
