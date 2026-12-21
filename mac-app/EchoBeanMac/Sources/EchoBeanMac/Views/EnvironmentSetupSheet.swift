import AppKit
import SwiftUI

struct EnvironmentSetupSheet: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var preflight: EnvironmentPreflightService
    @Environment(\.dismiss) private var dismiss

    init(appState: AppState) {
        self.appState = appState
        _preflight = ObservedObject(wrappedValue: appState.environmentPreflight)
    }

    private var missingRequiredCount: Int {
        preflight.missingRequiredCount
    }

    var body: some View {
        VStack(spacing: 0) {
            headerSection
                .padding(.horizontal, DesignTokens.Spacing.xxl)
                .padding(.top, DesignTokens.Spacing.xl)
                .padding(.bottom, DesignTokens.Spacing.lg)

            Divider()
                .overlay(DesignTokens.CeramicGlass.subtleDivider)

            ScrollView {
                EnvironmentPreflightSection(appState: appState, mode: .sheet)
                    .padding(DesignTokens.Spacing.xxl)
            }

            Divider()
                .overlay(DesignTokens.CeramicGlass.subtleDivider)

            footerSection
                .padding(.horizontal, DesignTokens.Spacing.xxl)
                .padding(.vertical, DesignTokens.Spacing.lg)
        }
        .frame(width: 700, height: 620)
        .background(DesignTokens.CeramicGlass.popoverCanvas)
        .environment(\.colorScheme, .light)
        .onAppear {
            Task {
                await appState.refreshEnvironmentPreflight()
            }
        }
    }

    // MARK: - Header

    private var headerSection: some View {
        let isReady = missingRequiredCount == 0
        let tint = isReady ? DesignTokens.CeramicGlass.emerald : DesignTokens.CeramicGlass.amber

        return HStack(alignment: .center, spacing: DesignTokens.Spacing.md) {
            ZStack {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.control, style: .continuous)
                    .fill(tint.opacity(0.14))
                    .frame(width: 38, height: 38)
                Image(systemName: isReady ? "checkmark.shield.fill" : "wrench.and.screwdriver.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(tint)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("本地工作台环境检测与部署")
                    .font(.headline)
                    .foregroundStyle(DesignTokens.CeramicGlass.inkPrimary)
                Text(
                    isReady
                        ? "核心运行环境均已通过检测，可离线录音与转写"
                        : "首次安装或缺少本地依赖时，可直接在应用内一键下载并部署"
                )
                .font(.caption)
                .foregroundStyle(DesignTokens.CeramicGlass.inkSecondary)
            }

            Spacer()

            Button {
                Task { await appState.refreshEnvironmentPreflight() }
            } label: {
                if preflight.isChecking {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.mini)
                        Text("检测中…")
                    }
                } else {
                    Label("重新检测", systemImage: "arrow.clockwise")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(preflight.isChecking)
        }
    }

    // MARK: - Footer

    private var footerSection: some View {
        HStack {
            if !appState.processManager.runState.isRunning && preflight.isBackendRuntimeReady {
                Button("启动本地后台服务") {
                    Task {
                        await appState.processManager.restartBackend()
                        await appState.refreshAll(loadConfig: true)
                        await appState.refreshEnvironmentPreflight()
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(DesignTokens.CeramicGlass.emerald)
                .controlSize(.regular)
            } else if missingRequiredCount == 0 {
                Label("核心环境已完备", systemImage: "checkmark.circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(DesignTokens.CeramicGlass.emerald)
            } else {
                Text("也可在「设置 → 本地环境检测与一键部署」随时检测或部署")
                    .font(.caption)
                    .foregroundStyle(DesignTokens.CeramicGlass.inkSecondary)
            }

            Spacer()

            Button("完成") {
                dismiss()
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .keyboardShortcut(.cancelAction)
        }
    }
}
