import Foundation

// MARK: - Proactive Service Airbag (Metadata-Only, Zero Chat Body Reading)

/// Calm, metadata-only proactive alert surfaced by Agent 灵动岛 when a full-auto
/// Agent appears stuck in a failure loop or when two Agents concurrently write to
/// the same Git repository.
public struct ProactiveAlert: Equatable, Identifiable, Sendable {
    public enum Kind: Equatable, Sendable {
        case loopSpin(agent: AgentKind, taskID: UUID, failureCount: Int, windowMinutes: Int)
        case repoCollision(repoName: String, agents: [AgentKind], taskIDs: [UUID])
    }

    public let id: String
    public let kind: Kind
    public let primaryAgent: AgentKind
    public let involvedTaskIDs: [UUID]
    /// Short pill shown on the medium notch wing.
    public let notchLabel: String
    /// Plain-Chinese headline shown inside the Hover panel.
    public let headline: String
    /// Concise metadata evidence (never chat prompts, replies, or file contents).
    public let detail: String
    /// Monotonic watermark used so dismissing an alert silences it until severity grows.
    public let severityWatermark: Int

    public init(
        id: String,
        kind: Kind,
        primaryAgent: AgentKind,
        involvedTaskIDs: [UUID],
        notchLabel: String,
        headline: String,
        detail: String,
        severityWatermark: Int
    ) {
        self.id = id
        self.kind = kind
        self.primaryAgent = primaryAgent
        self.involvedTaskIDs = involvedTaskIDs
        self.notchLabel = notchLabel
        self.headline = headline
        self.detail = detail
        self.severityWatermark = severityWatermark
    }
}

/// Detects repeated failure loops purely from classified `ToolStep` metadata.
public enum LoopSpinDetector {
    public static let defaultWindowSeconds: TimeInterval = 10 * 60
    public static let minimumFailedSteps = 4

    public static func detect(
        tasks: [AgentTask],
        now: Date = Date(),
        windowSeconds: TimeInterval = defaultWindowSeconds
    ) -> [ProactiveAlert] {
        var alerts: [ProactiveAlert] = []
        let cutoff = now.addingTimeInterval(-windowSeconds)
        let windowMinutes = max(1, Int((windowSeconds / 60).rounded()))

        for task in tasks where task.source.isLive && task.status == .running {
            let recentReturned = task.returnedToolSteps.filter { $0.updatedAt >= cutoff }
            let failedSteps = recentReturned.filter { $0.state == .failed }
            guard failedSteps.count >= minimumFailedSteps else { continue }

            let agent = task.profile.kind
            let failCount = failedSteps.count
            let recentCount = recentReturned.count
            alerts.append(
                ProactiveAlert(
                    id: "loop:\(task.id.uuidString)",
                    kind: .loopSpin(agent: agent, taskID: task.id, failureCount: failCount, windowMinutes: windowMinutes),
                    primaryAgent: agent,
                    involvedTaskIDs: [task.id],
                    notchLabel: LF("反复失败 %lld 次", failCount),
                    headline: LF("%@ 疑似空转卡死", L(agent.displayName)),
                    detail: LF("近 %lld 分钟 %lld 步中连续失败 %lld 次，建议看一眼止损", windowMinutes, recentCount, failCount),
                    severityWatermark: failCount
                )
            )
        }
        return alerts.sorted { $0.severityWatermark > $1.severityWatermark }
    }
}

/// Active running Agent workspace snapshot (kept strictly in memory; never persisted).
public struct ActiveAgentWorkspace: Equatable, Sendable {
    public let taskID: UUID
    public let agent: AgentKind
    public let gitRoot: String

    public init(taskID: UUID, agent: AgentKind, gitRoot: String) {
        self.taskID = taskID
        self.agent = agent
        self.gitRoot = gitRoot
    }
}

/// Detects when two or more distinct Agents are concurrently active inside the same
/// Git repository so full-auto sessions do not silently overwrite each other.
public enum RepoCollisionDetector {
    public static func detect(workspaces: [ActiveAgentWorkspace]) -> [ProactiveAlert] {
        let grouped = Dictionary(grouping: workspaces) { canonicalize($0.gitRoot) }
        var alerts: [ProactiveAlert] = []
        for (root, entries) in grouped where !root.isEmpty {
            var distinctAgents: [AgentKind] = []
            for entry in entries where !distinctAgents.contains(entry.agent) {
                distinctAgents.append(entry.agent)
            }
            guard distinctAgents.count >= 2 else { continue }
            let sortedAgents = distinctAgents.sorted { $0.displayName < $1.displayName }
            let repoName = URL(fileURLWithPath: root).lastPathComponent
            let agentNames = sortedAgents.map { L($0.displayName) }.joined(separator: "、")
            let taskIDs = entries.map(\.taskID)
            let stableID = "collision:\(IdentityDigest.digest(namespace: "repo-collision-v1", components: [root]))"
            alerts.append(
                ProactiveAlert(
                    id: stableID,
                    kind: .repoCollision(repoName: repoName, agents: sortedAgents, taskIDs: taskIDs),
                    primaryAgent: sortedAgents[0],
                    involvedTaskIDs: taskIDs,
                    notchLabel: L("同仓库写入冲突"),
                    headline: LF("%@ 正在同时改动同一仓库", agentNames),
                    detail: LF("检测到多 Agent 并行操作 %@，全放开模式下注意避免覆盖未提交改动", repoName),
                    severityWatermark: sortedAgents.count
                )
            )
        }
        return alerts.sorted { $0.id < $1.id }
    }

    private static func canonicalize(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return URL(fileURLWithPath: trimmed).standardizedFileURL.path
    }
}

/// Walks upward from a working directory to find the nearest `.git` repository root.
public enum GitRootResolver {
    public static func resolve(from directoryPath: String, maxDepth: Int = 12) -> String? {
        let trimmed = directoryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "/" else { return nil }
        let fm = FileManager.default
        var current = URL(fileURLWithPath: trimmed).standardizedFileURL
        for _ in 0..<maxDepth {
            let dotGit = current.appendingPathComponent(".git")
            if fm.fileExists(atPath: dotGit.path) {
                return current.path
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path || parent.path == "/" { break }
            current = parent
        }
        return nil
    }
}

// MARK: - Sanitized Local Usage Diagnostics (Input & Fallback for On-Device AI)

public struct UsageDiagnosisInsight: Codable, Equatable, Identifiable, Sendable {
    public enum Tone: String, Codable, Sendable {
        case attention
        case info
        case success
    }

    public let id: String
    public let tag: String
    public let tone: Tone
    /// Optional model canonicalID or agent rawValue to highlight in the Usage Dashboard.
    public let focusKey: String?
    public let body: String

    public init(id: String, tag: String, tone: Tone, focusKey: String? = nil, body: String) {
        self.id = id
        self.tag = tag
        self.tone = tone
        self.focusKey = focusKey
        self.body = body
    }
}

public struct UsageDiagnosisReport: Equatable, Sendable {
    public enum Engine: String, Equatable, Sendable {
        case appleFoundationModels = "Apple 端侧模型"
        case localAnalytics = "本机规则分析"
    }

    public let engine: Engine
    public let generatedAt: Date
    public let rangeLabel: String
    public let insights: [UsageDiagnosisInsight]

    public init(engine: Engine, generatedAt: Date = Date(), rangeLabel: String, insights: [UsageDiagnosisInsight]) {
        self.engine = engine
        self.generatedAt = generatedAt
        self.rangeLabel = rangeLabel
        self.insights = insights
    }
}

/// Builds a strictly sanitized numeric summary JSON (zero prompts, titles, or paths)
/// and deterministic fallback insights for the native Usage Dashboard.
public enum LocalUsageDiagnosticsEngine {
    public struct SanitizedMetricsSummary: Codable, Equatable, Sendable {
        public struct EntityStat: Codable, Equatable, Sendable {
            public let key: String
            public let name: String
            public let totalTokens: Int64
            public let freshTokens: Int64
            public let cacheReadTokens: Int64
            public let cacheHitPercent: Int
            public let requests: Int
            public let workSeconds: Int
        }

        public let rangeLabel: String
        public let dayCount: Int
        public let totalTokens: Int64
        public let freshTokens: Int64
        public let cacheReadTokens: Int64
        public let cacheHitPercent: Int
        public let unionWorkSeconds: Int
        public let sumAgentWorkSeconds: Int
        public let parallelLeverage: Double
        public let totalTurns: Int
        public let peakHour: Int?
        public let topEntities: [EntityStat]
    }

    public static func buildSummary(
        records: [DailyUsageRecord],
        rangeLabel: String,
        byAgent: Bool
    ) -> SanitizedMetricsSummary {
        var totalCounts = TokenCounts.zero
        var unionSeconds = 0
        var sumAgentSeconds = 0
        var totalTurns = 0
        var hourTokens: [Int: Int64] = [:]

        struct Acc {
            let key: String
            let name: String
            var counts: TokenCounts = .zero
            var requests: Int = 0
            var workSeconds: Int = 0
        }
        var entities: [String: Acc] = [:]

        for day in records {
            totalCounts += day.tokens.counts
            unionSeconds += day.workDuration.totalSeconds
            sumAgentSeconds += day.workDuration.byAgent.values.reduce(0, +)
            totalTurns += day.turns.total
            for h in day.tokens.byHour where h.tokens > 0 {
                hourTokens[h.hour, default: 0] += h.tokens
            }
            for item in day.tokens.byModel {
                let desc = ModelDisplayCatalog.describe(item.model)
                let key = byAgent ? item.attribution : desc.canonicalID
                let name = byAgent
                    ? (UsageAttribution(rawValue: item.attribution)?.displayName ?? item.attribution)
                    : desc.displayName
                var acc = entities[key] ?? Acc(key: key, name: name)
                acc.counts += item.counts
                acc.requests += item.requests
                entities[key] = acc
            }
            if byAgent {
                for (agentKey, secs) in day.workDuration.byAgent where secs > 0 {
                    let name = UsageAttribution(rawValue: agentKey)?.displayName ?? agentKey
                    var acc = entities[agentKey] ?? Acc(key: agentKey, name: name)
                    acc.workSeconds += secs
                    entities[agentKey] = acc
                }
            }
        }

        let cacheDenom = totalCounts.input + totalCounts.cacheRead + totalCounts.cacheWrite
        let overallHit = cacheDenom > 0 ? Int(((Double(totalCounts.cacheRead) / Double(cacheDenom)) * 100.0).rounded()) : 0
        let leverage = unionSeconds > 0 ? max(1.0, Double(sumAgentSeconds) / Double(unionSeconds)) : 1.0
        let peakHour = hourTokens.max { $0.value < $1.value }?.key

        let topEntities = entities.values
            .sorted { $0.counts.total == $1.counts.total ? $0.workSeconds > $1.workSeconds : $0.counts.total > $1.counts.total }
            .prefix(6)
            .map { acc -> SanitizedMetricsSummary.EntityStat in
                let d = acc.counts.input + acc.counts.cacheRead + acc.counts.cacheWrite
                let hit = d > 0 ? Int(((Double(acc.counts.cacheRead) / Double(d)) * 100.0).rounded()) : 0
                return SanitizedMetricsSummary.EntityStat(
                    key: acc.key,
                    name: acc.name,
                    totalTokens: acc.counts.total,
                    freshTokens: acc.counts.freshTotal,
                    cacheReadTokens: acc.counts.cacheRead,
                    cacheHitPercent: hit,
                    requests: acc.requests,
                    workSeconds: acc.workSeconds
                )
            }

        return SanitizedMetricsSummary(
            rangeLabel: rangeLabel,
            dayCount: records.count,
            totalTokens: totalCounts.total,
            freshTokens: totalCounts.freshTotal,
            cacheReadTokens: totalCounts.cacheRead,
            cacheHitPercent: overallHit,
            unionWorkSeconds: unionSeconds,
            sumAgentWorkSeconds: sumAgentSeconds,
            parallelLeverage: (leverage * 10).rounded() / 10,
            totalTurns: totalTurns,
            peakHour: peakHour,
            topEntities: topEntities
        )
    }

    public static func encodeSummaryJSON(_ summary: SanitizedMetricsSummary) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(summary),
              let str = String(data: data, encoding: .utf8) else { return "{}" }
        return str
    }

    /// Deterministic offline insights (always grounded strictly in real metrics;
    /// zero approval-wait assumptions so it fits full-auto multi-Agent workflows).
    public static func generateDeterministicInsights(from summary: SanitizedMetricsSummary) -> [UsageDiagnosisInsight] {
        var list: [UsageDiagnosisInsight] = []

        // 1. Cache hit health & context reuse
        if summary.totalTokens > 0 {
            let lowestCache = summary.topEntities
                .filter { $0.totalTokens >= max(50_000, summary.totalTokens / 10) }
                .min { $0.cacheHitPercent < $1.cacheHitPercent }

            if let low = lowestCache, low.cacheHitPercent < 65 {
                list.append(UsageDiagnosisInsight(
                    id: "cache-low",
                    tag: L("缓存偏低"),
                    tone: .attention,
                    focusKey: low.key,
                    body: LF("%@ 缓存命中仅 %lld%%，短任务频繁重开会话会导致反复喂背景，建议同主题复用会话。", low.name, low.cacheHitPercent)
                ))
            } else {
                let top = summary.topEntities.first
                list.append(UsageDiagnosisInsight(
                    id: "cache-healthy",
                    tag: L("缓存健康"),
                    tone: .success,
                    focusKey: top?.key,
                    body: LF("整体缓存命中率 %lld%%（缓存读 %@），上下文复用稳定，重复输入开销可控。", summary.cacheHitPercent, TokenFormatter.compact(summary.cacheReadTokens))
                ))
            }
        }

        // 2. Parallel leverage & peak work rhythm
        if summary.unionWorkSeconds > 0 {
            let peakText = summary.peakHour.map { String(format: "%02d:00–%02d:00", $0, ($0 + 1) % 24) } ?? L("全天分散")
            if summary.parallelLeverage >= 1.25 {
                list.append(UsageDiagnosisInsight(
                    id: "parallel-leverage",
                    tag: LF("并行 %.1f×", summary.parallelLeverage),
                    tone: .info,
                    focusKey: nil,
                    body: LF("多 Agent 累计产出 %@，实际仅占你 %@；消耗高峰集中在 %@。",
                             TokenFormatter.durationLabel(seconds: summary.sumAgentWorkSeconds),
                             TokenFormatter.durationLabel(seconds: summary.unionWorkSeconds),
                             peakText)
                ))
            } else {
                list.append(UsageDiagnosisInsight(
                    id: "work-rhythm",
                    tag: L("单线推进"),
                    tone: .info,
                    focusKey: nil,
                    body: LF("区间累计 AI 工作 %@（%lld 轮），高峰在 %@；可把调研与改代码拆给两个 Agent 并行。",
                             TokenFormatter.durationLabel(seconds: summary.unionWorkSeconds),
                             summary.totalTurns,
                             peakText)
                ))
            }
        }

        // 3. Model / Agent cost concentration & efficiency
        if let leader = summary.topEntities.first, summary.totalTokens > 0 {
            let share = Int(((Double(leader.totalTokens) / Double(summary.totalTokens)) * 100.0).rounded())
            let avgPerReq = leader.requests > 0 ? leader.totalTokens / Int64(leader.requests) : 0
            if share >= 75 && summary.topEntities.count >= 1 {
                list.append(UsageDiagnosisInsight(
                    id: "model-concentration",
                    tag: L("主力集中"),
                    tone: .attention,
                    focusKey: leader.key,
                    body: LF("%@ 占总量 %lld%%（均次 %@）；轻量查询或收尾任务可分流给更轻的模型档位。",
                             leader.name, share, TokenFormatter.compact(avgPerReq))
                ))
            } else {
                list.append(UsageDiagnosisInsight(
                    id: "model-balance",
                    tag: L("分工均衡"),
                    tone: .success,
                    focusKey: leader.key,
                    body: LF("主力 %@ 占 %lld%%（%lld 次调用，均次 %@），多模型搭配比例较健康。",
                             leader.name, share, leader.requests, TokenFormatter.compact(avgPerReq))
                ))
            }
        }

        if list.isEmpty {
            list.append(UsageDiagnosisInsight(
                id: "empty-hint",
                tag: L("暂无足够数据"),
                tone: .info,
                focusKey: nil,
                body: L("该时间区间内还没有足够的本地记录，运行几轮任务后再试。")
            ))
        }
        return Array(list.prefix(3))
    }
}
