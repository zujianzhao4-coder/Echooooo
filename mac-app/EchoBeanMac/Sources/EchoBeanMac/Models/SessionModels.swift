import Foundation

struct PolishDiffTerm: Codable, Equatable, Identifiable {
    let canonical: String
    let alias: String
    let category: String?
    let reason: String?

    var id: String { "\(canonical.lowercased())|\(alias.lowercased())" }

    init(canonical: String, alias: String, category: String? = nil, reason: String? = nil) {
        self.canonical = canonical
        self.alias = alias
        self.category = category
        self.reason = reason
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        canonical = try c.decodeIfPresent(String.self, forKey: .canonical) ?? ""
        alias = try c.decodeIfPresent(String.self, forKey: .alias) ?? ""
        category = try c.decodeIfPresent(String.self, forKey: .category)
        reason = try c.decodeIfPresent(String.self, forKey: .reason)
    }
}

struct SessionChapter: Codable, Equatable, Identifiable {
    let title: String
    let startTaskId: String
    let endTaskId: String
    let startTime: String
    let endTime: String
    let sliceCount: Int
    let bullets: [String]

    var id: String { "\(startTaskId)_\(endTaskId)_\(startTime)_\(title)" }

    enum CodingKeys: String, CodingKey {
        case title, bullets
        case startTaskId = "start_task_id"
        case endTaskId = "end_task_id"
        case startTime = "start_time"
        case endTime = "end_time"
        case sliceCount = "slice_count"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        startTaskId = try c.decodeIfPresent(String.self, forKey: .startTaskId) ?? ""
        endTaskId = try c.decodeIfPresent(String.self, forKey: .endTaskId) ?? ""
        startTime = try c.decodeIfPresent(String.self, forKey: .startTime) ?? ""
        endTime = try c.decodeIfPresent(String.self, forKey: .endTime) ?? ""
        sliceCount = try c.decodeIfPresent(Int.self, forKey: .sliceCount) ?? 1
        bullets = try c.decodeIfPresent([String].self, forKey: .bullets) ?? []
    }
}

struct SessionTodo: Codable, Equatable, Identifiable {
    let text: String
    var done: Bool

    var id: String { text }

    init(text: String, done: Bool = false) {
        self.text = text
        self.done = done
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        done = try c.decodeIfPresent(Bool.self, forKey: .done) ?? false
    }
}

struct SessionRecord: Codable, Equatable, Identifiable {
    let sessionId: String
    var title: String
    var summary: String
    var chapters: [SessionChapter]
    var topics: [String]
    var todos: [SessionTodo]
    var todoStates: [String: Bool]
    var usedLLM: Bool
    var llmBackend: String
    var dateStr: String
    var updatedAt: String

    var id: String { sessionId }

    enum CodingKeys: String, CodingKey {
        case title, summary, chapters, topics, todos
        case sessionId = "session_id"
        case todoStates = "todo_states"
        case usedLLM = "used_llm"
        case llmBackend = "llm_backend"
        case dateStr = "date_str"
        case updatedAt = "updated_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId) ?? ""
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        chapters = try c.decodeIfPresent([SessionChapter].self, forKey: .chapters) ?? []
        topics = try c.decodeIfPresent([String].self, forKey: .topics) ?? []
        todos = try c.decodeIfPresent([SessionTodo].self, forKey: .todos) ?? []
        todoStates = try c.decodeIfPresent([String: Bool].self, forKey: .todoStates) ?? [:]
        usedLLM = try c.decodeIfPresent(Bool.self, forKey: .usedLLM) ?? false
        llmBackend = try c.decodeIfPresent(String.self, forKey: .llmBackend) ?? ""
        dateStr = try c.decodeIfPresent(String.self, forKey: .dateStr) ?? ""
        updatedAt = try c.decodeIfPresent(String.self, forKey: .updatedAt) ?? ""
    }
}

struct SessionGroup: Identifiable, Equatable {
    let id: String
    let isVirtual: Bool
    let tasks: [TaskItem]
    let record: SessionRecord?

    var startTime: String { tasks.first?.displayLocalTime ?? "--:--" }
    var endTime: String { tasks.last?.displayLocalTime ?? "--:--" }

    var timeRangeLabel: String {
        startTime == endTime ? startTime : "\(startTime)–\(endTime)"
    }

    var totalDurationSec: Double {
        tasks.reduce(0) { $0 + max(0, $1.durationSec ?? 0) }
    }

    var savedSilenceSec: Double {
        tasks.reduce(0) { $0 + max(0, $1.savedSilenceSec ?? 0) }
    }

    var formattedDuration: String {
        Self.formatDuration(totalDurationSec)
    }

    var highlightCount: Int {
        tasks.filter { $0.isHighlight || ($0.highlighted ?? false) }.count
    }

    var polishedCount: Int {
        tasks.filter { $0.hasPolishedTranscript }.count
    }

    var hasActiveProcessing: Bool {
        tasks.contains { $0.isProcessingActive }
    }

    var errorCount: Int {
        tasks.filter { $0.isError }.count
    }

    var retryableErrorTasks: [TaskItem] {
        tasks.filter { $0.isError && ($0.hasAudio || $0.kind == "clip") }
    }

    var primaryDeviceLabel: String? {
        tasks.first(where: { $0.displayDeviceType != nil })?.displayDeviceType
    }

    var displayTitle: String {
        if let t = record?.title.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
            return t
        }
        if let lbl = tasks.first?.displaySessionLabel, !lbl.isEmpty {
            return lbl
        }
        return "\(timeRangeLabel) 会议录音"
    }

    var displaySummary: String {
        if let s = record?.summary.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
            return s
        }
        for t in tasks {
            let txt = t.effectiveTranscript(preferPolished: true).trimmingCharacters(in: .whitespacesAndNewlines)
            if !txt.isEmpty {
                let compact = txt.replacingOccurrences(of: "\n", with: " ")
                return compact.count > 100 ? String(compact.prefix(100)) + "…" : compact
            }
        }
        return "共 \(tasks.count) 个切片，等待转写完成。"
    }

    var displayTopics: [String] {
        record?.topics ?? []
    }

    var sortDateKey: String {
        tasks.last?.createdAt ?? tasks.first?.createdAt ?? ""
    }

    var dateStr: String {
        if let d = record?.dateStr, !d.isEmpty { return d }
        if let raw = tasks.first?.createdAt, raw.count >= 10 {
            return String(raw.prefix(10))
        }
        return ""
    }

    static func formatDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return "\(h)h \(m)m"
        }
        if m > 0 {
            return "\(m)m \(String(format: "%02d", s))s"
        }
        return "\(s)s"
    }
}

enum TimelineEntry: Identifiable, Equatable {
    case session(SessionGroup)
    case single(TaskItem)

    var id: String {
        switch self {
        case .session(let g): return "sess:\(g.id)"
        case .single(let t): return "task:\(t.id)"
        }
    }

    var sortKey: String {
        switch self {
        case .session(let g): return g.sortDateKey
        case .single(let t): return t.createdAt ?? ""
        }
    }
}

// MARK: - Search & Glossary Models

struct GroupedSearchMatch: Codable, Equatable, Identifiable {
    let taskId: String
    let localHhmm: String
    let dateStr: String
    let snippet: String
    let matchedTerm: String
    let viaAlias: String?
    let sourceField: String
    let isBoundary: Bool
    let seq: Int?
    let positionRatio: Double

    var id: String { "\(taskId)_\(sourceField)_\(matchedTerm)_\(seq ?? -1)_\(snippet.prefix(24))" }

    init(
        taskId: String,
        localHhmm: String,
        dateStr: String,
        snippet: String,
        matchedTerm: String,
        viaAlias: String? = nil,
        sourceField: String = "raw",
        isBoundary: Bool = false,
        seq: Int? = nil,
        positionRatio: Double = 0
    ) {
        self.taskId = taskId
        self.localHhmm = localHhmm
        self.dateStr = dateStr
        self.snippet = snippet
        self.matchedTerm = matchedTerm
        self.viaAlias = viaAlias
        self.sourceField = sourceField
        self.isBoundary = isBoundary
        self.seq = seq
        self.positionRatio = positionRatio
    }

    enum CodingKeys: String, CodingKey {
        case snippet, seq
        case taskId = "task_id"
        case localHhmm = "local_hhmm"
        case dateStr = "date_str"
        case matchedTerm = "matched_term"
        case viaAlias = "via_alias"
        case sourceField = "source_field"
        case isBoundary = "is_boundary"
        case positionRatio = "position_ratio"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        taskId = try c.decodeIfPresent(String.self, forKey: .taskId) ?? ""
        localHhmm = try c.decodeIfPresent(String.self, forKey: .localHhmm) ?? "--:--"
        dateStr = try c.decodeIfPresent(String.self, forKey: .dateStr) ?? ""
        snippet = try c.decodeIfPresent(String.self, forKey: .snippet) ?? ""
        matchedTerm = try c.decodeIfPresent(String.self, forKey: .matchedTerm) ?? ""
        viaAlias = try c.decodeIfPresent(String.self, forKey: .viaAlias)
        sourceField = try c.decodeIfPresent(String.self, forKey: .sourceField) ?? "raw"
        isBoundary = try c.decodeIfPresent(Bool.self, forKey: .isBoundary) ?? false
        seq = try c.decodeIfPresent(Int.self, forKey: .seq)
        positionRatio = try c.decodeIfPresent(Double.self, forKey: .positionRatio) ?? 0
    }
}

struct GroupedSearchGroup: Codable, Equatable, Identifiable {
    let sessionId: String
    let isSingle: Bool
    let title: String
    let dateStr: String
    let startTime: String
    let endTime: String
    let sliceCount: Int
    let hitCount: Int
    let matches: [GroupedSearchMatch]

    var id: String { sessionId }

    enum CodingKeys: String, CodingKey {
        case title, matches
        case sessionId = "session_id"
        case isSingle = "is_single"
        case dateStr = "date_str"
        case startTime = "start_time"
        case endTime = "end_time"
        case sliceCount = "slice_count"
        case hitCount = "hit_count"
    }
}

struct ExpandedQueryTerm: Codable, Equatable, Identifiable {
    let term: String
    let viaAlias: String

    var id: String { "\(term)|\(viaAlias)" }

    enum CodingKeys: String, CodingKey {
        case term
        case viaAlias = "via_alias"
    }
}

struct GroupedSearchResponse: Codable, Equatable {
    let query: String
    let scope: String
    let totalHits: Int
    let expandedTerms: [ExpandedQueryTerm]
    let groups: [GroupedSearchGroup]

    enum CodingKeys: String, CodingKey {
        case query, scope, groups
        case totalHits = "total_hits"
        case expandedTerms = "expanded_terms"
    }
}

struct GlossaryTerm: Codable, Equatable, Identifiable {
    let id: String
    let canonical: String
    let aliases: [String]
    let category: String
    let note: String
    let source: String
    let approved: Bool
    let hitCount: Int
    let createdAt: String
    let updatedAt: String

    enum CodingKeys: String, CodingKey {
        case id, canonical, aliases, category, note, source, approved
        case hitCount = "hit_count"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }
}

struct GlossaryListResponse: Codable, Equatable {
    let ok: Bool
    let terms: [GlossaryTerm]
    let approvedCount: Int
    let pendingCount: Int

    enum CodingKeys: String, CodingKey {
        case ok, terms
        case approvedCount = "approved_count"
        case pendingCount = "pending_count"
    }
}

struct GlossaryTermResponse: Codable, Equatable {
    let ok: Bool
    let term: GlossaryTerm
}

struct SessionResponseEnvelope: Codable, Equatable {
    let ok: Bool
    let session: SessionRecord?
    let cached: Bool?
    let learnedTerms: [PolishDiffTerm]?
    let savedGlossaryTerms: [GlossaryTerm]?

    enum CodingKeys: String, CodingKey {
        case ok, session, cached
        case learnedTerms = "learned_terms"
        case savedGlossaryTerms = "saved_glossary_terms"
    }
}

struct SessionsListResponse: Codable, Equatable {
    let ok: Bool
    let sessions: [SessionRecord]
}

struct SegmentPolishResponse: Codable, Equatable {
    let ok: Bool
    let task: TaskItem
    let usedLLM: Bool
    let model: String
    let learnedTerms: [PolishDiffTerm]
    let savedGlossaryTerms: [GlossaryTerm]?

    enum CodingKeys: String, CodingKey {
        case ok, task, model
        case usedLLM = "used_llm"
        case learnedTerms = "learned_terms"
        case savedGlossaryTerms = "saved_glossary_terms"
    }
}

struct SessionPolishResponse: Codable, Equatable {
    let ok: Bool
    let sessionId: String
    let totalCount: Int
    let polishedCount: Int
    let skippedCount: Int
    let usedLLM: Bool
    let model: String
    let learnedTerms: [PolishDiffTerm]
    let savedGlossaryTerms: [GlossaryTerm]?
    let tasks: [TaskItem]

    enum CodingKeys: String, CodingKey {
        case ok, model, tasks
        case sessionId = "session_id"
        case totalCount = "total_count"
        case polishedCount = "polished_count"
        case skippedCount = "skipped_count"
        case usedLLM = "used_llm"
        case learnedTerms = "learned_terms"
        case savedGlossaryTerms = "saved_glossary_terms"
    }
}

struct SessionSplitResponse: Codable, Equatable {
    let ok: Bool
    let firstSessionId: String
    let secondSessionId: String
    let firstCount: Int
    let secondCount: Int

    enum CodingKeys: String, CodingKey {
        case ok
        case firstSessionId = "first_session_id"
        case secondSessionId = "second_session_id"
        case firstCount = "first_count"
        case secondCount = "second_count"
    }
}

struct SessionMergeResponse: Codable, Equatable {
    let ok: Bool
    let sessionId: String
    let mergedCount: Int

    enum CodingKeys: String, CodingKey {
        case ok
        case sessionId = "session_id"
        case mergedCount = "merged_count"
    }
}

struct TranscriptPatchResponse: Codable, Equatable {
    let ok: Bool
    let task: TaskItem
    let learnedTerm: GlossaryTerm?

    enum CodingKeys: String, CodingKey {
        case ok, task
        case learnedTerm = "learned_term"
    }
}

// MARK: - TaskItem helpers

extension TaskItem {
    var hasPolishedTranscript: Bool {
        !(polishedTranscript?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    func effectiveTranscript(preferPolished: Bool) -> String {
        if preferPolished,
           let pol = polishedTranscript?.trimmingCharacters(in: .whitespacesAndNewlines),
           !pol.isEmpty {
            return pol
        }
        return transcript ?? ""
    }

    var cleanSessionId: String? {
        guard let raw = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        return raw
    }
}

// MARK: - Client-side Session Grouper (mirrors backend/session_service.py)

enum SessionGrouper {
    private static let isoWithFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoBasic: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func parseDate(_ raw: String?) -> Date? {
        guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return isoWithFrac.date(from: s) ?? isoBasic.date(from: s)
    }

    private static func sortChronologically(_ a: TaskItem, _ b: TaskItem) -> Bool {
        // Total ordering matching backend/session_service.py::_task_sort_key:
        // (hasSeqRank, seq, createdAt, id) — guarantees strict weak ordering.
        let aHasSeq = a.seq != nil
        let bHasSeq = b.seq != nil
        if aHasSeq != bHasSeq {
            return aHasSeq
        }
        if let sa = a.seq, let sb = b.seq, sa != sb {
            return sa < sb
        }
        let ca = a.createdAt ?? ""
        let cb = b.createdAt ?? ""
        if ca != cb { return ca < cb }
        return a.id < b.id
    }

    private static func sortSessionlessChronologically(_ a: TaskItem, _ b: TaskItem) -> Bool {
        let ca = a.createdAt ?? ""
        let cb = b.createdAt ?? ""
        if ca != cb { return ca < cb }
        return a.id < b.id
    }

    static func formatDuration(_ seconds: Double) -> String {
        SessionGroup.formatDuration(seconds)
    }

    static func silenceGapSeconds(between prev: TaskItem, and next: TaskItem) -> Double {
        guard let d1 = parseDate(prev.createdAt), let d2 = parseDate(next.createdAt) else { return 0 }
        let prevEnd = d1.addingTimeInterval(max(0, prev.durationSec ?? 0))
        return max(0, d2.timeIntervalSince(prevEnd))
    }

    static func buildEntries(
        from tasks: [TaskItem],
        recordsById: [String: SessionRecord],
        gapMinutes: Int = 15,
        collapsed: Bool = true
    ) -> [TimelineEntry] {
        guard collapsed else {
            return tasks.map { .single($0) }
        }

        let gapSec = Double(max(2, min(180, gapMinutes)) * 60)
        var explicitBuckets: [String: [TaskItem]] = [:]
        var sessionlessAudio: [TaskItem] = []
        var entries: [TimelineEntry] = []

        for task in tasks {
            if task.kind != "audio" {
                entries.append(.single(task))
                continue
            }
            if let sid = task.cleanSessionId {
                explicitBuckets[sid, default: []].append(task)
            } else {
                sessionlessAudio.append(task)
            }
        }

        for (sid, bucket) in explicitBuckets {
            let ordered = bucket.sorted(by: sortChronologically)
            if ordered.count == 1, let only = ordered.first, recordsById[sid] == nil {
                entries.append(.single(only))
            } else {
                entries.append(.session(SessionGroup(
                    id: sid,
                    isVirtual: false,
                    tasks: ordered,
                    record: recordsById[sid]
                )))
            }
        }

        let sortedLoose = sessionlessAudio.sorted(by: sortSessionlessChronologically)
        var clusters: [[TaskItem]] = []
        var latestClusterIndexByDev: [String: Int] = [:]
        for task in sortedLoose {
            let devKey = (task.deviceType ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let clusterIdx = latestClusterIndexByDev[devKey],
               let prev = clusters[clusterIdx].last,
               let d1 = parseDate(prev.createdAt),
               let d2 = parseDate(task.createdAt) {
                let prevEnd = d1.addingTimeInterval(max(0, prev.durationSec ?? 0))
                let gap = d2.timeIntervalSince(prevEnd)
                if gap >= -60 && gap <= gapSec {
                    clusters[clusterIdx].append(task)
                    continue
                }
            }
            clusters.append([task])
            latestClusterIndexByDev[devKey] = clusters.count - 1
        }

        for cluster in clusters {
            guard let first = cluster.first else { continue }
            if cluster.count == 1 {
                entries.append(.single(first))
            } else {
                let dayPrefix = (first.createdAt?.prefix(10)).map(String.init) ?? "day"
                let idSuffix = first.id.hasPrefix("audio_") ? String(first.id.dropFirst(6)) : first.id
                let vid = "auto_\(dayPrefix)_\(String(idSuffix.prefix(12)))"
                entries.append(.session(SessionGroup(
                    id: vid,
                    isVirtual: true,
                    tasks: cluster,
                    record: recordsById[vid]
                )))
            }
        }

        entries.sort { $0.sortKey > $1.sortKey }
        return entries
    }
}
