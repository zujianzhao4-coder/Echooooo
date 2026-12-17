import EchoBeanCore
import SwiftUI
import UIKit

/// Sheet for adding a Douyin, YouTube, Bilibili, Xiaohongshu, or web link with clipboard auto-detection.
struct AddClipSheet: View {
    @Environment(\.dismiss) private var dismiss

    let onSubmit: (_ url: String, _ sourceApp: String, _ note: String) -> Void

    @State private var rawInput: String = ""
    @State private var note: String = ""
    @State private var autoFilledNote: String = ""
    @State private var detectedSource: String = "web"
    @State private var extractedURL: String?
    @State private var clipboardBanner: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label(EchoBeanTheme.sourceDisplayName(detectedSource), systemImage: EchoBeanTheme.sourceSymbolName(detectedSource))
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(EchoBeanTheme.teal.opacity(0.14), in: Capsule())
                                .foregroundStyle(EchoBeanTheme.teal)

                            Spacer()

                            PasteButton(payloadType: String.self) { items in
                                if let text = items.first {
                                    applyPastedText(text)
                                }
                            }
                            .labelStyle(.titleAndIcon)
                            .buttonBorderShape(.capsule)
                            .tint(EchoBeanTheme.teal)
                            .controlSize(.small)
                        }

                        TextField("粘贴 B站 / 抖音 / YouTube / 小红书 / 播客或网页链接", text: $rawInput, axis: .vertical)
                            .lineLimit(2...5)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onChange(of: rawInput) { _, newValue in
                                analyzeInput(newValue)
                            }

                        if let clipboardBanner {
                            Text(clipboardBanner)
                                .font(.caption)
                                .foregroundStyle(EchoBeanTheme.teal)
                        }

                        if let extractedURL, extractedURL != rawInput.trimmingCharacters(in: .whitespacesAndNewlines) {
                            Text("已自动提取链接：\(extractedURL)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    .padding(.vertical, 4)
                } header: {
                    Text("视频 / 网页链接")
                }

                Section {
                    TextField("可选备注（如：演讲重点、灵感来源）", text: $note, axis: .vertical)
                        .lineLimit(1...3)
                } header: {
                    Text("备注")
                }

                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 12) {
                            Image(systemName: "square.and.arrow.up")
                                .foregroundStyle(EchoBeanTheme.teal)
                            Text("提示：在抖音、B站、YouTube、小红书或小宇宙点击「分享 → 存入 Echooooo」即可通过系统快捷指令一键入库。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Text("可通过仓库 shortcuts/Echooooo_Clip.shortcut 预置文件直接导入快捷指令（详见使用指南）。")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .navigationTitle("添加视频 / 音频链接")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("存入 Echooooo") {
                        submit()
                    }
                    .fontWeight(.semibold)
                    .disabled(resolvedURL == nil)
                }
            }
            .onAppear {
                detectClipboardHintSilently()
            }
        }
    }

    private var resolvedURL: String? {
        if let extractedURL {
            return extractedURL
        }
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URL(string: trimmed),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              parsed.host != nil else {
            return nil
        }
        return trimmed
    }

    private func detectClipboardHintSilently() {
        UIPasteboard.general.detectPatterns(for: [.probableWebURL]) { result in
            DispatchQueue.main.async {
                if case .success(let patterns) = result, patterns.contains(.probableWebURL), rawInput.isEmpty {
                    clipboardBanner = "检测到剪贴板中有链接，轻点上方「粘贴」即可一键填入"
                }
            }
        }
    }

    private func applyPastedText(_ pasteText: String) {
        let trimmed = pasteText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if let payload = URLSchemeParser.extractSharePayload(from: trimmed) {
            rawInput = trimmed
            extractedURL = payload.url
            detectedSource = payload.sourceApp
            applyExtractedNote(payload.formattedNote)
            clipboardBanner = "已识别\(EchoBeanTheme.sourceDisplayName(payload.sourceApp))链接"
        } else {
            rawInput = trimmed
            analyzeInput(trimmed)
        }
    }

    private func analyzeInput(_ value: String) {
        if let payload = URLSchemeParser.extractSharePayload(from: value) {
            extractedURL = payload.url
            detectedSource = payload.sourceApp
            applyExtractedNote(payload.formattedNote)
        } else {
            extractedURL = nil
            detectedSource = URLSchemeParser.inferSourceApp(for: value)
        }
    }

    private func applyExtractedNote(_ extracted: String) {
        let trimmedCurrent = note.trimmingCharacters(in: .whitespacesAndNewlines)
        if !extracted.isEmpty && (trimmedCurrent.isEmpty || trimmedCurrent == autoFilledNote) {
            note = extracted
            autoFilledNote = extracted
        }
    }

    private func submit() {
        guard let finalURL = resolvedURL else { return }
        let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        onSubmit(finalURL, detectedSource, trimmedNote)
        dismiss()
    }
}
