import Darwin
import Foundation

/// Read-only observer for Doubao desktop 2.40+ Agent mode lifecycle events.
///
/// Starting with Doubao 2.40+, cloud-executed Agent mode (`computer_type: "cloud"`,
/// `agent_mode: 1`, `mode_type: "work_task"`) no longer writes local
/// `.sessions/**/trajectory.jsonl` files. Instead, the desktop renderer emits
/// structured, content-free `[logifier-report]` telemetry events into its daily
/// frontend log under `~/Library/Application Support/Doubao/sdk_storage/log/`.
///
/// Hard privacy and honesty boundaries:
///   - Only known ASCII lifecycle event names and scalar metadata fields
///     (`conversation_id`, `chat_session_id`, `agent_mode`, `mode_type`,
///     `general_agent`, `model_name`, `session_success`, `agent_error`,
///     `cancel_source`, `session_err`/`receive_err` emptiness) are read.
///   - Message text, prompts, replies, URLs, file names and error descriptions
///     are never read, stored or logged.
///   - Regular chat turns (`mode_type == "fast"` with `general_agent == 0` and
///     `agent_mode != 1`) are filtered out; only Agent mode enters the island.
///   - A turn that ends with `session_success == "0"` and no explicit error or
///     cancellation is reported as unknown (`DoubaoAbandoned`), never completed.
public enum DoubaoFrontendLog {

    public static let defaultDirectory: URL = {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Doubao/sdk_storage/log", isDirectory: true)
    }()

    /// Bounded initial tail budget per daily log file so launch stays sub-millisecond
    /// while still capturing any in-flight Agent turn.
    static let initialTailBytes: off_t = 1_048_576
    /// Maximum bytes read from a single file in one poll tick.
    static let maxReadBytesPerPoll: off_t = 4_194_304
    /// Maximum number of tracked turn records retained in memory.
    static let maxRetainedSessions = 64

    public enum Stage: String, Sendable, Equatable {
        case sending
        case receiving
        case finished
        case cancelled
        case failed
        case unknownEnded

        var isTerminal: Bool {
            switch self {
            case .sending, .receiving: return false
            case .finished, .cancelled, .failed, .unknownEnded: return true
            }
        }
    }

    public struct SessionRecord: Sendable, Equatable {
        public let conversationID: String
        public let chatSessionID: String
        public var isAgentMode: Bool
        public var modelName: String?
        public var startedAt: Date
        public var lastActivityAt: Date
        public var stage: Stage
    }

    struct ParsedLine: Equatable {
        let timestamp: Date
        let eventName: String
        let conversationID: String?
        let chatSessionID: String
        let isAgentModeSignal: Bool
        let modelName: String?
        let sessionSuccess: Bool?
        let agentError: Bool
        let cancelled: Bool
        let hasNonEmptyError: Bool
    }

    struct LogFileDescriptor: Equatable {
        let url: URL
        let fileYear: Int
        let fileMonth: Int
        let fileDay: Int
        let rotationIndex: Int
        let fileName: String
    }

    private static let trackedEvents: Set<String> = [
        "on_message_session_start",
        "on_message_sending_start",
        "on_message_sending_end",
        "on_batch_message_receiving_start",
        "on_message_receiving_start",
        "on_batch_message_receiving_first_update",
        "on_message_receiving_update",
        "on_message_receiving_end",
        "on_batch_message_receiving_end",
        "on_message_session_end"
    ]

    // MARK: - Discovery

    /// Returns today's and yesterday's `saman_frontend_YYYY.MMDD.<n>.log` files
    /// sorted chronologically so events replay in order across midnight rollover.
    static func relevantLogFiles(in directory: URL, now: Date) -> [LogFileDescriptor] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
            return []
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let today = calendar.dateComponents([.year, .month, .day], from: now)
        let yesterdayDate = calendar.date(byAdding: .day, value: -1, to: now) ?? now.addingTimeInterval(-86_400)
        let yesterday = calendar.dateComponents([.year, .month, .day], from: yesterdayDate)
        let allowedDays: Set<String> = [
            String(format: "%04d.%02d%02d", today.year ?? 0, today.month ?? 0, today.day ?? 0),
            String(format: "%04d.%02d%02d", yesterday.year ?? 0, yesterday.month ?? 0, yesterday.day ?? 0)
        ]

        var matched: [LogFileDescriptor] = []
        for name in names {
            guard let desc = parseLogFileName(name, in: directory) else { continue }
            let dayKey = String(format: "%04d.%02d%02d", desc.fileYear, desc.fileMonth, desc.fileDay)
            guard allowedDays.contains(dayKey) else { continue }
            matched.append(desc)
        }
        return matched.sorted { lhs, rhs in
            if lhs.fileYear != rhs.fileYear { return lhs.fileYear < rhs.fileYear }
            if lhs.fileMonth != rhs.fileMonth { return lhs.fileMonth < rhs.fileMonth }
            if lhs.fileDay != rhs.fileDay { return lhs.fileDay < rhs.fileDay }
            if lhs.rotationIndex != rhs.rotationIndex { return lhs.rotationIndex < rhs.rotationIndex }
            return lhs.fileName < rhs.fileName
        }
    }

    static func parseLogFileName(_ name: String, in directory: URL) -> LogFileDescriptor? {
        guard name.hasPrefix("saman_frontend_"), name.hasSuffix(".log") else { return nil }
        let stem = name.dropFirst("saman_frontend_".count).dropLast(".log".count)
        let parts = stem.split(separator: ".")
        guard parts.count == 3,
              parts[0].count == 4, parts[1].count == 4,
              let year = Int(parts[0]),
              let month = Int(parts[1].prefix(2)), (1...12).contains(month),
              let day = Int(parts[1].suffix(2)), (1...31).contains(day),
              let rotation = Int(parts[2]) else {
            return nil
        }
        return LogFileDescriptor(
            url: directory.appendingPathComponent(name),
            fileYear: year,
            fileMonth: month,
            fileDay: day,
            rotationIndex: rotation,
            fileName: name
        )
    }

    // MARK: - Line Parsing

    /// Fast pre-filter + strict metadata-only extraction for one Chromium frontend log line.
    static func parseLine(_ line: String, descriptor: LogFileDescriptor, fallbackNow: Date) -> ParsedLine? {
        guard line.contains("[logifier-report]:"), line.contains("\"eventName\":\"") else { return nil }
        guard trackedEvents.contains(where: { line.contains("\"\($0)\"") }) else { return nil }
        guard let jsonData = extractReportJSON(from: line),
              let root = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let eventName = root["eventName"] as? String,
              trackedEvents.contains(eventName),
              let meta = root["meta"] as? [String: Any] else {
            return nil
        }

        let rawSessionID = stringValue(meta["chat_session_id"]) ?? stringValue(meta["session_id"])
        guard let chatSessionID = sanitizeIdentifier(rawSessionID) else { return nil }

        let conversationID = sanitizeIdentifier(stringValue(meta["conversation_id"]))
        let agentModeInt = intValue(meta["agent_mode"])
        let modeType = stringValue(meta["mode_type"])?.lowercased()
        let generalAgent = boolFlag(meta["general_agent"])
        let isAgentModeSignal = (agentModeInt == 1) || (modeType == "work_task") || generalAgent

        let modelName = sanitizeModelName(stringValue(meta["model_name"]))
        let sessionSuccess = optionalBoolFlag(meta["session_success"])
        let agentError = boolFlag(meta["agent_error"])
        let cancelSource = stringValue(meta["cancel_source"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let sessionErr = stringValue(meta["session_err"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let receiveErr = stringValue(meta["receive_err"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let timestamp = parseChromiumTimestamp(from: line, descriptor: descriptor) ?? fallbackNow
        return ParsedLine(
            timestamp: timestamp,
            eventName: eventName,
            conversationID: conversationID,
            chatSessionID: chatSessionID,
            isAgentModeSignal: isAgentModeSignal,
            modelName: modelName,
            sessionSuccess: sessionSuccess,
            agentError: agentError,
            cancelled: !cancelSource.isEmpty,
            hasNonEmptyError: !sessionErr.isEmpty || !receiveErr.isEmpty
        )
    }

    private static func extractReportJSON(from line: String) -> Data? {
        guard let marker = line.range(of: "[logifier-report]:") else { return nil }
        let suffix = line[marker.upperBound...]
        guard let start = suffix.firstIndex(of: "{") else { return nil }
        let tail = suffix[start...]
        if let sourceMarker = tail.range(of: "\", source:", options: .backwards) {
            let candidate = tail[..<sourceMarker.lowerBound]
            if let end = candidate.lastIndex(of: "}") {
                return Data(candidate[...end].utf8)
            }
        }
        guard let end = tail.lastIndex(of: "}") else { return nil }
        return Data(tail[...end].utf8)
    }

    static func parseChromiumTimestamp(from line: String, descriptor: LogFileDescriptor) -> Date? {
        // Format: [PID:TID:MMDD/HHMMSS.uuuuuu:INFO:FRONTEND(0)] ...
        guard line.first == "[",
              let firstColon = line.firstIndex(of: ":") else { return nil }
        let afterFirst = line.index(after: firstColon)
        guard let secondColon = line[afterFirst...].firstIndex(of: ":") else { return nil }
        let tsStart = line.index(after: secondColon)
        guard let thirdColon = line[tsStart...].firstIndex(of: ":") else { return nil }
        let token = line[tsStart..<thirdColon]
        // Expected: MMDD/HHMMSS or MMDD/HHMMSS.uuuuuu
        guard let slash = token.firstIndex(of: "/") else { return nil }
        let datePart = token[..<slash]
        let timePart = token[token.index(after: slash)...]
        guard datePart.count == 4,
              let month = Int(datePart.prefix(2)), (1...12).contains(month),
              let day = Int(datePart.suffix(2)), (1...31).contains(day) else {
            return nil
        }
        let hms: Substring
        let micros: Int
        if let dot = timePart.firstIndex(of: ".") {
            hms = timePart[..<dot]
            let frac = timePart[timePart.index(after: dot)...].prefix(6)
            let padded = String(frac) + String(repeating: "0", count: max(0, 6 - frac.count))
            micros = Int(padded) ?? 0
        } else {
            hms = timePart
            micros = 0
        }
        guard hms.count == 6,
              let hour = Int(hms.prefix(2)), (0...23).contains(hour),
              let minute = Int(hms.dropFirst(2).prefix(2)), (0...59).contains(minute),
              let second = Int(hms.suffix(2)), (0...59).contains(second) else {
            return nil
        }

        var year = descriptor.fileYear
        if descriptor.fileMonth == 12 && month == 1 {
            year += 1
        } else if descriptor.fileMonth == 1 && month == 12 {
            year -= 1
        }

        var comps = DateComponents()
        comps.calendar = Calendar(identifier: .gregorian)
        comps.timeZone = .current
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.second = second
        comps.nanosecond = micros * 1_000
        return comps.date
    }

    // MARK: - Event Projection

    public static func event(for record: SessionRecord, now: Date) -> AgentEvent {
        let sessionID = "s_" + IdentityDigest.digest(namespace: "doubao-session-v1", components: [record.conversationID])
        let turnID = "t_" + IdentityDigest.digest(namespace: "doubao-turn-v1", components: [sessionID, record.chatSessionID])
        let kind = AgentKind.doubao
        let model = record.modelName ?? kind.defaultModel

        let status: AgentTaskStatus
        let detail: String
        let sourceEvent: String

        switch record.stage {
        case .sending, .receiving:
            let quiet = max(0, now.timeIntervalSince(record.lastActivityAt))
            if quiet >= DoubaoTrajectory.staleAfter {
                let minutes = max(1, Int(quiet / 60))
                status = .running
                detail = "已 \(minutes) 分钟无新记录，状态未知"
                sourceEvent = "DoubaoSilent"
            } else {
                status = .running
                detail = record.stage == .receiving ? "正在回复" : "已收到你的请求，正在处理"
                sourceEvent = "DoubaoTurn"
            }
        case .finished:
            status = .completed
            detail = "本轮响应已结束"
            sourceEvent = "DoubaoStop"
        case .cancelled:
            status = .cancelled
            detail = "本轮响应已中断"
            sourceEvent = "DoubaoCancel"
        case .failed:
            status = .failed
            detail = "本轮响应发生错误，请查看原应用"
            sourceEvent = "DoubaoError"
        case .unknownEnded:
            status = .cancelled
            detail = "已停止跟踪 · 状态未知"
            sourceEvent = "DoubaoAbandoned"
        }

        return AgentEvent(
            type: "upsert",
            id: IdentityDigest.uuid(namespace: "doubao-task-v1", components: [sessionID, turnID]),
            agent: kind.displayName,
            title: "豆包 Agent 会话",
            status: status,
            detail: detail,
            model: model,
            requiresApproval: false,
            colorHex: kind.colorHex,
            createdAt: record.lastActivityAt,
            sourceEvent: sourceEvent,
            sessionID: sessionID,
            turnID: turnID
        )
    }

    // MARK: - Scalar Helpers

    private static func stringValue(_ raw: Any?) -> String? {
        switch raw {
        case let s as String: return s
        case let n as NSNumber where CFGetTypeID(n) != CFBooleanGetTypeID(): return n.stringValue
        default: return nil
        }
    }

    private static func intValue(_ raw: Any?) -> Int? {
        switch raw {
        case let i as Int: return i
        case let n as NSNumber where CFGetTypeID(n) != CFBooleanGetTypeID(): return n.intValue
        case let s as String: return Int(s.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }

    private static func optionalBoolFlag(_ raw: Any?) -> Bool? {
        switch raw {
        case let b as Bool: return b
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue }
            return n.intValue != 0
        case let s as String:
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmed == "1" || trimmed == "true" { return true }
            if trimmed == "0" || trimmed == "false" { return false }
            return nil
        default:
            return nil
        }
    }

    private static func boolFlag(_ raw: Any?) -> Bool {
        optionalBoolFlag(raw) == true
    }

    private static func sanitizeIdentifier(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 96,
              trimmed.unicodeScalars.allSatisfy({ $0.isASCII && ($0.value >= 0x2D && $0.value <= 0x7A) && $0 != "/" && $0 != "\\" }) else {
            return nil
        }
        return trimmed
    }

    private static func sanitizeModelName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.count <= 48 else { return nil }
        let lower = cleaned.lowercased()
        if lower == "undefined" || lower == "null" || cleaned == "快速" { return nil }
        return cleaned
    }
}

/// Stateful incremental tail tracker for Doubao 2.40+ frontend logs.
/// Keeps only per-file byte cursors and coarse turn metadata, never content.
public struct DoubaoFrontendLogTracker: Sendable {
    private var offsets: [String: off_t] = [:]
    private var sessions: [String: DoubaoFrontendLog.SessionRecord] = [:]
    private struct PendingSession: Sendable {
        var isAgentMode: Bool
        var modelName: String?
        var startedAt: Date
        var lastActivityAt: Date
    }
    private var pendingSessions: [String: PendingSession] = [:]
    private var seen: [String: String] = [:]

    public init() {}

    public mutating func poll(
        directory: URL = DoubaoFrontendLog.defaultDirectory,
        suppressedConversations: Set<String> = [],
        now: Date = Date()
    ) -> [AgentEvent] {
        let descriptors = DoubaoFrontendLog.relevantLogFiles(in: directory, now: now)
        let activePaths = Set(descriptors.map(\.url.path))
        offsets = offsets.filter { activePaths.contains($0.key) }

        for descriptor in descriptors {
            for line in readNewLines(descriptor.url) {
                guard let parsed = DoubaoFrontendLog.parseLine(line, descriptor: descriptor, fallbackNow: now) else {
                    continue
                }
                ingest(parsed)
            }
        }

        pruneSessions(now: now)

        // Group Agent-mode turns by conversation_id and take the newest turn per conversation.
        let agentRecords = sessions.values.filter(\.isAgentMode)
        var latestByConversation: [String: DoubaoFrontendLog.SessionRecord] = [:]
        for record in agentRecords {
            if let existing = latestByConversation[record.conversationID] {
                if record.lastActivityAt > existing.lastActivityAt ||
                    (record.lastActivityAt == existing.lastActivityAt && record.startedAt > existing.startedAt) {
                    latestByConversation[record.conversationID] = record
                }
            } else {
                latestByConversation[record.conversationID] = record
            }
        }

        let ordered = latestByConversation.values
            .sorted { lhs, rhs in
                if lhs.lastActivityAt != rhs.lastActivityAt { return lhs.lastActivityAt > rhs.lastActivityAt }
                return lhs.conversationID < rhs.conversationID
            }
            .prefix(DoubaoTrajectory.trackedSessionLimit)

        var changed: [AgentEvent] = []
        var aliveConversations: Set<String> = []
        for record in ordered {
            aliveConversations.insert(record.conversationID)
            let quiet = max(0, now.timeIntervalSince(record.lastActivityAt))
            let cap = Int(DoubaoTrajectory.abandonAfter / 60)
            let quietBucket = record.stage.isTerminal ? 0 : min(Int(quiet / 60), cap)
            let signature = "\(record.chatSessionID):\(record.stage.rawValue):"
                + "\(record.modelName ?? ""):\(record.lastActivityAt.timeIntervalSince1970):\(quietBucket)"
            guard seen[record.conversationID] != signature else { continue }
            // Cold launch guard: remember historical turns silently, never resurrect them.
            if seen[record.conversationID] == nil && quiet > DoubaoTrajectory.adoptAfter {
                seen[record.conversationID] = signature
                continue
            }
            // If a local trajectory.jsonl is actively owning this conversation, avoid emitting a duplicate row.
            if suppressedConversations.contains(record.conversationID) {
                seen[record.conversationID] = signature
                continue
            }
            seen[record.conversationID] = signature
            changed.append(DoubaoFrontendLog.event(for: record, now: now))
        }
        seen = seen.filter { aliveConversations.contains($0.key) }
        return changed
    }

    private mutating func ingest(_ parsed: DoubaoFrontendLog.ParsedLine) {
        let key = parsed.chatSessionID
        if var existing = sessions[key] {
            if parsed.isAgentModeSignal { existing.isAgentMode = true }
            if let model = parsed.modelName { existing.modelName = model }
            if parsed.timestamp > existing.lastActivityAt { existing.lastActivityAt = parsed.timestamp }
            if parsed.timestamp < existing.startedAt { existing.startedAt = parsed.timestamp }
            applyStageTransition(parsed, to: &existing)
            sessions[key] = existing
        } else {
            guard let conversationID = parsed.conversationID else {
                // New conversations emit `on_message_session_start` / `on_message_sending_start`
                // with `conversation_id: ""` ~0.5s before `on_message_sending_end` supplies the ID.
                var pending = pendingSessions[key] ?? PendingSession(
                    isAgentMode: parsed.isAgentModeSignal,
                    modelName: parsed.modelName,
                    startedAt: parsed.timestamp,
                    lastActivityAt: parsed.timestamp
                )
                if parsed.isAgentModeSignal { pending.isAgentMode = true }
                if let model = parsed.modelName { pending.modelName = model }
                if parsed.timestamp < pending.startedAt { pending.startedAt = parsed.timestamp }
                if parsed.timestamp > pending.lastActivityAt { pending.lastActivityAt = parsed.timestamp }
                pendingSessions[key] = pending
                return
            }
            let pending = pendingSessions.removeValue(forKey: key)
            var created = DoubaoFrontendLog.SessionRecord(
                conversationID: conversationID,
                chatSessionID: key,
                isAgentMode: parsed.isAgentModeSignal || (pending?.isAgentMode ?? false),
                modelName: parsed.modelName ?? pending?.modelName,
                startedAt: min(parsed.timestamp, pending?.startedAt ?? parsed.timestamp),
                lastActivityAt: max(parsed.timestamp, pending?.lastActivityAt ?? parsed.timestamp),
                stage: .sending
            )
            applyStageTransition(parsed, to: &created)
            sessions[key] = created
        }
    }

    private func applyStageTransition(_ parsed: DoubaoFrontendLog.ParsedLine, to record: inout DoubaoFrontendLog.SessionRecord) {
        switch parsed.eventName {
        case "on_message_session_start", "on_message_sending_start", "on_message_sending_end":
            if !record.stage.isTerminal && record.stage != .receiving {
                record.stage = .sending
            }
        case "on_batch_message_receiving_start", "on_message_receiving_start", "on_batch_message_receiving_first_update",
             "on_message_receiving_update", "on_message_receiving_end", "on_batch_message_receiving_end":
            if !record.stage.isTerminal {
                record.stage = .receiving
            }
        case "on_message_session_end":
            if parsed.cancelled {
                record.stage = .cancelled
            } else if parsed.agentError || parsed.hasNonEmptyError {
                record.stage = .failed
            } else if parsed.sessionSuccess == true {
                record.stage = .finished
            } else {
                record.stage = .unknownEnded
            }
        default:
            break
        }
    }

    private mutating func pruneSessions(now: Date) {
        let cutoff = now.addingTimeInterval(-86_400)
        sessions = sessions.filter { $0.value.lastActivityAt >= cutoff }
        pendingSessions = pendingSessions.filter { $0.value.lastActivityAt >= cutoff }
        if sessions.count > DoubaoFrontendLog.maxRetainedSessions {
            let keepKeys = Set(
                sessions.values
                    .sorted { $0.lastActivityAt > $1.lastActivityAt }
                    .prefix(DoubaoFrontendLog.maxRetainedSessions)
                    .map(\.chatSessionID)
            )
            sessions = sessions.filter { keepKeys.contains($0.key) }
        }
        if pendingSessions.count > 32 {
            let keepPending = Set(
                pendingSessions
                    .sorted { $0.value.lastActivityAt > $1.value.lastActivityAt }
                    .prefix(32)
                    .map(\.key)
            )
            pendingSessions = pendingSessions.filter { keepPending.contains($0.key) }
        }
    }

    private mutating func readNewLines(_ url: URL) -> [String] {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return [] }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid() else {
            return []
        }

        let isFirstLook = offsets[url.path] == nil
        var offset = offsets[url.path] ?? max(0, info.st_size - DoubaoFrontendLog.initialTailBytes)
        if info.st_size < offset { offset = 0 }
        guard info.st_size > offset else {
            offsets[url.path] = offset
            return []
        }

        let length = Int(min(info.st_size - offset, DoubaoFrontendLog.maxReadBytesPerPoll))
        var data = Data(count: length)
        let bytesRead = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, length, offset) }
        guard bytesRead > 0 else { return [] }

        var slice = data[0..<bytesRead]
        var consumedBase = offset
        // If our initial tail read landed mid-line, drop the leading partial fragment.
        if isFirstLook && offset > 0 {
            guard let firstNewline = slice.firstIndex(of: 0x0A) else {
                offsets[url.path] = offset + off_t(bytesRead)
                return []
            }
            let afterFirst = slice.index(after: firstNewline)
            consumedBase += off_t(slice.distance(from: slice.startIndex, to: afterFirst))
            slice = slice[afterFirst...]
        }
        // Keep any trailing incomplete line until a newline arrives on a later poll.
        guard let lastNewline = slice.lastIndex(of: 0x0A) else {
            if isFirstLook && offset > 0 {
                offsets[url.path] = consumedBase
            }
            return []
        }
        let body = slice[slice.startIndex..<lastNewline]
        let advanced = slice.distance(from: slice.startIndex, to: slice.index(after: lastNewline))
        offsets[url.path] = consumedBase + off_t(advanced)

        return String(decoding: body, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
    }
}
