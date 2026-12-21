import EchoBeanCore
import SwiftUI
import UIKit

/// Sheet for adding a Bilibili, Douyin, YouTube, Xiaohongshu, podcast, or web link
/// styled in Echooooo's Bright Apple Daylight / Warm Ceramic Liquid Glass aesthetic.
struct AddClipSheet: View {
    @Environment(\.dismiss) private var dismiss

    let onSubmit: (_ url: String, _ sourceApp: String, _ note: String) -> Void

    @State private var rawInput: String = ""
    @State private var note: String = ""
    @State private var autoFilledNote: String = ""
    @State private var detectedSource: String = "web"
    @State private var extractedURL: String?
    @State private var clipboardBanner: String?
    @State private var lastAnalyzedInput: String = ""

    private let quickNoteTags = ["关键灵感", "深度复盘", "待听收藏", "金句摘录"]

    var body: some View {
        NavigationStack {
            ZStack {
                EchoBeanTheme.canvasBackground.ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 14) {
                        linkComposerCard
                        noteComposerCard
                        shortcutTipCard
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 12)
                    .padding(.bottom, 28)
                }
            }
            .navigationTitle("粘贴链接收内容")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .foregroundStyle(EchoBeanTheme.inkSecondary)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("收录整理") {
                        submit()
                    }
                    .fontWeight(.bold)
                    .foregroundStyle(resolvedURL == nil ? EchoBeanTheme.inkSecondary.opacity(0.45) : EchoBeanTheme.teal)
                    .disabled(resolvedURL == nil)
                }
            }
            .safeAreaInset(edge: .bottom) {
                bottomSubmitBar
            }
            .onAppear {
                detectClipboardHintSilently()
            }
        }
    }

    // MARK: - Bright Ceramic Glass Cards

    private var linkComposerCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Label(
                    EchoBeanTheme.sourceDisplayName(detectedSource),
                    systemImage: EchoBeanTheme.sourceSymbolName(detectedSource)
                )
                .font(.caption.weight(.bold))
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(EchoBeanTheme.emeraldSoftTint, in: Capsule())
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

            TextField(
                "粘贴 B站 / 抖音 / YouTube / 小红书 / 播客或网页链接",
                text: $rawInput,
                axis: .vertical
            )
            .font(.subheadline)
            .foregroundStyle(EchoBeanTheme.inkPrimary)
            .lineLimit(2...5)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .padding(12)
            .background(EchoBeanTheme.subtleSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(
                        resolvedURL != nil ? EchoBeanTheme.teal.opacity(0.35) : EchoBeanTheme.cardBorder,
                        lineWidth: 1
                    )
            )
            .onChange(of: rawInput) { _, newValue in
                analyzeInput(newValue)
            }

            if let clipboardBanner {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(EchoBeanTheme.teal)
                    Text(clipboardBanner)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(EchoBeanTheme.teal)
                }
            }

            if let extractedURL, extractedURL != rawInput.trimmingCharacters(in: .whitespacesAndNewlines) {
                HStack(spacing: 6) {
                    Image(systemName: "link")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(EchoBeanTheme.inkSecondary)
                    Text("已提取直链：\(extractedURL)")
                        .font(.caption)
                        .foregroundStyle(EchoBeanTheme.inkSecondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(EchoBeanTheme.subtleSurface.opacity(0.8), in: Capsule())
            }

            // Supported platform badges
            HStack(spacing: 6) {
                ForEach(["B站", "抖音", "YouTube", "小红书", "小宇宙"], id: \.self) { label in
                    Text(label)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(EchoBeanTheme.inkSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(EchoBeanTheme.subtleSurface, in: Capsule())
                }
            }
        }
        .padding(16)
        .background(EchoBeanTheme.glassSurface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
        .shadow(color: EchoBeanTheme.glassShadow, radius: 12, y: 4)
    }

    private var noteComposerCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("补充备注")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(EchoBeanTheme.inkSecondary)
                Spacer()
                Text("可选")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.tertiary)
            }

            TextField("写一句要点、问题或主题，方便稍后检索", text: $note, axis: .vertical)
                .font(.subheadline)
                .foregroundStyle(EchoBeanTheme.inkPrimary)
                .lineLimit(1...3)
                .padding(12)
                .background(EchoBeanTheme.subtleSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(quickNoteTags, id: \.self) { tag in
                        Button {
                            let generator = UIImpactFeedbackGenerator(style: .light)
                            generator.impactOccurred()
                            if note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                note = tag
                            } else if !note.contains(tag) {
                                note = "\(note) · \(tag)"
                            }
                        } label: {
                            Text("+ \(tag)")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(EchoBeanTheme.teal)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(EchoBeanTheme.emeraldSoftTint.opacity(0.75), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(16)
        .background(EchoBeanTheme.glassSurface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
        .shadow(color: EchoBeanTheme.glassShadow, radius: 10, y: 4)
    }

    private var shortcutTipCard: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "square.and.arrow.up.circle.fill")
                .font(.title3)
                .foregroundStyle(EchoBeanTheme.teal)

            VStack(alignment: .leading, spacing: 3) {
                Text("系统分享菜单也可一键收录")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(EchoBeanTheme.inkPrimary)
                Text("在 B站、抖音、YouTube、小红书或小宇宙点「分享 → 存入 Echooooo」，会自动提取正文并同步至 Mac 本地整理。")
                    .font(.caption)
                    .foregroundStyle(EchoBeanTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(EchoBeanTheme.glassSurface.opacity(0.85), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(EchoBeanTheme.cardBorder, lineWidth: 1)
        )
    }

    private var bottomSubmitBar: some View {
        VStack(spacing: 0) {
            Button {
                let generator = UIImpactFeedbackGenerator(style: .medium)
                generator.impactOccurred()
                submit()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .font(.subheadline.weight(.bold))
                    Text(resolvedURL == nil ? "请先粘贴或输入链接" : "存入 Echooooo 并整理要点")
                        .font(.subheadline.weight(.bold))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .background(
                    resolvedURL == nil
                        ? AnyShapeStyle(EchoBeanTheme.inkSecondary.opacity(0.35))
                        : AnyShapeStyle(EchoBeanTheme.studioHeroGradient),
                    in: Capsule()
                )
                .shadow(
                    color: resolvedURL == nil ? .clear : EchoBeanTheme.teal.opacity(0.24),
                    radius: 10,
                    y: 4
                )
            }
            .buttonStyle(.plain)
            .disabled(resolvedURL == nil)
            .padding(.horizontal, 18)
            .padding(.top, 10)
            .padding(.bottom, 12)
        }
        .background(EchoBeanTheme.canvasBackground.opacity(0.94))
    }

    // MARK: - Link Extraction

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
        UIPasteboard.general.detectPatterns(for: [.probableWebURL], inItemSet: nil) { result in
            guard case .success(let itemPatterns) = result,
                  itemPatterns.contains(where: { $0.contains(.probableWebURL) }) else {
                return
            }
            Task { @MainActor in
                if rawInput.isEmpty {
                    clipboardBanner = "检测到剪贴板中有链接，轻点右上角「粘贴」即可一键填入"
                }
            }
        }
    }

    private func applyPastedText(_ pasteText: String) {
        let trimmed = pasteText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if let payload = URLSchemeParser.extractSharePayload(from: trimmed) {
            lastAnalyzedInput = trimmed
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
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            lastAnalyzedInput = ""
            extractedURL = nil
            detectedSource = "web"
            clipboardBanner = nil
            if !autoFilledNote.isEmpty && note.trimmingCharacters(in: .whitespacesAndNewlines) == autoFilledNote {
                note = ""
            }
            autoFilledNote = ""
            return
        }
        guard value != lastAnalyzedInput else { return }
        lastAnalyzedInput = value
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
