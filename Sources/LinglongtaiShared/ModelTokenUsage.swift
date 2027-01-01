import Foundation

/// Disjoint token counters per API response or aggregated bucket.
/// Every source is normalized so `total == input + output + cacheRead + cacheWrite`.
public struct TokenCounts: Codable, Equatable, Hashable, Sendable {
    public var input: Int64
    public var output: Int64
    public var cacheRead: Int64
    public var cacheWrite: Int64

    public init(input: Int64 = 0, output: Int64 = 0, cacheRead: Int64 = 0, cacheWrite: Int64 = 0) {
        self.input = max(0, input)
        self.output = max(0, output)
        self.cacheRead = max(0, cacheRead)
        self.cacheWrite = max(0, cacheWrite)
    }

    public static let zero = TokenCounts()

    /// Newly generated/processed tokens excluding cached prompt reads.
    public var freshTotal: Int64 { input + output }

    /// Full billed/processed volume across all four buckets.
    public var total: Int64 { input + output + cacheRead + cacheWrite }

    public var isEmpty: Bool { total == 0 }

    public static func + (lhs: TokenCounts, rhs: TokenCounts) -> TokenCounts {
        TokenCounts(
            input: lhs.input + rhs.input,
            output: lhs.output + rhs.output,
            cacheRead: lhs.cacheRead + rhs.cacheRead,
            cacheWrite: lhs.cacheWrite + rhs.cacheWrite
        )
    }

    public static func += (lhs: inout TokenCounts, rhs: TokenCounts) {
        lhs.input += rhs.input
        lhs.output += rhs.output
        lhs.cacheRead += rhs.cacheRead
        lhs.cacheWrite += rhs.cacheWrite
    }
}

public enum TokenFormatter {
    public static func compact(_ count: Int64) -> String {
        let clamped = max(0, count)
        if clamped < 1_000 { return "\(clamped)" }
        if clamped < 1_000_000 {
            let value = Double(clamped) / 1_000.0
            return value >= 100 ? String(format: "%.0fK", value) : String(format: "%.1fK", value)
        }
        if clamped < 1_000_000_000 {
            let value = Double(clamped) / 1_000_000.0
            return value >= 100 ? String(format: "%.0fM", value) : String(format: "%.1fM", value)
        }
        let value = Double(clamped) / 1_000_000_000.0
        return String(format: "%.2fB", value)
    }

    public static func durationLabel(seconds: Int) -> String {
        let clamped = max(0, seconds)
        let minutes = clamped / 60
        if minutes == 0 {
            return clamped > 0 ? L("不到 1 分钟") : L("0 分钟")
        }
        if minutes < 60 {
            return LF("%lld 分钟", minutes)
        }
        let hours = minutes / 60
        let rem = minutes % 60
        if rem == 0 {
            return LF("%lld 小时", hours)
        }
        return LF("%lld 小时 %lld 分钟", hours, rem)
    }

    public static func compactDuration(seconds: Int) -> String {
        let clamped = max(0, seconds)
        let minutes = clamped / 60
        if minutes == 0 { return clamped > 0 ? "<1m" : "0m" }
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        let rem = minutes % 60
        return rem == 0 ? "\(hours)h" : "\(hours)h \(rem)m"
    }
}

public enum TokenTelemetrySource: String, Codable, CaseIterable, Hashable, Sendable {
    case magpie
    case claudeCode = "claude-code"
    case codex
    case geminiCLI = "gemini-cli"
    case antigravity

    /// Higher priority wins when two sources report the exact same `response_id`.
    /// Magpie wins over client logs because it records the real `served` backend model.
    public var deduplicationPriority: Int {
        switch self {
        case .magpie: return 40
        case .claudeCode: return 30
        case .codex: return 20
        case .geminiCLI: return 15
        case .antigravity: return 10
        }
    }
}

/// Attribution bucket used in the Usage Dashboard. Keeps the top island's 7
/// first-class agents intact while giving non-agent Magpie-routed calls (e.g.
/// `node` scripts) a clean, honest bucket.
public enum UsageAttribution: String, Codable, CaseIterable, Hashable, Sendable {
    case codex
    case claude
    case doubao
    case workBuddy = "work-buddy"
    case grokBot = "grok-bot"
    case antigravity
    case gemini
    case magpieRouter = "magpie-router"
    case custom

    public var displayName: String {
        switch self {
        case .codex: return AgentKind.codex.displayName
        case .claude: return AgentKind.claude.displayName
        case .doubao: return AgentKind.doubao.displayName
        case .workBuddy: return AgentKind.workBuddy.displayName
        case .grokBot: return AgentKind.grokBot.displayName
        case .antigravity: return AgentKind.antigravity.displayName
        case .gemini: return AgentKind.gemini.displayName
        case .magpieRouter: return "路由调用 (Magpie)"
        case .custom: return AgentKind.custom.displayName
        }
    }

    public var colorHex: String {
        switch self {
        case .codex: return AgentKind.codex.colorHex
        case .claude: return AgentKind.claude.colorHex
        case .doubao: return AgentKind.doubao.colorHex
        case .workBuddy: return AgentKind.workBuddy.colorHex
        case .grokBot: return AgentKind.grokBot.colorHex
        case .antigravity: return AgentKind.antigravity.colorHex
        case .gemini: return AgentKind.gemini.colorHex
        case .magpieRouter: return "#E8B080"
        case .custom: return AgentKind.custom.colorHex
        }
    }

    public var agentKind: AgentKind? {
        switch self {
        case .codex: return .codex
        case .claude: return .claude
        case .doubao: return .doubao
        case .workBuddy: return .workBuddy
        case .grokBot: return .grokBot
        case .antigravity: return .antigravity
        case .gemini: return .gemini
        case .magpieRouter, .custom: return nil
        }
    }

    public static func from(_ kind: AgentKind) -> UsageAttribution {
        switch kind {
        case .codex: return .codex
        case .claude: return .claude
        case .doubao: return .doubao
        case .workBuddy: return .workBuddy
        case .grokBot: return .grokBot
        case .antigravity: return .antigravity
        case .gemini: return .gemini
        case .custom: return .custom
        }
    }

    public static func fromMagpieAgent(_ raw: String?) -> UsageAttribution {
        guard let raw else { return .magpieRouter }
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.isEmpty { return .magpieRouter }
        if normalized == "claude" || normalized.hasPrefix("claude-") || normalized.contains("claude") {
            return .claude
        }
        if normalized == "codex" || normalized.hasPrefix("codex-") || normalized.contains("codex") {
            return .codex
        }
        if normalized.contains("workbuddy") || normalized == "wb" {
            return .workBuddy
        }
        if normalized.contains("antigravity") || normalized == "agy" {
            return .antigravity
        }
        if normalized.contains("gemini") {
            return .gemini
        }
        if normalized.contains("doubao") || normalized.contains("豆包") {
            return .doubao
        }
        if normalized.contains("grok") {
            return .grokBot
        }
        return .magpieRouter
    }
}

public enum ModelFamily: String, Codable, CaseIterable, Hashable, Sendable {
    case claude
    case gpt
    case gemini
    case deepseek
    case doubao
    case grok
    case qwen
    case kimi
    case glm
    case other

    public var displayName: String {
        switch self {
        case .claude: return "Claude"
        case .gpt: return "GPT / OpenAI"
        case .gemini: return "Gemini"
        case .deepseek: return "DeepSeek"
        case .doubao: return "豆包"
        case .grok: return "Grok"
        case .qwen: return "Qwen"
        case .kimi: return "Kimi"
        case .glm: return "GLM"
        case .other: return "其他模型"
        }
    }

    public var colorHex: String {
        switch self {
        case .claude: return "#AD7DFF"
        case .gpt: return "#7AA8FF"
        case .gemini: return "#5CC8FF"
        case .deepseek: return "#4AD4C1"
        case .doubao: return "#FF6E47"
        case .grok: return "#C9D8EB"
        case .qwen: return "#9B8BFF"
        case .kimi: return "#7FD69F"
        case .glm: return "#E8B080"
        case .other: return "#9EA8B9"
        }
    }
}

/// Normalizes raw provider/router model IDs into calm, readable labels and families.
public enum ModelDisplayCatalog {
    public struct Descriptor: Equatable, Hashable, Sendable {
        public let canonicalID: String
        public let displayName: String
        public let family: ModelFamily
        public let colorHex: String
    }

    private static let safeChars = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-:/() "
    )

    public static func sanitizeModelID(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.utf8.count <= 96,
              cleaned.unicodeScalars.allSatisfy({ safeChars.contains($0) }) else { return nil }
        // Strip routing prefix like "apinebula/claude-opus-5-6" -> "claude-opus-5-6".
        if let slash = cleaned.lastIndex(of: "/") {
            let suffix = String(cleaned[cleaned.index(after: slash)...])
            if !suffix.isEmpty { cleaned = suffix }
        }
        return cleaned
    }

    public static func describe(_ rawID: String) -> Descriptor {
        let canonical = sanitizeModelID(rawID) ?? "unknown"
        let lower = canonical.lowercased()
        let family = resolveFamily(lower)
        let name = humanName(for: canonical, lower: lower, family: family)
        let color = shadeHex(for: lower, family: family)
        return Descriptor(canonicalID: canonical, displayName: name, family: family, colorHex: color)
    }

    public static func resolveFamily(_ lower: String) -> ModelFamily {
        if lower.contains("claude") || lower.contains("opus") || lower.contains("sonnet") || lower.contains("haiku") || lower.contains("fable") {
            return .claude
        }
        if lower.contains("gpt") || lower.contains("codex") || lower.hasPrefix("o1") || lower.hasPrefix("o3") || lower.hasPrefix("o4") {
            return .gpt
        }
        if lower.contains("gemini") || lower.contains("neon") || lower.contains("helium") || lower.contains("hydrogen") || lower.contains("carbon") {
            return .gemini
        }
        if lower.contains("deepseek") { return .deepseek }
        if lower.contains("doubao") || lower.contains("豆包") || lower.contains("seed") { return .doubao }
        if lower.contains("grok") { return .grok }
        if lower.contains("qwen") { return .qwen }
        if lower.contains("kimi") || lower.contains("moonshot") { return .kimi }
        if lower.contains("glm") { return .glm }
        return .other
    }

    private static func humanName(for raw: String, lower: String, family: ModelFamily) -> String {
        // Strip trailing 8-digit release dates like -20251001.
        let withoutDate = raw.replacingOccurrences(
            of: #"-(?:20\d{6})$"#,
            with: "",
            options: .regularExpression
        )
        let parts = withoutDate.split(separator: "-").map(String.init)
        guard !parts.isEmpty else { return raw }

        switch family {
        case .claude:
            // e.g. claude-opus-5-6, claude-opus-5-5-medium, claude-sonnet-4-5, claude-fable-5-2
            return formatClaude(parts)
        case .gemini:
            // e.g. gemini-4-neon-xhigh, gemini-4-hydrogen-tiered-high, gemini-helium-xhigh
            return formatGemini(parts)
        case .gpt:
            // e.g. gpt-6.3-astra, gpt-5.3-codex, gpt-image-2.6
            return formatGPT(parts)
        case .deepseek:
            return parts.map { token -> String in
                if token.lowercased() == "deepseek" { return "DeepSeek" }
                return token.prefix(1).uppercased() + token.dropFirst()
            }.joined(separator: " ")
        default:
            return parts.map { token -> String in
                if token.count <= 2 && token.allSatisfy({ $0.isLetter }) { return token.uppercased() }
                return token.prefix(1).uppercased() + token.dropFirst()
            }.joined(separator: " ")
        }
    }

    private static func formatClaude(_ parts: [String]) -> String {
        var out: [String] = []
        var i = 0
        while i < parts.count {
            let tok = parts[i]
            let low = tok.lowercased()
            if low == "claude" {
                out.append("Claude")
                i += 1
            } else if i + 1 < parts.count,
                      tok.allSatisfy(\.isNumber),
                      parts[i + 1].allSatisfy(\.isNumber) {
                out.append("\(tok).\(parts[i + 1])")
                i += 2
            } else if ["low", "medium", "high", "xhigh"].contains(low) {
                let tag = low == "xhigh" ? "XHigh" : low.capitalized
                out.append("(\(tag))")
                i += 1
            } else {
                out.append(tok.prefix(1).uppercased() + tok.dropFirst())
                i += 1
            }
        }
        return out.joined(separator: " ")
    }

    private static func formatGemini(_ parts: [String]) -> String {
        var out: [String] = []
        for tok in parts {
            let low = tok.lowercased()
            if low == "tiered" { continue }
            if low == "xhigh" {
                out.append("(XHigh)")
            } else if ["high", "medium", "low"].contains(low) {
                out.append("(\(low.capitalized))")
            } else if low == "gemini" {
                out.append("Gemini")
            } else {
                out.append(tok.prefix(1).uppercased() + tok.dropFirst())
            }
        }
        return out.joined(separator: " ")
    }

    private static func formatGPT(_ parts: [String]) -> String {
        guard !parts.isEmpty else { return "GPT" }
        var out: [String] = []
        var i = 0
        if parts[0].lowercased() == "gpt" {
            if parts.count >= 2, parts[1].first?.isNumber == true {
                out.append("GPT-\(parts[1])")
                i = 2
            } else {
                out.append("GPT")
                i = 1
            }
        }
        while i < parts.count {
            let tok = parts[i]
            let low = tok.lowercased()
            if low == "codex" { out.append("Codex") }
            else if low == "mini" { out.append("Mini") }
            else if low == "nano" { out.append("Nano") }
            else if low == "pro" { out.append("Pro") }
            else { out.append(tok.prefix(1).uppercased() + tok.dropFirst()) }
            i += 1
        }
        return out.joined(separator: " ")
    }

    private static func shadeHex(for lower: String, family: ModelFamily) -> String {
        switch family {
        case .claude:
            if lower.contains("opus") { return "#AD7DFF" }
            if lower.contains("sonnet") { return "#C4A3FF" }
            if lower.contains("haiku") { return "#8E6AE6" }
            if lower.contains("fable") { return "#D49EFF" }
            return family.colorHex
        case .gpt:
            if lower.contains("astra") { return "#7AA8FF" }
            if lower.contains("sol") { return "#5D8CE6" }
            if lower.contains("codex") { return "#8BB8FF" }
            if lower.contains("image") { return "#9BC4FF" }
            return family.colorHex
        case .gemini:
            if lower.contains("neon") { return "#5CC8FF" }
            if lower.contains("helium") { return "#7CE0D3" }
            if lower.contains("hydrogen") { return "#4DA9E6" }
            return family.colorHex
        default:
            return family.colorHex
        }
    }
}

/// One deduplicated model response usage observation extracted strictly from
/// numeric/identifier metadata (never message bodies or paths).
public struct TokenUsageRecord: Equatable, Sendable {
    public let dedupeKey: String
    public let source: TokenTelemetrySource
    public let attribution: UsageAttribution
    public let modelID: String
    public let timestamp: Date
    public let tokens: TokenCounts
    public let durationMs: Int?
    public let reasoningOutput: Int64
    public let ttftMs: Int?
    /// Strictly in-memory session/conversation identifier for live session-share
    /// computation on the Hover panel; never persisted to `DailyUsageRecord` JSON.
    public let conversationID: String?

    public init(
        dedupeKey: String,
        source: TokenTelemetrySource,
        attribution: UsageAttribution,
        modelID: String,
        timestamp: Date,
        tokens: TokenCounts,
        durationMs: Int? = nil,
        reasoningOutput: Int64 = 0,
        ttftMs: Int? = nil,
        conversationID: String? = nil
    ) {
        self.dedupeKey = dedupeKey
        self.source = source
        self.attribution = attribution
        self.modelID = modelID
        self.timestamp = timestamp
        self.tokens = tokens
        self.durationMs = durationMs
        self.reasoningOutput = max(0, reasoningOutput)
        self.ttftMs = ttftMs
        self.conversationID = conversationID
    }
}

/// Real local rate-limit quota window parsed from provider session logs (e.g. Codex
/// `rate_limits.primary` / `secondary`). Never fabricated when unavailable.
public struct AgentQuotaWindow: Codable, Equatable, Hashable, Sendable {
    public let label: String
    public let windowMinutes: Int
    public let remainingPercent: Int
    public let resetsAt: Date?

    public init(label: String, windowMinutes: Int, remainingPercent: Int, resetsAt: Date?) {
        self.label = label
        self.windowMinutes = max(1, windowMinutes)
        self.remainingPercent = min(100, max(0, remainingPercent))
        self.resetsAt = resetsAt
    }

    public func isFresh(at now: Date) -> Bool {
        if let resetsAt {
            return resetsAt > now
        }
        return true
    }

    public func resetCountdownLabel(now: Date = Date()) -> String {
        if remainingPercent >= 100 { return L("满额") }
        guard let resetsAt else { return "" }
        let diff = resetsAt.timeIntervalSince(now)
        if diff <= 0 { return L("即将重置") }
        let totalMinutes = max(1, Int(diff / 60))
        if totalMinutes < 24 * 60 {
            let hours = totalMinutes / 60
            let mins = totalMinutes % 60
            return LF("%lld:%02lld 后重置", hours, mins)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "E HH:mm"
        return formatter.string(from: resetsAt)
    }
}

public struct AgentQuotaSnapshot: Codable, Equatable, Hashable, Sendable {
    public let attribution: UsageAttribution
    public let primary: AgentQuotaWindow?
    public let secondary: AgentQuotaWindow?
    public let observedAt: Date

    public init(
        attribution: UsageAttribution,
        primary: AgentQuotaWindow?,
        secondary: AgentQuotaWindow?,
        observedAt: Date
    ) {
        self.attribution = attribution
        self.primary = primary
        self.secondary = secondary
        self.observedAt = observedAt
    }

    public func hasUsableWindow(at now: Date) -> Bool {
        // Stale observations older than 6 hours without a future reset timestamp are ignored.
        if now.timeIntervalSince(observedAt) > 6 * 3600 {
            let pFresh = primary?.resetsAt.map { $0 > now } ?? false
            let sFresh = secondary?.resetsAt.map { $0 > now } ?? false
            return pFresh || sFresh
        }
        return (primary?.isFresh(at: now) ?? false) || (secondary?.isFresh(at: now) ?? false)
    }
}

/// Live in-memory telemetry aggregate for one Agent (or global) used by the
/// redesigned Hover right pane. Derived strictly from deduplicated real records.
public struct AgentLiveTelemetry: Equatable, Sendable {
    public struct HourlyPoint: Equatable, Identifiable, Sendable {
        public let hour: Int
        public let cacheTokens: Int64
        public let freshTokens: Int64
        public let requests: Int
        public let cacheHitRate: Double?
        public let workSeconds: Int

        public var id: Int { hour }
        public var totalTokens: Int64 { cacheTokens + freshTokens }
        public var hourLabel: String { String(format: "%02d:00", hour) }

        public init(
            hour: Int,
            cacheTokens: Int64,
            freshTokens: Int64,
            requests: Int,
            cacheHitRate: Double?,
            workSeconds: Int = 0
        ) {
            self.hour = hour
            self.cacheTokens = max(0, cacheTokens)
            self.freshTokens = max(0, freshTokens)
            self.requests = max(0, requests)
            self.cacheHitRate = cacheHitRate
            self.workSeconds = max(0, workSeconds)
        }
    }

    public let attribution: UsageAttribution
    public let todayCounts: TokenCounts
    public let yesterdayTotal: Int64?
    public let cacheHitRate: Double?
    public let yesterdayCacheHitRate: Double?
    public let reasoningOutput: Int64
    public let tokensPerSecond: Double?
    public let avgTTFTSeconds: Double?
    public let requestsToday: Int
    public let workSecondsToday: Int
    public let turnsToday: Int
    public let hourly: [HourlyPoint]
    public let tokensByConversationID: [String: Int64]

    public var hasTokenTelemetry: Bool { todayCounts.total > 0 || !hourly.allSatisfy { $0.totalTokens == 0 } }

    /// Day-over-day delta percentage vs yesterday (nil when yesterday had zero tokens).
    public var totalDeltaPercent: Double? {
        guard let yesterdayTotal, yesterdayTotal > 0, todayCounts.total > 0 else { return nil }
        return (Double(todayCounts.total - yesterdayTotal) / Double(yesterdayTotal)) * 100.0
    }

    /// Cache hit rate percentage-point change vs yesterday.
    public var cacheHitDeltaPoints: Double? {
        guard let current = cacheHitRate, let prev = yesterdayCacheHitRate else { return nil }
        return (current - prev) * 100.0
    }

    /// Share of output tokens spent on reasoning/thinking when real reasoning counts exist.
    public var reasoningShare: Double? {
        guard reasoningOutput > 0, todayCounts.output > 0 else { return nil }
        return min(1.0, Double(reasoningOutput) / Double(todayCounts.output))
    }

    public func conversationShare(for conversationID: String?) -> Double? {
        guard let conversationID, !conversationID.isEmpty,
              todayCounts.total > 0,
              let convTokens = tokensByConversationID[conversationID],
              convTokens > 0 else { return nil }
        return min(1.0, Double(convTokens) / Double(todayCounts.total))
    }

    /// Continuous hourly series for the live pulse curve.
    /// Never invents future hours beyond `now`: pads up to 2 hours before the
    /// earliest active hour and expands leftward (never rightward past the
    /// current hour) to maintain breathing room when fewer than `minimumSlots`
    /// hours are active today.
    public func continuousHourlySeries(
        now: Date = Date(),
        calendar: Calendar = .autoupdatingCurrent,
        minimumSlots: Int = 6
    ) -> [HourlyPoint] {
        let active = hourly.sorted { $0.hour < $1.hour }
        guard let first = active.first?.hour, let last = active.last?.hour else { return [] }
        let byHour = Dictionary(uniqueKeysWithValues: active.map { ($0.hour, $0) })

        let currentHour = max(0, min(23, calendar.component(.hour, from: now)))
        let maxAllowedHi = min(23, max(currentHour, last))
        let hi = min(maxAllowedHi, last + 2)
        let targetSpan = max(0, minimumSlots - 1)
        var lo = max(0, first - 2)
        if hi - lo < targetSpan {
            lo = max(0, hi - targetSpan)
        }
        return (lo...hi).map { h in
            byHour[h] ?? HourlyPoint(
                hour: h,
                cacheTokens: 0,
                freshTokens: 0,
                requests: 0,
                cacheHitRate: nil,
                workSeconds: 0
            )
        }
    }

    public init(
        attribution: UsageAttribution,
        todayCounts: TokenCounts = .zero,
        yesterdayTotal: Int64? = nil,
        cacheHitRate: Double? = nil,
        yesterdayCacheHitRate: Double? = nil,
        reasoningOutput: Int64 = 0,
        tokensPerSecond: Double? = nil,
        avgTTFTSeconds: Double? = nil,
        requestsToday: Int = 0,
        workSecondsToday: Int = 0,
        turnsToday: Int = 0,
        hourly: [HourlyPoint] = [],
        tokensByConversationID: [String: Int64] = [:]
    ) {
        self.attribution = attribution
        self.todayCounts = todayCounts
        self.yesterdayTotal = yesterdayTotal
        self.cacheHitRate = cacheHitRate
        self.yesterdayCacheHitRate = yesterdayCacheHitRate
        self.reasoningOutput = max(0, reasoningOutput)
        self.tokensPerSecond = tokensPerSecond
        self.avgTTFTSeconds = avgTTFTSeconds
        self.requestsToday = max(0, requestsToday)
        self.workSecondsToday = max(0, workSecondsToday)
        self.turnsToday = max(0, turnsToday)
        self.hourly = hourly
        self.tokensByConversationID = tokensByConversationID
    }

    public static func buildByAttribution(
        todayRecords: [TokenUsageRecord],
        todayDailyRecord: DailyUsageRecord?,
        yesterdayDailyRecord: DailyUsageRecord?,
        calendar: Calendar = .autoupdatingCurrent
    ) -> [UsageAttribution: AgentLiveTelemetry] {
        let grouped = Dictionary(grouping: todayRecords, by: \.attribution)
        var yesterdayTotals: [UsageAttribution: Int64] = [:]
        var yesterdayCacheDenom: [UsageAttribution: Int64] = [:]
        var yesterdayCacheRead: [UsageAttribution: Int64] = [:]
        if let yesterday = yesterdayDailyRecord {
            for item in yesterday.tokens.byModel {
                let attr = UsageAttribution(rawValue: item.attribution) ?? .custom
                yesterdayTotals[attr, default: 0] += item.total
                yesterdayCacheRead[attr, default: 0] += item.cacheRead
                yesterdayCacheDenom[attr, default: 0] += item.input + item.cacheRead + item.cacheWrite
            }
        }

        var attributions = Set(grouped.keys)
        if let today = todayDailyRecord {
            for key in today.workDuration.byAgent.keys {
                if let attr = UsageAttribution(rawValue: key) { attributions.insert(attr) }
            }
            for key in today.turns.byAgent.keys {
                if let attr = UsageAttribution(rawValue: key) { attributions.insert(attr) }
            }
            for item in today.tokens.byModel {
                if let attr = UsageAttribution(rawValue: item.attribution) { attributions.insert(attr) }
            }
        }

        var out: [UsageAttribution: AgentLiveTelemetry] = [:]
        for attr in attributions {
            let recs = grouped[attr] ?? []
            var counts = TokenCounts.zero
            var reasoning: Int64 = 0
            var speedOutTokens: Int64 = 0
            var speedDurationMs: Int64 = 0
            var ttftSumMs: Int64 = 0
            var ttftCount = 0
            var convMap: [String: Int64] = [:]

            struct HourAcc {
                var cache: Int64 = 0
                var fresh: Int64 = 0
                var input: Int64 = 0
                var cacheWrite: Int64 = 0
                var requests: Int = 0
            }
            var hourMap: [Int: HourAcc] = [:]

            for r in recs {
                counts += r.tokens
                reasoning += r.reasoningOutput
                if let ms = r.durationMs, ms >= 50, r.tokens.output > 0 {
                    speedOutTokens += r.tokens.output
                    speedDurationMs += Int64(ms)
                }
                if let ttft = r.ttftMs, ttft > 0 {
                    ttftSumMs += Int64(ttft)
                    ttftCount += 1
                }
                if let cid = r.conversationID, !cid.isEmpty {
                    convMap[cid, default: 0] += r.tokens.total
                }
                let h = calendar.component(.hour, from: r.timestamp)
                var acc = hourMap[h] ?? HourAcc()
                acc.cache += r.tokens.cacheRead
                acc.fresh += r.tokens.input + r.tokens.output + r.tokens.cacheWrite
                acc.input += r.tokens.input
                acc.cacheWrite += r.tokens.cacheWrite
                acc.requests += 1
                hourMap[h] = acc
            }

            // Fallback to persisted todayDailyRecord when raw records aren't hydrated yet (e.g., cold start / demo).
            if recs.isEmpty, let today = todayDailyRecord {
                for item in today.tokens.byModel where item.attribution == attr.rawValue {
                    counts += item.counts
                }
                for h in today.tokens.byHour {
                    let agentTokens = h.byAgent?[attr.rawValue] ?? 0
                    if agentTokens > 0 {
                        let cacheRatio = counts.total > 0 ? Double(counts.cacheRead) / Double(counts.total) : 0
                        let estCache = Int64((Double(agentTokens) * cacheRatio).rounded())
                        let estFresh = max(0, agentTokens - estCache)
                        hourMap[h.hour] = HourAcc(
                            cache: estCache,
                            fresh: estFresh,
                            input: estFresh,
                            cacheWrite: 0,
                            requests: max(1, h.requests)
                        )
                    }
                }
            }

            let cacheDenom = counts.input + counts.cacheRead + counts.cacheWrite
            let hitRate: Double? = cacheDenom > 0 ? Double(counts.cacheRead) / Double(cacheDenom) : nil
            let prevDenom = yesterdayCacheDenom[attr] ?? 0
            let prevHitRate: Double? = prevDenom > 0 ? Double(yesterdayCacheRead[attr] ?? 0) / Double(prevDenom) : nil
            let tokPerSec: Double? = speedDurationMs >= 200 ? (Double(speedOutTokens) / (Double(speedDurationMs) / 1000.0)) : nil
            let avgTTFT: Double? = ttftCount > 0 ? (Double(ttftSumMs) / Double(ttftCount) / 1000.0) : nil

            let workSecByHour: [Int: Int] = {
                guard let today = todayDailyRecord else { return [:] }
                var map: [Int: Int] = [:]
                for h in today.tokens.byHour where h.workSeconds > 0 {
                    map[h.hour] = h.workSeconds
                }
                return map
            }()

            let activeHours = Set(hourMap.keys).sorted()
            let hourlyPoints: [HourlyPoint] = activeHours.map { h in
                let acc = hourMap[h] ?? HourAcc()
                let denom = acc.input + acc.cache + acc.cacheWrite
                let rate: Double? = denom > 0 ? Double(acc.cache) / Double(denom) : nil
                return HourlyPoint(
                    hour: h,
                    cacheTokens: acc.cache,
                    freshTokens: acc.fresh,
                    requests: acc.requests,
                    cacheHitRate: rate,
                    workSeconds: workSecByHour[h] ?? 0
                )
            }

            let workSec = todayDailyRecord?.workDuration.byAgent[attr.rawValue] ?? 0
            let turns = todayDailyRecord?.turns.byAgent[attr.rawValue] ?? 0
            let reqCount = recs.isEmpty
                ? (todayDailyRecord?.tokens.byModel.filter { $0.attribution == attr.rawValue }.reduce(0) { $0 + $1.requests } ?? 0)
                : recs.count

            out[attr] = AgentLiveTelemetry(
                attribution: attr,
                todayCounts: counts,
                yesterdayTotal: yesterdayTotals[attr],
                cacheHitRate: hitRate,
                yesterdayCacheHitRate: prevHitRate,
                reasoningOutput: reasoning,
                tokensPerSecond: tokPerSec,
                avgTTFTSeconds: avgTTFT,
                requestsToday: reqCount,
                workSecondsToday: workSec,
                turnsToday: turns,
                hourly: hourlyPoints,
                tokensByConversationID: convMap
            )
        }
        return out
    }
}
