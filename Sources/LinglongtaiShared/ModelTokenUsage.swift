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
    case antigravity

    /// Higher priority wins when two sources report the exact same `response_id`.
    /// Magpie wins over client logs because it records the real `served` backend model.
    public var deduplicationPriority: Int {
        switch self {
        case .magpie: return 40
        case .claudeCode: return 30
        case .codex: return 20
        case .antigravity: return 10
        }
    }
}

/// Attribution bucket used in the Usage Dashboard. Keeps the top island's 6
/// first-class agents intact while giving non-agent Magpie-routed calls (e.g.
/// `node` scripts) a clean, honest bucket.
public enum UsageAttribution: String, Codable, CaseIterable, Hashable, Sendable {
    case codex
    case claude
    case doubao
    case workBuddy = "work-buddy"
    case grokBot = "grok-bot"
    case antigravity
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

    public init(
        dedupeKey: String,
        source: TokenTelemetrySource,
        attribution: UsageAttribution,
        modelID: String,
        timestamp: Date,
        tokens: TokenCounts,
        durationMs: Int? = nil
    ) {
        self.dedupeKey = dedupeKey
        self.source = source
        self.attribution = attribution
        self.modelID = modelID
        self.timestamp = timestamp
        self.tokens = tokens
        self.durationMs = durationMs
    }
}
