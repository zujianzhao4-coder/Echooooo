import SwiftUI

struct MainWindowView: View {
    @ObservedObject var appState: AppState

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            ZStack(alignment: .bottomTrailing) {
                detailContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if let banner = appState.banner {
                    bannerToast(banner)
                        .padding(20)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.spring(response: 0.3, dampingFraction: 0.85), value: appState.banner)
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 960, minHeight: 660)
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(EchoTheme.heroGradient)
                        .frame(width: 34, height: 34)
                    Image(systemName: "waveform")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text("录音豆 EchoBean")
                        .font(.headline)
                    Text("本地知识蒸馏台")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)
            .padding(.bottom, 10)

            List(MainTab.allCases, selection: $appState.selectedTab) { tab in
                NavigationLink(value: tab) {
                    HStack(spacing: 10) {
                        Image(systemName: tab.icon)
                            .font(.body)
                            .foregroundStyle(appState.selectedTab == tab ? EchoTheme.indigoAccent : .secondary)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(tab.rawValue)
                                .font(.body.weight(.medium))
                            Text(tab.subtitle)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .listStyle(.sidebar)

            Divider()

            sidebarStatusFooter
                .padding(12)
        }
        .navigationSplitViewColumnWidth(min: 215, ideal: 235, max: 260)
    }

    private var sidebarStatusFooter: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(appState.processManager.runState.isRunning ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
                Text(appState.processManager.runState.label)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Spacer()
            }

            HStack(spacing: 6) {
                Text("127.0.0.1:\(String(appState.processManager.port))")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
                if appState.processManager.runState.isRunning {
                    Button {
                        Task { await appState.processManager.restartBackend() }
                    } label: {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .help("重启服务")

                    if case .runningManaged = appState.processManager.runState {
                        Button {
                            appState.processManager.stopBackend()
                        } label: {
                            Image(systemName: "stop.circle")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                        .buttonStyle(.borderless)
                        .help("停止服务")
                    }
                } else {
                    Button {
                        Task { await appState.processManager.startBackend() }
                    } label: {
                        Label("启动", systemImage: "play.fill")
                            .font(.caption)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    .tint(EchoTheme.tealAccent)
                }
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private var detailContent: some View {
        switch appState.selectedTab {
        case .connect:
            ConnectPairView(appState: appState)
        case .tasks:
            LiveTasksView(appState: appState)
        case .digest:
            WorkbenchView(appState: appState)
        case .sync:
            SyncKnowledgeView(appState: appState)
        case .setup:
            SetupSettingsView(appState: appState)
        }
    }

    private func bannerToast(_ banner: BannerNotice) -> some View {
        HStack(spacing: 10) {
            Image(systemName: banner.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(banner.isError ? .red : .green)
            Text(banner.message)
                .font(.callout)
                .foregroundStyle(.primary)
            Button {
                appState.banner = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: .black.opacity(0.16), radius: 10, y: 4)
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(banner.isError ? Color.red.opacity(0.35) : Color.green.opacity(0.3), lineWidth: 1)
        )
    }
}
