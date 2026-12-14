import Foundation

enum SummaryMarkdownParser {
    /// Removes common inline Markdown formatting artifacts so raw syntax never leaks into UI cards.
    static func stripInlineMarkdown(_ input: String) -> String {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return "" }

        // Strip leading markdown heading hashes
        while text.hasPrefix("#") {
            text.removeFirst()
        }
        text = text.trimmingCharacters(in: .whitespaces)

        // Convert [label](url) -> label
        if let linkRegex = try? NSRegularExpression(pattern: #"\[([^\]]+)\]\(([^)]+)\)"#) {
            let range = NSRange(text.startIndex..., in: text)
            text = linkRegex.stringByReplacingMatches(in: text, range: range, withTemplate: "$1")
        }

        // Strip bold/italic/code markers
        text = text.replacingOccurrences(of: "**", with: "")
        text = text.replacingOccurrences(of: "__", with: "")
        text = text.replacingOccurrences(of: "`", with: "")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Parses fallback `summary_markdown` into `SummaryStructured` when `summary_structured` is absent.
    static func parse(_ markdown: String) -> SummaryStructured {
        let trimmed = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return SummaryStructured() }

        enum Section {
            case overview
            case keyPoints
            case todos
            case videoCards
            case highlights
            case tags
        }

        var currentSection: Section = .overview
        var overviewLines: [String] = []
        var keyPoints: [String] = []
        var todos: [SummaryTodoItem] = []
        var videoCards: [SummaryVideoCard] = []
        var highlights: [SummaryHighlightItem] = []
        var tags: [String] = []

        let lines = trimmed.components(separatedBy: .newlines)
        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line == "---" || line == "***" { continue }

            // Heading detection
            if line.hasPrefix("#") {
                let heading = stripInlineMarkdown(line).lowercased()
                if heading.contains("待办") || heading.contains("行动") || heading.contains("todo") || heading.contains("action") {
                    currentSection = .todos
                } else if heading.contains("要点") || heading.contains("观点") || heading.contains("key") || heading.contains("总结") || heading.contains("takeaway") {
                    currentSection = .keyPoints
                } else if heading.contains("视频") || heading.contains("video") || heading.contains("收录") {
                    currentSection = .videoCards
                } else if heading.contains("高光") || heading.contains("灵感") || heading.contains("highlight") {
                    currentSection = .highlights
                } else if heading.contains("标签") || heading.contains("tag") {
                    currentSection = .tags
                } else if heading.contains("概览") || heading.contains("摘要") || heading.contains("overview") || heading.contains("今日") {
                    currentSection = .overview
                }
                continue
            }

            // Todo checklist detection anywhere
            if line.hasPrefix("- [ ] ") || line.hasPrefix("* [ ] ") || line.hasPrefix("- [x] ") || line.hasPrefix("- [X] ") || line.hasPrefix("* [x] ") || line.hasPrefix("* [X] ") {
                let isDone = line.lowercased().contains("[x]")
                let body = stripInlineMarkdown(String(line.dropFirst(6)))
                if !body.isEmpty {
                    todos.append(SummaryTodoItem(text: body, done: isDone))
                }
                continue
            }

            // Hashtag line detection
            let words = line.split(separator: " ").map(String.init)
            if !words.isEmpty && words.allSatisfy({ $0.hasPrefix("#") && $0.count > 1 }) {
                for w in words where !tags.contains(w) {
                    tags.append(w)
                }
                continue
            }

            // Bullet / numbered list cleanup
            let isBullet = line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("• ")
            let cleanedLine: String = {
                if isBullet {
                    return stripInlineMarkdown(String(line.dropFirst(2)))
                }
                if let dotRange = line.range(of: #"^\d+[\.\)、]\s+"#, options: .regularExpression) {
                    return stripInlineMarkdown(String(line[dotRange.upperBound...]))
                }
                return stripInlineMarkdown(line)
            }()

            guard !cleanedLine.isEmpty else { continue }

            switch currentSection {
            case .overview:
                if isBullet {
                    keyPoints.append(cleanedLine)
                } else {
                    overviewLines.append(cleanedLine)
                }
            case .keyPoints:
                keyPoints.append(cleanedLine)
            case .todos:
                todos.append(SummaryTodoItem(text: cleanedLine, done: false))
            case .videoCards:
                videoCards.append(SummaryVideoCard(title: cleanedLine, author: "", platform: "视频", url: "", takeaway: ""))
            case .highlights:
                highlights.append(SummaryHighlightItem(time: "", note: cleanedLine, transcript: ""))
            case .tags:
                for token in cleanedLine.split(separator: " ").map(String.init) {
                    let normalized = token.hasPrefix("#") ? token : "#\(token)"
                    if !tags.contains(normalized) { tags.append(normalized) }
                }
            }
        }

        // If overview is still empty but keyPoints exists, keep clean
        let overview = overviewLines.joined(separator: "\n\n")
        return SummaryStructured(
            overview: overview,
            keyPoints: keyPoints,
            todos: todos,
            videoCards: videoCards,
            highlights: highlights,
            tags: tags
        )
    }

    static func buildMarkdown(from structured: SummaryStructured, date: String) -> String {
        var out: [String] = []
        out.append("# Echooooo 每日知识总结（\(date)）")

        if !structured.overview.isEmpty {
            out.append("\n## 今日概览\n\(structured.overview)")
        }
        if !structured.keyPoints.isEmpty {
            out.append("\n## 核心要点")
            for pt in structured.keyPoints {
                out.append("- \(pt)")
            }
        }
        if !structured.todos.isEmpty {
            out.append("\n## 待办事项")
            for todo in structured.todos {
                out.append("- [\(todo.done ? "x" : " ")] \(todo.text)")
            }
        }
        if !structured.videoCards.isEmpty {
            out.append("\n## 视频知识卡片")
            for card in structured.videoCards {
                let meta = [card.platform, card.author].filter { !$0.isEmpty }.joined(separator: " · ")
                let header = meta.isEmpty ? card.title : "\(card.title)（\(meta)）"
                out.append("- **\(header)**：\(card.takeaway)")
            }
        }
        if !structured.highlights.isEmpty {
            out.append("\n## 高光灵感")
            for hl in structured.highlights {
                let prefix = hl.time.isEmpty ? "" : "[\(hl.time)] "
                let content = hl.note.isEmpty ? hl.transcript : hl.note
                out.append("- \(prefix)\(content)")
            }
        }
        if !structured.tags.isEmpty {
            out.append("\n\(structured.tags.joined(separator: " "))")
        }
        return out.joined(separator: "\n")
    }

    /// Returns true for Whisper silence hallucinations, punctuation-only fragments, or dangling empty section headings.
    static func isNoiseText(_ raw: String) -> Bool {
        let cleaned = stripInlineMarkdown(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return true }

        if cleaned.hasSuffix(":") || cleaned.hasSuffix("：") {
            return true
        }

        let lower = cleaned.lowercased()
        let emptyMarkers = [
            "今日暂无", "暂无语音", "暂无视频", "暂无高光", "暂无内容", "暂无录音"
        ]
        if emptyMarkers.contains(where: { lower.contains($0) }) {
            return true
        }

        let strippedPunct = lower.trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines).union(.symbols))
        if strippedPunct.isEmpty {
            return true
        }

        let hallucinatedWords: Set<String> = [
            "the", "you", "thank you", "thanks", "okay", "ok", "um", "uh", "hmm", "ah", "oh",
            "a", "i", "it", "yes", "no", "bye", "嗯", "哦", "啊", "呃"
        ]
        if hallucinatedWords.contains(strippedPunct) {
            return true
        }

        if strippedPunct.count == 1 && strippedPunct.unicodeScalars.allSatisfy({ $0.isASCII }) {
            return true
        }
        return false
    }

    static func stripSilenceSavingsPhrase(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }
        let patterns = [
            #"[，,、\s]*省电跳过静音\s*[^，,。）)]*"#,
            #"[，,、\s]*省电跳过\s*[^，,。）)]*"#
        ]
        for pat in patterns {
            text = text.replacingOccurrences(of: pat, with: "", options: .regularExpression)
        }
        text = text.replacingOccurrences(of: #"[（(]\s*[）)]"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"（\s*[，,]\s*"#, with: "（", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\s*[，,]\s*）"#, with: "）", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func sanitize(_ structured: SummaryStructured) -> SummaryStructured {
        let rawOverview = stripSilenceSavingsPhrase(stripInlineMarkdown(structured.overview))
        let cleanOverview = isNoiseText(rawOverview) ? "" : rawOverview

        var cleanKeyPoints: [String] = []
        var seenPoints = Set<String>()
        for pt in structured.keyPoints {
            let cleaned = stripSilenceSavingsPhrase(stripInlineMarkdown(pt))
            guard !isNoiseText(cleaned), !seenPoints.contains(cleaned) else { continue }
            seenPoints.insert(cleaned)
            cleanKeyPoints.append(cleaned)
        }

        var cleanTodos: [SummaryTodoItem] = []
        var seenTodos = Set<String>()
        for todo in structured.todos {
            let cleaned = stripInlineMarkdown(todo.text)
            guard !isNoiseText(cleaned), !seenTodos.contains(cleaned) else { continue }
            seenTodos.insert(cleaned)
            cleanTodos.append(SummaryTodoItem(text: cleaned, done: todo.done))
        }

        let cleanVideos: [SummaryVideoCard] = structured.videoCards.compactMap { card in
            let title = stripInlineMarkdown(card.title)
            let author = stripInlineMarkdown(card.author)
            let takeaway = stripInlineMarkdown(card.takeaway)
            if title.isEmpty && takeaway.isEmpty { return nil }
            return SummaryVideoCard(
                title: title,
                author: author == "未知作者" ? "" : author,
                platform: card.platform,
                url: card.url,
                takeaway: isNoiseText(takeaway) ? "" : takeaway
            )
        }

        let cleanHighlights: [SummaryHighlightItem] = structured.highlights.compactMap { hl in
            let note = stripInlineMarkdown(hl.note)
            let transcript = stripInlineMarkdown(hl.transcript)
            if isNoiseText(note) && isNoiseText(transcript) { return nil }
            return SummaryHighlightItem(
                time: hl.time,
                note: isNoiseText(note) ? "" : note,
                transcript: isNoiseText(transcript) ? "" : transcript
            )
        }

        var cleanTags: [String] = []
        for rawTag in structured.tags {
            let normalized = rawTag.hasPrefix("#") ? rawTag : "#\(rawTag)"
            let mapped = normalized.lowercased() == "#echobean" ? "#Echooooo" : normalized
            if !mapped.isEmpty && !cleanTags.contains(mapped) {
                cleanTags.append(mapped)
            }
        }

        return SummaryStructured(
            overview: cleanOverview,
            keyPoints: cleanKeyPoints,
            todos: cleanTodos,
            videoCards: cleanVideos,
            highlights: cleanHighlights,
            tags: cleanTags
        )
    }

    /// Formats the daily summary into concise Feishu / Weekly-report ready prose.
    static func buildFeishuReport(from rawStructured: SummaryStructured, date: String, stats: DailyStats) -> String {
        let structured = sanitize(rawStructured)
        var out: [String] = []
        out.append("【工作复盘｜\(date)】")

        var statParts: [String] = []
        if stats.audioChunks > 0 {
            statParts.append("语音记录 \(stats.audioChunks) 条")
        }
        if stats.clipsCount > 0 {
            statParts.append("视频/网页资料 \(stats.clipsCount) 条")
        }
        if stats.highlightsCount > 0 {
            statParts.append("高光标记 \(stats.highlightsCount) 条")
        }
        if !statParts.isEmpty {
            out.append("统计：\(statParts.joined(separator: " · "))")
        }

        let cleanOverview = stripInlineMarkdown(structured.overview)
        if !cleanOverview.isEmpty {
            out.append("\n一、今日概览")
            out.append(cleanOverview)
        }

        if !structured.keyPoints.isEmpty {
            out.append("\n二、核心进展与结论")
            for (idx, pt) in structured.keyPoints.enumerated() {
                let clean = stripInlineMarkdown(pt)
                if !clean.isEmpty {
                    out.append("\(idx + 1). \(clean)")
                }
            }
        }

        if !structured.todos.isEmpty {
            out.append("\n三、待办跟进")
            for todo in structured.todos {
                let clean = stripInlineMarkdown(todo.text)
                if !clean.isEmpty {
                    let prefix = todo.done ? "[已完成]" : "[待办]"
                    out.append("- \(prefix) \(clean)")
                }
            }
        }

        if !structured.videoCards.isEmpty {
            out.append("\n四、参考资料沉淀")
            for card in structured.videoCards {
                let title = stripInlineMarkdown(card.title)
                let takeaway = stripInlineMarkdown(card.takeaway)
                let meta = [card.platform, card.author].filter { !$0.isEmpty }.joined(separator: " · ")
                let head = meta.isEmpty ? title : "\(title)（\(meta)）"
                if !head.isEmpty {
                    out.append(takeaway.isEmpty ? "- \(head)" : "- \(head)：\(takeaway)")
                }
            }
        }

        if !structured.highlights.isEmpty {
            out.append("\n五、关键灵感记录")
            for hl in structured.highlights {
                let prefix = hl.time.isEmpty ? "" : "[\(hl.time)] "
                let note = stripInlineMarkdown(hl.note)
                let transcript = stripInlineMarkdown(hl.transcript)
                let body = [note, transcript].filter { !$0.isEmpty }.joined(separator: "：")
                if !body.isEmpty {
                    out.append("- \(prefix)\(body)")
                }
            }
        }

        if !structured.tags.isEmpty {
            let tagsLine = structured.tags.map { $0.hasPrefix("#") ? $0 : "#\($0)" }.joined(separator: " ")
            out.append("\n标签：\(tagsLine)")
        }

        return out.joined(separator: "\n")
    }

    /// Formats long unformatted transcripts into readable paragraphs for single-item deep reading.
    static func paragraphizeTranscript(_ raw: String) -> [String] {
        let cleaned = stripInlineMarkdown(raw)
        guard !cleaned.isEmpty else { return [] }

        let explicitParagraphs = cleaned
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        if explicitParagraphs.count >= 2 {
            return explicitParagraphs
        }

        // Split long single-block transcripts into ~3-sentence paragraphs
        let single = explicitParagraphs.first ?? cleaned
        if single.count <= 180 {
            return [single]
        }

        let sentenceRegex = try? NSRegularExpression(pattern: #"[^。！？!?.\n]+[。！？!?.]?"#)
        let nsRange = NSRange(single.startIndex..., in: single)
        let matches = sentenceRegex?.matches(in: single, range: nsRange) ?? []
        let sentences = matches.compactMap { match -> String? in
            guard let r = Range(match.range, in: single) else { return nil }
            let s = String(single[r]).trimmingCharacters(in: .whitespacesAndNewlines)
            return s.isEmpty ? nil : s
        }

        if sentences.count <= 3 {
            return [single]
        }

        var paragraphs: [String] = []
        var buffer: [String] = []
        var bufferCharCount = 0
        for sentence in sentences {
            buffer.append(sentence)
            bufferCharCount += sentence.count
            if buffer.count >= 3 || bufferCharCount >= 180 {
                paragraphs.append(buffer.joined(separator: ""))
                buffer.removeAll()
                bufferCharCount = 0
            }
        }
        if !buffer.isEmpty {
            paragraphs.append(buffer.joined(separator: ""))
        }
        return paragraphs
    }

    /// Extracts candidate action/todo sentences from a segment's transcript for quick follow-up.
    static func extractActionSentences(from raw: String) -> [String] {
        let cleaned = stripInlineMarkdown(raw)
        guard !cleaned.isEmpty else { return [] }

        let normalized = cleaned.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.components(separatedBy: .newlines)

        var candidates: [String] = []
        let sentenceSplitter = try? NSRegularExpression(pattern: #"[^。！？!?\n]+[。！？!?]?"#)

        for line in lines {
            let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { continue }
            let nsRange = NSRange(t.startIndex..., in: t)
            let matches = sentenceSplitter?.matches(in: t, range: nsRange) ?? []
            for m in matches {
                guard let r = Range(m.range, in: t) else { continue }
                let s = String(t[r]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty { candidates.append(s) }
            }
        }

        let actionKeywords = [
            "需要", "记得", "待办", "安排", "确认", "跟进", "联系", "发给",
            "整理", "同步", "修改", "修复", "上线", "测试", "准备", "补充",
            "核对", "提交", "推进", "明天", "下周", "尽快", "todo", "action", "follow up"
        ]

        var results: [String] = []
        var seen = Set<String>()
        for sentence in candidates {
            let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 4, trimmed.count <= 140 else { continue }
            let lower = trimmed.lowercased()
            let isExplicitTask = lower.hasPrefix("[ ]") || lower.hasPrefix("- [ ]")
            let matchesKeyword = actionKeywords.contains { lower.contains($0) }
            if (isExplicitTask || matchesKeyword) && !seen.contains(trimmed) {
                seen.insert(trimmed)
                results.append(trimmed)
            }
            if results.count >= 8 { break }
        }
        return results
    }
}
