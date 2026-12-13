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
        out.append("# 录音豆每日知识总结（\(date)）")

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
}
