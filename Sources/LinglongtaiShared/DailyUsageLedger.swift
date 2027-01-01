import Foundation

// MARK: - Sanitized Daily Usage Schema (v1)

/// Privacy-safe daily aggregate written both locally (`usage/daily/YYYY-MM-DD.json`)
/// and optionally to the user's private GitHub repository.
/// Strictly contains aggregate metrics only: never titles, prompts, paths or IDs.
public struct DailyUsageRecord: Codable, Equatable, Identifiable, Sendable {
    public var schemaVersion: Int = 1
    public var date: String
    public var timezone: String
    public var deviceId: String
    public var updatedAt: Date
    public var workDuration: DailyWorkDurationSummary
    public var turns: DailyTurnSummary
    public var tokens: DailyTokenSummary

    public var id: String { date }

    public init(
        schemaVersion: Int = 1,
        date: String,
        timezone: String,
        deviceId: String,
        updatedAt: Date = Date(),
        workDuration: DailyWorkDurationSummary = .empty,
        turns: DailyTurnSummary = .empty,
        tokens: DailyTokenSummary = .empty
    ) {
        self.schemaVersion = schemaVersion
        self.date = date
        self.timezone = timezone
        self.deviceId = deviceId
        self.updatedAt = updatedAt
        self.workDuration = workDuration
        self.turns = turns
        self.tokens = tokens
    }

    public var hasActivity: Bool {
        workDuration.totalSeconds > 0 || turns.total > 0 || tokens.total > 0
    }
}

public struct DailyWorkDurationSummary: Codable, Equatable, Sendable {
    public var totalSeconds: Int
    public var hookConfirmedSeconds: Int
    public var localObservedSeconds: Int
    public var incomplete: Bool
    public var byAgent: [String: Int]

    public static let empty = DailyWorkDurationSummary(
        totalSeconds: 0,
        hookConfirmedSeconds: 0,
        localObservedSeconds: 0,
        incomplete: false,
        byAgent: [:]
    )

    public init(
        totalSeconds: Int,
        hookConfirmedSeconds: Int,
        localObservedSeconds: Int,
        incomplete: Bool,
        byAgent: [String: Int]
    ) {
        self.totalSeconds = max(0, totalSeconds)
        self.hookConfirmedSeconds = max(0, hookConfirmedSeconds)
        self.localObservedSeconds = max(0, localObservedSeconds)
        self.incomplete = incomplete
        self.byAgent = byAgent
    }
}

public struct DailyTurnSummary: Codable, Equatable, Sendable {
    public var total: Int
    public var byAgent: [String: Int]

    public static let empty = DailyTurnSummary(total: 0, byAgent: [:])

    public init(total: Int, byAgent: [String: Int]) {
        self.total = max(0, total)
        self.byAgent = byAgent
    }
}

public struct DailyModelTokenUsage: Codable, Equatable, Identifiable, Sendable {
    public var model: String
    public var displayName: String
    public var family: String
    public var attribution: String
    public var input: Int64
    public var output: Int64
    public var cacheRead: Int64
    public var cacheWrite: Int64
    public var requests: Int

    public var id: String { "\(attribution)::\(model)" }
    public var counts: TokenCounts { TokenCounts(input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite) }
    public var total: Int64 { counts.total }
    public var freshTotal: Int64 { counts.freshTotal }

    public init(
        model: String,
        displayName: String,
        family: String,
        attribution: String,
        input: Int64,
        output: Int64,
        cacheRead: Int64,
        cacheWrite: Int64,
        requests: Int
    ) {
        self.model = model
        self.displayName = displayName
        self.family = family
        self.attribution = attribution
        self.input = max(0, input)
        self.output = max(0, output)
        self.cacheRead = max(0, cacheRead)
        self.cacheWrite = max(0, cacheWrite)
        self.requests = max(0, requests)
    }
}

public struct DailyHourlyUsage: Codable, Equatable, Identifiable, Sendable {
    public var hour: Int
    public var tokens: Int64
    public var workSeconds: Int
    public var requests: Int
    public var byModel: [String: Int64]?
    public var byAgent: [String: Int64]?

    public var id: Int { hour }

    public init(
        hour: Int,
        tokens: Int64 = 0,
        workSeconds: Int = 0,
        requests: Int = 0,
        byModel: [String: Int64]? = nil,
        byAgent: [String: Int64]? = nil
    ) {
        self.hour = min(23, max(0, hour))
        self.tokens = max(0, tokens)
        self.workSeconds = max(0, workSeconds)
        self.requests = max(0, requests)
        self.byModel = (byModel?.isEmpty == false) ? byModel : nil
        self.byAgent = (byAgent?.isEmpty == false) ? byAgent : nil
    }
}

public struct DailyTokenSummary: Codable, Equatable, Sendable {
    public var input: Int64
    public var output: Int64
    public var cacheRead: Int64
    public var cacheWrite: Int64
    public var byModel: [DailyModelTokenUsage]
    public var byHour: [DailyHourlyUsage]
    public var agentsWithoutTokenTelemetry: [String]

    public static let empty = DailyTokenSummary(
        input: 0,
        output: 0,
        cacheRead: 0,
        cacheWrite: 0,
        byModel: [],
        byHour: [],
        agentsWithoutTokenTelemetry: []
    )

    public var counts: TokenCounts { TokenCounts(input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite) }
    public var total: Int64 { counts.total }
    public var freshTotal: Int64 { counts.freshTotal }

    public init(
        input: Int64,
        output: Int64,
        cacheRead: Int64,
        cacheWrite: Int64,
        byModel: [DailyModelTokenUsage],
        byHour: [DailyHourlyUsage] = [],
        agentsWithoutTokenTelemetry: [String] = []
    ) {
        self.input = max(0, input)
        self.output = max(0, output)
        self.cacheRead = max(0, cacheRead)
        self.cacheWrite = max(0, cacheWrite)
        self.byModel = byModel
        self.byHour = byHour
        self.agentsWithoutTokenTelemetry = agentsWithoutTokenTelemetry
    }
}

public struct DailyUsageIndexEntry: Codable, Equatable, Identifiable, Sendable {
    public var date: String
    public var totalSeconds: Int
    public var totalTurns: Int
    public var totalTokens: Int64
    public var topModel: String?
    public var updatedAt: Date

    public var id: String { date }
}

public struct DailyUsageIndex: Codable, Equatable, Sendable {
    public var schemaVersion: Int = 1
    public var updatedAt: Date
    public var days: [DailyUsageIndexEntry]

    public init(updatedAt: Date = Date(), days: [DailyUsageIndexEntry] = []) {
        self.updatedAt = updatedAt
        self.days = days
    }
}

/// Lightweight sanitized local-activity event written when the HUD observes live
/// transitions from locally polled agents (Doubao / Grok Bot / Antigravity).
public struct LocalActivityEvent: Codable, Equatable, Sendable {
    public var agent: AgentKind
    public var taskID: UUID
    public var status: AgentTaskStatus
    public var timestamp: Date

    public init(agent: AgentKind, taskID: UUID, status: AgentTaskStatus, timestamp: Date) {
        self.agent = agent
        self.taskID = taskID
        self.status = status
        self.timestamp = timestamp
    }
}

// MARK: - Privacy Guard (Defense-in-Depth Before Local Save or GitHub Upload)

public enum DailyUsagePrivacyGuard {
    private static let allowedTopKeys: Set<String> = [
        "schemaVersion", "date", "timezone", "deviceId", "updatedAt", "workDuration", "turns", "tokens"
    ]
    private static let forbiddenNestedKeys: Set<String> = [
        "prompt", "user_prompt", "title", "content", "message", "messages", "body",
        "cwd", "path", "file", "filename", "transcript_path", "command", "tool_input",
        "tool_output", "secret", "password", "api_key", "apikey", "authorization",
        "username", "hostname", "workspace_uris"
    ]

    public static func validate(jsonData: Data) -> Bool {
        autoreleasepool {
            guard let root = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
                return false
            }
            guard Set(root.keys).isSubset(of: allowedTopKeys) else { return false }
            return !containsForbiddenKeys(root)
        }
    }

    private static func containsForbiddenKeys(_ value: Any) -> Bool {
        if let dict = value as? [String: Any] {
            for (key, nested) in dict {
                if forbiddenNestedKeys.contains(key.lowercased()) { return true }
                if containsForbiddenKeys(nested) { return true }
            }
        } else if let array = value as? [Any] {
            for item in array where containsForbiddenKeys(item) { return true }
        }
        return false
    }
}

// MARK: - Multi-Day Aggregation & Union Work Duration Engine

/// Incremental streaming state machine for `events.jsonl` across all days.
/// Consumes newly appended bytes without re-reading or retaining the full
/// event journal in memory, auto-resetting if the file rotates or truncates.
public struct HookEventLedgerState: Sendable {
    private struct Active: Sendable {
        let agent: AgentKind
        let session: String?
        let date: Date
    }

    private var fileInode: UInt64 = 0
    private var offset: UInt64 = 0
    private var active: [UUID: Active] = [:]
    private var watermarks: [UUID: Date] = [:]
    private var terminal: Set<UUID> = []
    private var sessionsByTask: [UUID: String] = [:]
    private var seenTurnIDs: Set<UUID> = []
    public private(set) var intervals: [(agent: AgentKind, interval: DateInterval)] = []
    public private(set) var turns: [(agent: AgentKind, date: Date)] = []
    public private(set) var unknownDays: [Date] = []

    public init() {}

    public mutating func reset() {
        fileInode = 0
        offset = 0
        active.removeAll()
        watermarks.removeAll()
        terminal.removeAll()
        sessionsByTask.removeAll()
        seenTurnIDs.removeAll()
        intervals.removeAll()
        turns.removeAll()
        unknownDays.removeAll()
    }

    public mutating func consume(_ event: AgentEvent) {
        guard let date = event.createdAt,
              let rawAgent = event.agent,
              let sourceEvent = event.sourceEvent,
              !sourceEvent.hasPrefix("GeminiDesktop") else { return }
        let agent = AgentKind.resolve(rawAgent)
        guard IntegrationConfiguration.providers.contains(agent) else { return }

        if event.type == "source-unknown" {
            active.removeAll()
            unknownDays.append(date)
            return
        }
        if event.type == "ambiguous-turn" {
            if let session = event.sessionID {
                for (id, val) in active where val.session == session && date >= val.date {
                    active.removeValue(forKey: id)
                    watermarks[id] = date
                }
            }
            unknownDays.append(date)
            return
        }
        if event.type == "end-session" {
            guard let session = event.sessionID else { return }
            for (id, val) in active where val.session == session && date >= val.date {
                close(id, at: date, confirmed: true)
                terminal.insert(id)
                watermarks[id] = date
            }
            for (id, s) in sessionsByTask where s == session && date >= (watermarks[id] ?? .distantPast) {
                terminal.insert(id)
                watermarks[id] = date
            }
            return
        }

        guard event.type == "upsert", let id = event.id, let status = event.status else { return }
        guard !terminal.contains(id), date >= (watermarks[id] ?? .distantPast) else { return }
        watermarks[id] = date
        if let session = event.sessionID { sessionsByTask[id] = session }
        if seenTurnIDs.insert(id).inserted {
            turns.append((agent, date))
        }
        if let old = event.replacesTaskID, let val = active.removeValue(forKey: old) {
            active[id] = val
        }
        if (sourceEvent == "UserPromptSubmit" || sourceEvent == "BeforeAgent") &&
            (agent == .claude || agent == .gemini) && event.sessionID != nil {
            for (old, val) in active where old != id && val.session == event.sessionID {
                active.removeValue(forKey: old)
                unknownDays.append(date)
            }
        }
        close(id, at: date, confirmed: true)
        if [.completed, .failed, .cancelled].contains(status) { terminal.insert(id) }
        if status == .running && event.requiresApproval != true {
            active[id] = Active(agent: agent, session: event.sessionID, date: date)
        }
    }

    private mutating func close(_ id: UUID, at date: Date, confirmed: Bool) {
        guard let val = active[id], date >= val.date else { return }
        active.removeValue(forKey: id)
        let gap = date.timeIntervalSince(val.date)
        if confirmed && gap <= AgentActivityMotion.unresolvedLimit {
            if gap > 0 { intervals.append((val.agent, DateInterval(start: val.date, end: date))) }
        } else {
            unknownDays.append(date)
            unknownDays.append(val.date)
        }
    }

    /// Incrementally consumes newly appended events from `eventsURL`.
    /// Returns `true` if any bytes were read or the file rotated/disappeared.
    @discardableResult
    public mutating func ingest(eventsURL: URL) -> Bool {
        var info = stat()
        guard lstat(eventsURL.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0 else {
            if offset > 0 || fileInode != 0 {
                reset()
                return true
            }
            return false
        }
        let size = UInt64(info.st_size)
        let inode = info.st_ino
        var changed = false
        if inode != fileInode || size < offset {
            reset()
            fileInode = inode
            changed = true
        }
        if size == offset { return changed }

        for _ in 0..<512 {
            guard let batch = try? EventJournal.read(at: eventsURL, offset: offset, lineLimit: 2048) else { break }
            if batch.end == batch.start { break }
            offset = batch.end
            for event in batch.events {
                consume(event)
            }
            changed = true
            if batch.blockedByOversizedLine || offset >= size { break }
        }
        return changed
    }
}

public enum DailyUsageAggregator {
    public static func dayKey(for date: Date, calendar: Calendar = .autoupdatingCurrent) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 1970, c.month ?? 1, c.day ?? 1)
    }

    public static func dayStart(for key: String, calendar: Calendar = .autoupdatingCurrent) -> Date? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var comps = DateComponents()
        comps.year = parts[0]
        comps.month = parts[1]
        comps.day = parts[2]
        return calendar.date(from: comps)
    }

    /// Extracts confirmed execution intervals per agent across ALL days in
    /// `events.jsonl` (without discarding previous days at midnight).
    public static func extractHookIntervals(
        from events: [AgentEvent]
    ) -> (intervals: [(agent: AgentKind, interval: DateInterval)], turns: [(agent: AgentKind, date: Date)], unknownDays: [Date]) {
        var state = HookEventLedgerState()
        for event in events {
            state.consume(event)
        }
        return (state.intervals, state.turns, state.unknownDays)
    }

    /// Extracts local-observed execution intervals from persisted `LocalActivityEvent` rows.
    public static func extractLocalActivityIntervals(
        from events: [LocalActivityEvent]
    ) -> (intervals: [(agent: AgentKind, interval: DateInterval)], turns: [(agent: AgentKind, date: Date)]) {
        var active: [UUID: (agent: AgentKind, start: Date)] = [:]
        var seenTurns: Set<UUID> = []
        var intervals: [(AgentKind, DateInterval)] = []
        var turns: [(AgentKind, Date)] = []

        for ev in events.sorted(by: { $0.timestamp < $1.timestamp }) {
            if seenTurns.insert(ev.taskID).inserted {
                turns.append((ev.agent, ev.timestamp))
            }
            if let open = active[ev.taskID], ev.timestamp >= open.start {
                let gap = ev.timestamp.timeIntervalSince(open.start)
                if gap > 0 && gap <= AgentActivityMotion.unresolvedLimit {
                    intervals.append((open.agent, DateInterval(start: open.start, end: ev.timestamp)))
                }
                active.removeValue(forKey: ev.taskID)
            }
            if ev.status == .running {
                active[ev.taskID] = (ev.agent, ev.timestamp)
            }
        }
        return (intervals, turns)
    }

    /// Builds complete `DailyUsageRecord` snapshots across all dates present in
    /// the combined telemetry, properly clipping cross-midnight intervals and
    /// taking strict set unions for parallel work.
    public static func buildDailyRecords(
        tokenRecords: [TokenUsageRecord],
        hookEvents: [AgentEvent],
        localSpans: [ModelTokenUsageScanner.ObservedActivitySpan],
        localTurnDates: [(agent: AgentKind, date: Date)],
        localActivityEvents: [LocalActivityEvent],
        deviceId: String,
        now: Date = Date(),
        calendar: Calendar = .autoupdatingCurrent
    ) -> [String: DailyUsageRecord] {
        let hookExtracted = extractHookIntervals(from: hookEvents)
        return buildDailyRecords(
            tokenRecords: tokenRecords,
            hookIntervals: hookExtracted.intervals,
            hookTurns: hookExtracted.turns,
            hookUnknownDays: hookExtracted.unknownDays,
            localSpans: localSpans,
            localTurnDates: localTurnDates,
            localActivityEvents: localActivityEvents,
            deviceId: deviceId,
            now: now,
            calendar: calendar
        )
    }

    public static func buildDailyRecords(
        tokenRecords: [TokenUsageRecord],
        hookIntervals: [(agent: AgentKind, interval: DateInterval)],
        hookTurns: [(agent: AgentKind, date: Date)],
        hookUnknownDays: [Date],
        localSpans: [ModelTokenUsageScanner.ObservedActivitySpan],
        localTurnDates: [(agent: AgentKind, date: Date)],
        localActivityEvents: [LocalActivityEvent],
        deviceId: String,
        now: Date = Date(),
        calendar: Calendar = .autoupdatingCurrent
    ) -> [String: DailyUsageRecord] {
        let liveLocalExtracted = extractLocalActivityIntervals(from: localActivityEvents)

        // Group intervals by local calendar day (clipping cross-midnight spans cleanly).
        var hookIntervalsByDay: [String: [(AgentKind, DateInterval)]] = [:]
        var localIntervalsByDay: [String: [(AgentKind, DateInterval)]] = [:]
        var incompleteDays: Set<String> = []

        func addClipped(_ interval: DateInterval, agent: AgentKind, into map: inout [String: [(AgentKind, DateInterval)]]) {
            let clampedEnd = min(interval.end, now)
            guard clampedEnd > interval.start else { return }
            var cursor = calendar.startOfDay(for: interval.start)
            while cursor < clampedEnd {
                guard let nextDay = calendar.date(byAdding: .day, value: 1, to: cursor) else { break }
                let lo = max(cursor, interval.start)
                let hi = min(nextDay, clampedEnd)
                if hi > lo {
                    let key = dayKey(for: cursor, calendar: calendar)
                    map[key, default: []].append((agent, DateInterval(start: lo, end: hi)))
                }
                cursor = nextDay
            }
        }

        for (agent, interval) in hookIntervals {
            addClipped(interval, agent: agent, into: &hookIntervalsByDay)
        }
        for span in localSpans where span.end > span.start {
            addClipped(DateInterval(start: span.start, end: span.end), agent: span.agent, into: &localIntervalsByDay)
        }
        for (agent, interval) in liveLocalExtracted.intervals {
            addClipped(interval, agent: agent, into: &localIntervalsByDay)
        }
        for date in hookUnknownDays where date <= now {
            incompleteDays.insert(dayKey(for: date, calendar: calendar))
        }

        // Turns by day & agent
        var turnsByDay: [String: [String: Int]] = [:]
        for (agent, date) in hookTurns where date <= now {
            let key = dayKey(for: date, calendar: calendar)
            turnsByDay[key, default: [:]][agent.rawValue, default: 0] += 1
        }
        for (agent, date) in localTurnDates where date <= now {
            let key = dayKey(for: date, calendar: calendar)
            turnsByDay[key, default: [:]][agent.rawValue, default: 0] += 1
        }
        for (agent, date) in liveLocalExtracted.turns where date <= now {
            let key = dayKey(for: date, calendar: calendar)
            // Avoid double-counting Antigravity/Grok turns already read from local files.
            // Gemini entries in `liveLocalExtracted` come strictly from Gemini Desktop
            // polled logs, completely disjoint from Gemini CLI hooks in `hookTurns`.
            if agent == .doubao || agent == .gemini {
                turnsByDay[key, default: [:]][agent.rawValue, default: 0] += 1
            }
        }

        // Tokens by day
        var tokensByDay: [String: [TokenUsageRecord]] = [:]
        for record in tokenRecords where record.timestamp <= now.addingTimeInterval(300) {
            let key = dayKey(for: record.timestamp, calendar: calendar)
            tokensByDay[key, default: []].append(record)
        }

        let allDays = Set(hookIntervalsByDay.keys)
            .union(localIntervalsByDay.keys)
            .union(turnsByDay.keys)
            .union(tokensByDay.keys)

        let tz = calendar.timeZone.identifier
        var result: [String: DailyUsageRecord] = [:]

        for key in allDays {
            let hookList = hookIntervalsByDay[key] ?? []
            let localList = localIntervalsByDay[key] ?? []
            let allIntervals = hookList + localList

            let hookSeconds = Int(unionDuration(hookList.map(\.1)).rounded())
            let localSeconds = Int(unionDuration(localList.map(\.1)).rounded())
            let totalSeconds = Int(unionDuration(allIntervals.map(\.1)).rounded())

            var byAgentSeconds: [String: Int] = [:]
            let groupedByAgent = Dictionary(grouping: allIntervals, by: \.0)
            for (agent, list) in groupedByAgent {
                let sec = Int(unionDuration(list.map(\.1)).rounded())
                if sec > 0 { byAgentSeconds[agent.rawValue] = sec }
            }

            let turnMap = turnsByDay[key] ?? [:]
            let totalTurns = turnMap.values.reduce(0, +)

            let dayRecords = tokensByDay[key] ?? []
            var totalCounts = TokenCounts.zero
            struct ModelBucket {
                let model: String
                let attribution: UsageAttribution
                var counts: TokenCounts
                var requests: Int
            }
            var modelMap: [String: ModelBucket] = [:]
            var hourlyTokens = [Int: Int64]()
            var hourlyRequests = [Int: Int]()
            var hourlyByModel = [Int: [String: Int64]]()
            var hourlyByAgent = [Int: [String: Int64]]()
            var attributionsWithTokens: Set<String> = []

            for rec in dayRecords {
                totalCounts += rec.tokens
                attributionsWithTokens.insert(rec.attribution.rawValue)
                let desc = ModelDisplayCatalog.describe(rec.modelID)
                let bKey = "\(rec.attribution.rawValue)::\(desc.canonicalID)"
                if var existing = modelMap[bKey] {
                    existing.counts += rec.tokens
                    existing.requests += 1
                    modelMap[bKey] = existing
                } else {
                    modelMap[bKey] = ModelBucket(
                        model: desc.canonicalID,
                        attribution: rec.attribution,
                        counts: rec.tokens,
                        requests: 1
                    )
                }
                let hour = calendar.component(.hour, from: rec.timestamp)
                hourlyTokens[hour, default: 0] += rec.tokens.total
                hourlyRequests[hour, default: 0] += 1
                hourlyByModel[hour, default: [:]][desc.canonicalID, default: 0] += rec.tokens.total
                hourlyByAgent[hour, default: [:]][rec.attribution.rawValue, default: 0] += rec.tokens.total
            }

            // Hourly work seconds clipped per hour slot
            var hourlyWorkSeconds = [Int: Int]()
            if let dayStartDate = dayStart(for: key, calendar: calendar) {
                let mergedAll = mergeIntervals(allIntervals.map(\.1))
                for hour in 0..<24 {
                    guard let hStart = calendar.date(byAdding: .hour, value: hour, to: dayStartDate),
                          let hEnd = calendar.date(byAdding: .hour, value: hour + 1, to: dayStartDate) else { continue }
                    var sec: TimeInterval = 0
                    for interval in mergedAll {
                        let lo = max(hStart, interval.start)
                        let hi = min(hEnd, interval.end)
                        if hi > lo { sec += hi.timeIntervalSince(lo) }
                    }
                    let rounded = Int(sec.rounded())
                    if rounded > 0 { hourlyWorkSeconds[hour] = rounded }
                }
            }

            let byModel = modelMap.values.map { bucket -> DailyModelTokenUsage in
                let desc = ModelDisplayCatalog.describe(bucket.model)
                return DailyModelTokenUsage(
                    model: desc.canonicalID,
                    displayName: desc.displayName,
                    family: desc.family.rawValue,
                    attribution: bucket.attribution.rawValue,
                    input: bucket.counts.input,
                    output: bucket.counts.output,
                    cacheRead: bucket.counts.cacheRead,
                    cacheWrite: bucket.counts.cacheWrite,
                    requests: bucket.requests
                )
            }.sorted {
                $0.total == $1.total ? $0.displayName < $1.displayName : $0.total > $1.total
            }

            let byHour: [DailyHourlyUsage] = (0..<24).compactMap { hour in
                let t = hourlyTokens[hour] ?? 0
                let s = hourlyWorkSeconds[hour] ?? 0
                let r = hourlyRequests[hour] ?? 0
                guard t > 0 || s > 0 || r > 0 else { return nil }
                return DailyHourlyUsage(
                    hour: hour,
                    tokens: t,
                    workSeconds: s,
                    requests: r,
                    byModel: hourlyByModel[hour],
                    byAgent: hourlyByAgent[hour]
                )
            }

            let activeAgents = Set(turnMap.keys).union(byAgentSeconds.keys)
            let noTelemetry = activeAgents
                .filter { !attributionsWithTokens.contains($0) }
                .sorted()

            let record = DailyUsageRecord(
                date: key,
                timezone: tz,
                deviceId: deviceId,
                updatedAt: now,
                workDuration: DailyWorkDurationSummary(
                    totalSeconds: totalSeconds,
                    hookConfirmedSeconds: hookSeconds,
                    localObservedSeconds: localSeconds,
                    incomplete: incompleteDays.contains(key),
                    byAgent: byAgentSeconds
                ),
                turns: DailyTurnSummary(total: totalTurns, byAgent: turnMap),
                tokens: DailyTokenSummary(
                    input: totalCounts.input,
                    output: totalCounts.output,
                    cacheRead: totalCounts.cacheRead,
                    cacheWrite: totalCounts.cacheWrite,
                    byModel: byModel,
                    byHour: byHour,
                    agentsWithoutTokenTelemetry: noTelemetry
                )
            )
            if record.hasActivity {
                result[key] = record
            }
        }
        return result
    }

    /// Merges a freshly computed day snapshot with a previously persisted day
    /// snapshot so rotating/pruning old client logs never erases historical totals.
    public static func mergePreservingHistory(
        existing: DailyUsageRecord?,
        fresh: DailyUsageRecord
    ) -> DailyUsageRecord {
        guard let existing, existing.date == fresh.date else { return fresh }
        // If fresh scan has >= tokens and >= duration, take fresh directly; otherwise
        // preserve high-water figures for any rotated source.
        let useExistingTokens = existing.tokens.total > fresh.tokens.total
        let useExistingDuration = existing.workDuration.totalSeconds > fresh.workDuration.totalSeconds
        let useExistingTurns = existing.turns.total > fresh.turns.total
        if !useExistingTokens && !useExistingDuration && !useExistingTurns {
            return fresh
        }
        return DailyUsageRecord(
            schemaVersion: fresh.schemaVersion,
            date: fresh.date,
            timezone: fresh.timezone,
            deviceId: fresh.deviceId,
            updatedAt: max(existing.updatedAt, fresh.updatedAt),
            workDuration: useExistingDuration ? existing.workDuration : fresh.workDuration,
            turns: useExistingTurns ? existing.turns : fresh.turns,
            tokens: useExistingTokens ? existing.tokens : fresh.tokens
        )
    }

    public static func mergeIntervals(_ intervals: [DateInterval]) -> [DateInterval] {
        let sorted = intervals.filter { $0.duration > 0 }.sorted { $0.start < $1.start }
        var merged: [DateInterval] = []
        for interval in sorted {
            if let last = merged.last, interval.start <= last.end {
                merged[merged.count - 1] = DateInterval(start: last.start, end: max(last.end, interval.end))
            } else {
                merged.append(interval)
            }
        }
        return merged
    }

    public static func unionDuration(_ intervals: [DateInterval]) -> TimeInterval {
        mergeIntervals(intervals).reduce(0) { $0 + $1.duration }
    }
}

// MARK: - Local Atomic Ledger Persistence

public struct DailyUsageLedgerStore: Sendable {
    public let baseDirectory: URL

    public init(baseDirectory: URL = LinglongtaiPaths.usageDirectory) {
        self.baseDirectory = baseDirectory
    }

    public var dailyDirectory: URL {
        baseDirectory.appendingPathComponent("daily", isDirectory: true)
    }

    public var indexURL: URL {
        baseDirectory.appendingPathComponent("index.json")
    }

    public var deviceIDURL: URL {
        baseDirectory.appendingPathComponent("device-id")
    }

    public var localActivityURL: URL {
        baseDirectory.appendingPathComponent("local-activity.jsonl")
    }

    public func prepare() throws {
        try FileManager.default.createDirectory(at: dailyDirectory, withIntermediateDirectories: true)
    }

    /// Stable anonymous device tag (e.g. `mac-7f3a`), never hostname or username.
    public func anonymousDeviceID() -> String {
        if let raw = try? String(contentsOf: deviceIDURL, encoding: .utf8) {
            let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.range(of: #"^mac-[0-9a-f]{4,8}$"#, options: .regularExpression) != nil {
                return cleaned
            }
        }
        let hex = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(6)
        let generated = "mac-\(hex)"
        try? prepare()
        try? Data((generated + "\n").utf8).write(to: deviceIDURL, options: .atomic)
        return generated
    }

    public func fileURL(for dateKey: String) -> URL {
        dailyDirectory.appendingPathComponent("\(dateKey).json")
    }

    public func loadAllDailyRecords() -> [DailyUsageRecord] {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dailyDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]
        ) else { return [] }
        let decoder = Self.makeDecoder()
        var records: [DailyUsageRecord] = []
        for file in files where file.pathExtension == "json" {
            let decoded: DailyUsageRecord? = autoreleasepool {
                guard let flags = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                      flags.isRegularFile == true, flags.isSymbolicLink != true,
                      let data = try? Data(contentsOf: file),
                      let record = try? decoder.decode(DailyUsageRecord.self, from: data) else { return nil }
                return record
            }
            if let decoded { records.append(decoded) }
        }
        return records.sorted { $0.date > $1.date }
    }

    public func loadRecord(for dateKey: String) -> DailyUsageRecord? {
        let url = fileURL(for: dateKey)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? Self.makeDecoder().decode(DailyUsageRecord.self, from: data)
    }

    /// Atomically persists modified daily snapshots and updates `index.json`.
    /// Returns the date keys whose on-disk payloads actually changed (used to
    /// queue incremental GitHub sync).
    @discardableResult
    public func saveMerged(_ freshByDay: [String: DailyUsageRecord], now: Date = Date()) throws -> [String] {
        try prepare()
        var existingByDay: [String: DailyUsageRecord] = [:]
        for existing in loadAllDailyRecords() {
            existingByDay[existing.date] = existing
        }

        var changedDates: [String] = []
        for (dateKey, fresh) in freshByDay {
            let merged = DailyUsageAggregator.mergePreservingHistory(existing: existingByDay[dateKey], fresh: fresh)
            let materiallyChanged: Bool
            if let old = existingByDay[dateKey] {
                materiallyChanged = old.workDuration != merged.workDuration ||
                    old.turns != merged.turns ||
                    old.tokens != merged.tokens
            } else {
                materiallyChanged = true
            }
            if materiallyChanged {
                let data = try Self.encodeSanitized(merged)
                guard DailyUsagePrivacyGuard.validate(jsonData: data) else { continue }
                let target = fileURL(for: dateKey)
                try data.write(to: target, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
                changedDates.append(dateKey)
            }
            existingByDay[dateKey] = merged
        }

        let entries = existingByDay.values
            .sorted { $0.date > $1.date }
            .map { rec in
                DailyUsageIndexEntry(
                    date: rec.date,
                    totalSeconds: rec.workDuration.totalSeconds,
                    totalTurns: rec.turns.total,
                    totalTokens: rec.tokens.total,
                    topModel: rec.tokens.byModel.first?.displayName,
                    updatedAt: rec.updatedAt
                )
            }
        let index = DailyUsageIndex(updatedAt: now, days: entries)
        let indexData = try Self.makeEncoder().encode(index)
        try indexData.write(to: indexURL, options: .atomic)
        return changedDates.sorted()
    }

    public func appendLocalActivity(_ event: LocalActivityEvent) {
        try? prepare()
        guard let data = try? Self.makeCompactEncoder().encode(event) else { return }
        var line = data
        line.append(0x0A)
        let fd = Darwin.open(localActivityURL.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }
        _ = line.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
    }

    public func readLocalActivities(since cutoff: Date) -> [LocalActivityEvent] {
        guard let data = try? Data(contentsOf: localActivityURL) else { return [] }
        let decoder = Self.makeDecoder()
        var events: [LocalActivityEvent] = []
        var buffer = Data()
        var bufferedLines = 0

        for row in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
            let rowData = Data(row)
            // Fast path: standard compact single-line JSONL record.
            if let ev = try? decoder.decode(LocalActivityEvent.self, from: rowData) {
                buffer.removeAll(keepingCapacity: true)
                bufferedLines = 0
                if ev.timestamp >= cutoff {
                    events.append(ev)
                }
                continue
            }
            // Compatibility path: recover legacy pretty-printed multi-line `{ ... }` objects.
            let trimmed = String(decoding: row, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == "{" {
                buffer = rowData
                bufferedLines = 1
                continue
            }
            if buffer.isEmpty {
                if trimmed.hasPrefix("{") && !trimmed.hasSuffix("}") {
                    buffer = rowData
                    bufferedLines = 1
                }
                continue
            }
            buffer.append(0x0A)
            buffer.append(rowData)
            bufferedLines += 1
            if trimmed == "}" || trimmed.hasSuffix("}") {
                if let ev = try? decoder.decode(LocalActivityEvent.self, from: buffer),
                   ev.timestamp >= cutoff {
                    events.append(ev)
                }
                buffer.removeAll(keepingCapacity: true)
                bufferedLines = 0
            } else if bufferedLines >= 32 || buffer.count > 16_384 {
                buffer.removeAll(keepingCapacity: true)
                bufferedLines = 0
            }
        }
        return events
    }

    public static func encodeSanitized(_ record: DailyUsageRecord) throws -> Data {
        var data = try makeEncoder().encode(record)
        data.append(0x0A)
        return data
    }

    public static func makeCompactEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
