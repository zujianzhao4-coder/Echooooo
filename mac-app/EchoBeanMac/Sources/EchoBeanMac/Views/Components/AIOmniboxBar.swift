import SwiftUI

/// Unified Apple-grade AI Omnibox + Proactive Clipboard Capsule + Non-Intrusive Health Pill.
/// Auto-detects URL / share-copy vs keyword filter vs natural-language AI question as you type.
struct AIOmniboxBar: View {
    @ObservedObject var appState: AppState
    @ObservedObject var clipboardMonitor: ClipboardLinkMonitor
    @Binding var queryText: String
    var isFocused: FocusState<Bool>.Binding

    let onOpenClipSheet: () -> Void
    let onSubmitURL: (String) -> Void
    let onAskAI: (String) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var detectedURL: ShareTextExtractor.Result? {
        ShareTextExtractor.extract(from: queryText)
    }

    private var looksLikeQuestion: Bool {
        let trimmed = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, detectedURL == nil else { return false }
        let lower = trimmed.lowercased()
        if trimmed.hasSuffix("?") || trimmed.hasSuffix("？") { return true }
        let prefixes = ["怎么", "如何", "什么", "为什么", "帮我", "总结", "梳理", "列出", "回顾", "哪些", "有没有", "是否", "who ", "what ", "why ", "how ", "summarize"]
        return prefixes.contains { lower.hasPrefix($0) } || trimmed.count >= 16
    }

    var body: some View {
        VStack(spacing: 8) {
            omniboxField

            if let clip = clipboardMonitor.detectedClip {
                proactiveClipboardCapsule(clip)
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }

            if let diag = appState.diagnostics, diag.hasIssues {
                diagnosticsWarningCapsule(diag)
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86), value: clipboardMonitor.detectedClip?.url)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: detectedURL?.url)
    }

    // MARK: - Main Omnibox Input

    private var omniboxField: some View {
        HStack(spacing: 9) {
            Image(systemName: detectedURL != nil ? "link.badge.plus" : (looksLikeQuestion ? "sparkles" : "magnifyingglass"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(detectedURL != nil ? DesignTokens.Colors.indigo : (looksLikeQuestion ? DesignTokens.Colors.accent : .secondary))
                .frame(width: 16)

            TextField("粘贴视频/播客链接直接提炼，输入关键词筛选，或直接问 AI… (⌘K)", text: $queryText)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused(isFocused)
                .onSubmit {
                    handlePrimarySubmit()
                }

            if let extracted = detectedURL {
                HStack(spacing: 6) {
                    Text(extracted.platform)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(DesignTokens.Colors.indigo)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(DesignTokens.Colors.indigo.opacity(0.12))
                        .clipShape(Capsule())

                    Button {
                        handlePrimarySubmit()
                    } label: {
                        HStack(spacing: 4) {
                            if appState.isSubmittingClip {
                                ProgressView()
                                    .controlSize(.mini)
                                    .tint(.white)
                            } else {
                                Image(systemName: "return")
                                    .font(.system(size: 10, weight: .bold))
                            }
                            Text("一键解析提炼")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(EchoTheme.recordIdleGradient)
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(appState.isSubmittingClip)
                }
            } else {
                if !queryText.isEmpty {
                    Button {
                        queryText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("清空输入")
                }

                Button {
                    let q = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
                    onAskAI(q)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("问 AI")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundStyle(looksLikeQuestion ? .white : DesignTokens.Colors.accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                        Capsule(style: .continuous)
                            .fill(looksLikeQuestion ? AnyShapeStyle(EchoTheme.recordIdleGradient) : AnyShapeStyle(DesignTokens.Colors.accent.opacity(0.11)))
                    )
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.return, modifiers: .command)
                .help("跨天检索全部历史记忆并由 AI 作答 (⌘↵ / ⌘J)")
            }
        }
        .padding(.horizontal, 13)
        .frame(height: 36)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(DesignTokens.Colors.cardBackground)
                .shadow(color: DesignTokens.Elevation.cardShadowColor, radius: 5, y: 1.5)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    detectedURL != nil
                        ? DesignTokens.Colors.indigo.opacity(0.45)
                        : (isFocused.wrappedValue ? DesignTokens.Colors.accent.opacity(0.45) : DesignTokens.Colors.hairlineBorder),
                    lineWidth: (isFocused.wrappedValue || detectedURL != nil) ? 1.2 : 1
                )
        )
    }

    // MARK: - Proactive Clipboard Capsule

    private func proactiveClipboardCapsule(_ clip: DetectedClipboardLink) -> some View {
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(DesignTokens.Colors.indigo.opacity(0.14))
                    .frame(width: 24, height: 24)
                Image(systemName: "link.badge.plus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(DesignTokens.Colors.indigo)
            }

            HStack(spacing: 6) {
                Text("检测到 \(clip.platformLabel) 链接")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: true, vertical: false)

                Text("·")
                    .foregroundStyle(.tertiary)

                Text(clip.suggestedNote.isEmpty ? "一键收录并 AI 提炼核心要点" : clip.suggestedNote)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8)

            Button {
                let raw = clip.rawText
                let note = clip.suggestedNote
                clipboardMonitor.markConsumed(clip.url)
                Task {
                    _ = await appState.submitClip(url: raw, note: note)
                }
            } label: {
                HStack(spacing: 4) {
                    if appState.isSubmittingClip {
                        ProgressView().controlSize(.mini).tint(.white)
                    } else {
                        Image(systemName: "sparkles")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    Text("一键收录")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 11)
                .padding(.vertical, 4.5)
                .background(EchoTheme.recordIdleGradient)
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(appState.isSubmittingClip)

            Button {
                clipboardMonitor.dismiss()
            } label: {
                Text("忽略")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.05))
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(DesignTokens.Colors.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(DesignTokens.Colors.indigo.opacity(0.055))
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(DesignTokens.Colors.indigo.opacity(0.24), lineWidth: 1)
        )
    }

    // MARK: - Non-Intrusive Diagnostics Warning Capsule

    private func diagnosticsWarningCapsule(_ diag: DiagnosticsResponse) -> some View {
        let firstIssue = diag.checks.first {
            let sev = $0.severity.lowercased()
            return sev == "error" || sev == "warning" || sev == "warn"
        }
        let summaryText: String = {
            if diag.stuckTasksCount > 0 {
                return "检测到 \(diag.stuckTasksCount) 条任务长时间卡住，建议一键恢复"
            }
            if let issue = firstIssue {
                return "\(issue.title)：\(issue.detail)"
            }
            return "本地引擎检测到可自动修复项"
        }()

        return HStack(spacing: 9) {
            Image(systemName: "wrench.and.screwdriver.fill")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(DesignTokens.Colors.amber)

            Text(summaryText)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 8)

            Button {
                Task { await appState.runDiagnosticsRepair(action: "all") }
            } label: {
                HStack(spacing: 4) {
                    if appState.isRunningDiagnosticsRepair {
                        ProgressView().controlSize(.mini).tint(.white)
                    }
                    Text(appState.isRunningDiagnosticsRepair ? "修复中..." : "一键修复")
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 3.5)
                .background(DesignTokens.Colors.amber)
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(appState.isRunningDiagnosticsRepair)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6.5)
        .background(DesignTokens.Colors.amber.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(DesignTokens.Colors.amber.opacity(0.26), lineWidth: 1)
        )
    }

    // MARK: - Submit Dispatch

    private func handlePrimarySubmit() {
        let trimmed = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            onOpenClipSheet()
            return
        }
        if detectedURL != nil {
            onSubmitURL(trimmed)
        } else if looksLikeQuestion {
            onAskAI(trimmed)
        }
    }
}
