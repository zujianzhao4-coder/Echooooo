import SwiftUI

struct GlossaryManagerSheet: View {
    @ObservedObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var newCanonical: String = ""
    @State private var newAliases: String = ""
    @State private var newCategory: String = ""
    @State private var filterText: String = ""

    private var pendingTerms: [GlossaryTerm] {
        appState.glossaryTerms.filter { !$0.approved }
    }

    private var approvedTerms: [GlossaryTerm] {
        let base = appState.glossaryTerms.filter { $0.approved }
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return base }
        return base.filter { term in
            term.canonical.lowercased().contains(q)
                || term.aliases.contains { $0.lowercased().contains(q) }
                || term.category.lowercased().contains(q)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            settingsBar
            Divider()
            addTermBar
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if !pendingTerms.isEmpty {
                        pendingSection
                    }
                    approvedSection
                }
                .padding(18)
            }
            .background(DesignTokens.Colors.windowBackground)
        }
        .frame(width: 620, height: 540)
        .background(DesignTokens.Colors.cardBackground)
        .task {
            await appState.loadGlossary()
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text("个人词库与语义学习")
                    .font(.system(size: 16, weight: .bold))
                Text("已采纳的词条会自动注入语音转写提示词、LLM 完善与搜索谐音匹配。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("完成") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private var settingsBar: some View {
        HStack(spacing: 18) {
            Toggle(isOn: Binding(
                get: { appState.config.glossaryEnabled ?? true },
                set: { val in
                    Task { await appState.updateConfigPatch(glossaryEnabled: val) }
                }
            )) {
                Text("启用个人词库")
                    .font(.caption.weight(.medium))
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            Toggle(isOn: Binding(
                get: { appState.config.autoPolishAfterTranscribe ?? false },
                set: { val in
                    Task { await appState.updateConfigPatch(autoPolishAfterTranscribe: val) }
                }
            )) {
                Text("转录后自动用 LLM 完善（关闭则先出原稿、按需点完善）")
                    .font(.caption.weight(.medium))
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            Spacer()
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(DesignTokens.Colors.subtleSurface.opacity(0.6))
    }

    private var addTermBar: some View {
        HStack(spacing: 8) {
            TextField("正确写法（如 GitHub）", text: $newCanonical)
                .textFieldStyle(.roundedBorder)
                .frame(width: 155)
            TextField("常见误写/谐音（逗号分隔，如 giub, gethub）", text: $newAliases)
                .textFieldStyle(.roundedBorder)
            TextField("分类（可选）", text: $newCategory)
                .textFieldStyle(.roundedBorder)
                .frame(width: 90)
            Button("添加") {
                let aliases = newAliases
                    .split(whereSeparator: { $0 == "," || $0 == "，" || $0 == ";" || $0 == "；" })
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                let canon = newCanonical
                let cat = newCategory
                newCanonical = ""
                newAliases = ""
                newCategory = ""
                Task {
                    await appState.addGlossaryTerm(canonical: canon, aliases: aliases, category: cat)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(DesignTokens.Colors.accent)
            .disabled(newCanonical.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 11)
    }

    private var pendingSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .foregroundStyle(DesignTokens.Colors.amber)
                Text("待确认的学习建议（\(pendingTerms.count)）")
                    .font(.subheadline.weight(.semibold))
            }
            ForEach(pendingTerms) { term in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            if !term.aliases.isEmpty {
                                Text(term.aliases.joined(separator: " / "))
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .strikethrough()
                                Image(systemName: "arrow.right")
                                    .font(.system(size: 9))
                                    .foregroundStyle(.secondary)
                            }
                            Text(term.canonical)
                                .font(.system(size: 13, weight: .semibold))
                            if !term.category.isEmpty {
                                Text(term.category)
                                    .font(.system(size: 10))
                                    .foregroundStyle(DesignTokens.Colors.indigo)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(DesignTokens.Colors.indigo.opacity(0.10))
                                    .clipShape(Capsule())
                            }
                        }
                        if !term.note.isEmpty {
                            Text(term.note)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button("采纳") {
                        Task { await appState.approveGlossaryTerm(term) }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(DesignTokens.Colors.accent)
                    .controlSize(.small)

                    Button("忽略") {
                        Task { await appState.deleteGlossaryTerm(term.id) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(10)
                .background(DesignTokens.Colors.amber.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(DesignTokens.Colors.amber.opacity(0.28), lineWidth: 1)
                )
            }
        }
    }

    private var approvedSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("已生效词库（\(approvedTerms.count)）")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                TextField("筛选词条…", text: $filterText)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(width: 180)
            }

            if approvedTerms.isEmpty {
                Text("还没有词条。你可以手动添加常用英文/人名/产品名，或对录音点「AI 完善」让它自动提炼。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 20)
                    .frame(maxWidth: .infinity)
                    .background(DesignTokens.Colors.cardBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(approvedTerms.enumerated()), id: \.element.id) { idx, term in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(term.canonical)
                                        .font(.system(size: 13, weight: .semibold))
                                    if !term.category.isEmpty {
                                        Text(term.category)
                                            .font(.system(size: 10))
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(DesignTokens.Colors.subtleSurface)
                                            .clipShape(Capsule())
                                    }
                                    Text(sourceLabel(term.source))
                                        .font(.system(size: 9.5))
                                        .foregroundStyle(DesignTokens.Colors.accent)
                                }
                                if !term.aliases.isEmpty {
                                    Text("误写/谐音：\(term.aliases.joined(separator: "、"))")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if term.hitCount > 0 {
                                Text("命中 \(term.hitCount)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Button(role: .destructive) {
                                Task { await appState.deleteGlossaryTerm(term.id) }
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption)
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        if idx < approvedTerms.count - 1 {
                            Divider().opacity(0.6)
                        }
                    }
                }
                .background(DesignTokens.Colors.cardBackground)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(DesignTokens.Colors.hairlineBorder, lineWidth: 1)
                )
            }
        }
    }

    private func sourceLabel(_ raw: String) -> String {
        switch raw {
        case "llm_learned": return "AI 学习"
        case "user_edit": return "修订学习"
        default: return "手动"
        }
    }
}
