import Foundation
import SQLite3

/// Read-only observer for Google Antigravity (App 2.0, IDE, and CLI).
///
/// Why local SQLite polling instead of `hooks.json`:
///   Antigravity's `PreToolUse` hook contract requires returning an explicit
///   permission decision (`allow`, `deny`, `ask`, `force_ask`), which would
///   override the user's own permission policy. Reading Antigravity's local
///   metadata stores keeps the island strictly read-only and works out of the
///   box without modifying `~/.gemini/config/hooks.json`.
///
/// Hard limits, deliberately not worked around:
///   - From `conversation_summaries.db`: only `conversation_id`, `status`,
///     `step_count`, `killed`, `last_user_input_time`, `last_modified_time` on
///     top-level conversations (`parent_conversation_id = '' AND nesting_depth = 0`).
///     `preview`, `workspace_uris` and `raw_summary` are never queried.
///   - From `conversations/<id>.db`: only integer columns `idx`, `step_type`,
///     `status` from `steps`. Step blobs (`step_payload`, `metadata`,
///     `permissions`, `error_details`) are never read.
///   - From `brain/<id>/.system_generated/logs/transcript.jsonl`: only
///     `step_index`, `type`, `model` and `tool_calls[].name` (immediately
///     classified via `ToolStep.label(for:)`). Prompt text, replies, thinking,
///     file paths and tool arguments are never read, stored or logged.
///   - Nothing is written back: approval and replies happen in Antigravity.
public enum AntigravityActivity {

    public static var defaultRoots: [URL] {
        defaultRoots(home: FileManager.default.homeDirectoryForCurrentUser)
    }

    /// External host directories whose immediate subdirectories act as isolated
    /// Antigravity `--app-data-dir` roots (such as Orca's `agy-sessions/<hash>`).
    public static func defaultSessionContainers(
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [URL] {
        [
            home.appendingPathComponent("Library/Application Support/orca/agy-sessions", isDirectory: true)
        ]
    }

    /// Dynamically discovers recently active isolated Antigravity app-data roots
    /// under external host containers (metadata-only `stat`, symlinks rejected).
    public static func discoverSessionRoots(
        in containers: [URL] = defaultSessionContainers(),
        limit: Int? = 16
    ) -> [URL] {
        let fm = FileManager.default
        var discovered: [(url: URL, activityAt: Date)] = []
        for container in containers {
            guard fm.fileExists(atPath: container.path),
                  let cFlags = try? container.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  cFlags.isDirectory == true, cFlags.isSymbolicLink != true,
                  let children = try? fm.contentsOfDirectory(
                      at: container,
                      includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey],
                      options: [.skipsHiddenFiles]
                  ) else { continue }
            for child in children {
                guard let flags = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]),
                      flags.isDirectory == true, flags.isSymbolicLink != true else { continue }
                let summaryDB = child.appendingPathComponent("conversation_summaries.db")
                let brainDir = child.appendingPathComponent("brain", isDirectory: true)
                let hasSummary = fm.fileExists(atPath: summaryDB.path)
                let hasBrain = fm.fileExists(atPath: brainDir.path)
                guard hasSummary || hasBrain else { continue }
                var newest = flags.contentModificationDate ?? .distantPast
                for probe in [
                    summaryDB,
                    URL(fileURLWithPath: summaryDB.path + "-wal"),
                    child.appendingPathComponent("conversations", isDirectory: true),
                    brainDir
                ] {
                    if let mtime = (try? probe.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                       mtime > newest {
                        newest = mtime
                    }
                }
                discovered.append((child, newest))
            }
        }
        discovered.sort { lhs, rhs in
            if lhs.activityAt != rhs.activityAt { return lhs.activityAt > rhs.activityAt }
            return lhs.url.path < rhs.url.path
        }
        if let limit {
            return Array(discovered.prefix(limit).map(\.url))
        }
        return discovered.map(\.url)
    }

    public static func defaultRoots(home: URL) -> [URL] {
        let gemini = home.appendingPathComponent(".gemini", isDirectory: true)
        let standard = ["antigravity", "antigravity-ide", "antigravity-cli"].map {
            gemini.appendingPathComponent($0, isDirectory: true)
        }
        let hosted = discoverSessionRoots(in: defaultSessionContainers(home: home), limit: 16)
        return standard + hosted
    }

    public static let adoptAfter: TimeInterval = 600
    public static let staleAfter: TimeInterval = 240
    public static let abandonAfter: TimeInterval = 1_200
    public static let trackedSessionLimit = 5
    static let maxTranscriptTailBytes = 512 * 1024

    public struct StepRecord: Sendable, Equatable {
        public let idx: Int
        public let stepType: Int
        public let status: Int

        public init(idx: Int, stepType: Int, status: Int) {
            self.idx = idx
            self.stepType = stepType
            self.status = status
        }
    }

    public struct Observation: Sendable, Equatable {
        public let conversationID: String
        public let turnKey: String
        public let runStatus: String
        public let killed: Bool
        public let lastModifiedAt: Date
        public let userInputAt: Date?
        public let liveActivityAt: Date?
        public let userStepIdx: Int
        public let steps: [StepRecord]
        public let toolNamesByStep: [Int: String]
        public let modelName: String?

        public var lastActivityAt: Date {
            max(max(lastModifiedAt, userInputAt ?? .distantPast), liveActivityAt ?? .distantPast)
        }

        public init(
            conversationID: String,
            turnKey: String,
            runStatus: String,
            killed: Bool,
            lastModifiedAt: Date,
            userInputAt: Date?,
            liveActivityAt: Date? = nil,
            userStepIdx: Int,
            steps: [StepRecord],
            toolNamesByStep: [Int: String] = [:],
            modelName: String? = nil
        ) {
            self.conversationID = conversationID
            self.turnKey = turnKey
            self.runStatus = runStatus
            self.killed = killed
            self.lastModifiedAt = lastModifiedAt
            self.userInputAt = userInputAt
            self.liveActivityAt = liveActivityAt
            self.userStepIdx = userStepIdx
            self.steps = steps
            self.toolNamesByStep = toolNamesByStep
            self.modelName = modelName
        }
    }

    public enum Phase: Sendable, Equatable {
        case running(detail: String)
        case waiting(askingQuestion: Bool)
        case finished
        case failed
        case cancelled
        case unknown(quiet: TimeInterval)

        public var status: AgentTaskStatus {
            switch self {
            case .running, .unknown: return .running
            case .waiting: return .waiting
            case .finished: return .completed
            case .failed: return .failed
            case .cancelled: return .cancelled
            }
        }

        public var requiresApproval: Bool {
            if case .waiting = self { return true }
            return false
        }

        public var detail: String {
            switch self {
            case .running(let detail):
                return detail
            case .waiting(let asking):
                return asking ? "Antigravity 等你回答 · 请回应用处理" : "Antigravity 等你批准 · 请回应用处理"
            case .finished:
                return "本轮响应已结束"
            case .failed:
                return "本轮响应发生错误，请查看原应用"
            case .cancelled:
                return "本轮响应已中断"
            case .unknown(let quiet):
                let minutes = max(1, Int(quiet / 60))
                return "已 \(minutes) 分钟无新记录，状态未知"
            }
        }

        public var sourceEvent: String {
            switch self {
            case .running: return "AntigravityTurn"
            case .waiting: return "AntigravityWaiting"
            case .finished: return "AntigravityStop"
            case .failed: return "AntigravityFailed"
            case .cancelled: return "AntigravityCancelled"
            case .unknown: return "AntigravitySilent"
            }
        }
    }

    // MARK: - Timestamp & Identifier Validation

    private static let safeIDScalars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
    private static let safeModelScalars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._- ")

    static func isValidConversationID(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 128 else { return false }
        return value.unicodeScalars.allSatisfy { safeIDScalars.contains($0) }
    }

    static func cleanModelName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 64,
              trimmed.unicodeScalars.allSatisfy({ safeModelScalars.contains($0) }) else { return nil }
        return trimmed
    }

    /// Parses Go/SQLite RFC 3339 timestamps such as
    /// `2026-11-30 00:35:48.548398+00:00` or `2026-11-30T00:35:48Z`.
    /// Rejects Go's zero time (`0001-01-01 ...`).
    public static func parseTimestamp(_ raw: String) -> Date? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let bytes = Array(text.utf8)
        guard bytes.count >= 20 else { return nil }
        func digits(_ start: Int, _ count: Int) -> Int? {
            guard start + count <= bytes.count else { return nil }
            var value = 0
            for index in start..<(start + count) {
                let byte = bytes[index]
                guard byte >= 48 && byte <= 57 else { return nil }
                value = value * 10 + Int(byte - 48)
            }
            return value
        }
        guard bytes[4] == 45, bytes[7] == 45,
              (bytes[10] == 84 || bytes[10] == 116 || bytes[10] == 32),
              bytes[13] == 58, bytes[16] == 58,
              let year = digits(0, 4), year >= 2000,
              let month = digits(5, 2), (1...12).contains(month),
              let day = digits(8, 2), (1...31).contains(day),
              let hour = digits(11, 2), (0...23).contains(hour),
              let minute = digits(14, 2), (0...59).contains(minute),
              let second = digits(17, 2), (0...60).contains(second) else { return nil }
        var cursor = 19
        var fraction: Double = 0
        if cursor < bytes.count && bytes[cursor] == 46 {
            cursor += 1
            let fracStart = cursor
            var scale = 0.1
            while cursor < bytes.count && bytes[cursor] >= 48 && bytes[cursor] <= 57 {
                if cursor - fracStart < 9 {
                    fraction += Double(bytes[cursor] - 48) * scale
                    scale *= 0.1
                }
                cursor += 1
            }
            guard cursor > fracStart else { return nil }
        }
        // Optional space before timezone in some SQLite formats.
        if cursor < bytes.count && bytes[cursor] == 32 { cursor += 1 }
        var offsetSeconds = 0
        if cursor == bytes.count - 1 && (bytes[cursor] == 90 || bytes[cursor] == 122) {
            offsetSeconds = 0
        } else if cursor < bytes.count && (bytes[cursor] == 43 || bytes[cursor] == 45) {
            let sign = bytes[cursor] == 45 ? -1 : 1
            cursor += 1
            guard let tzHour = digits(cursor, 2), (0...23).contains(tzHour) else { return nil }
            cursor += 2
            if cursor < bytes.count && bytes[cursor] == 58 { cursor += 1 }
            let tzMinute: Int
            if cursor + 2 == bytes.count, let mins = digits(cursor, 2), (0...59).contains(mins) {
                tzMinute = mins
            } else if cursor == bytes.count {
                tzMinute = 0
            } else {
                return nil
            }
            offsetSeconds = sign * (tzHour * 3600 + tzMinute * 60)
        } else {
            return nil
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second
        guard let base = calendar.date(from: components) else { return nil }
        return base.addingTimeInterval(fraction - Double(offsetSeconds))
    }

    private static func isSafeRegularFile(_ url: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path),
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true,
              (try? url.deletingLastPathComponent().resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink != true else {
            return false
        }
        return true
    }

    // MARK: - SQLite & Transcript Metadata Readers

    struct SummaryRow: Sendable {
        let root: URL
        let conversationID: String
        let runStatus: String
        let stepCount: Int
        let killed: Bool
        let userInputAt: Date?
        let lastModifiedAt: Date
    }

    static func conversationDBURL(root: URL, conversationID: String) -> URL {
        root.appendingPathComponent("conversations", isDirectory: true)
            .appendingPathComponent(conversationID + ".db")
    }

    private static func isClosedWithoutWAL(_ dbURL: URL) -> Bool {
        !FileManager.default.fileExists(atPath: dbURL.path + "-wal")
            && !FileManager.default.fileExists(atPath: dbURL.path + "-shm")
    }

    private static func sqliteReadOnlyURI(for dbURL: URL) -> String {
        let escaped = dbURL.path
            .replacingOccurrences(of: "%", with: "%25")
            .replacingOccurrences(of: "?", with: "%3F")
            .replacingOccurrences(of: "#", with: "%23")
        return "file:\(escaped)?mode=ro&immutable=1"
    }

    enum SQLiteReadOpenResult {
        case opened(connection: OpaquePointer, statement: OpaquePointer)
        case transientFailure
        case unavailable
    }

    static func openReadOnlyDatabaseResult(
        at dbURL: URL,
        probeSQL: String
    ) -> SQLiteReadOpenResult {
        func openAndPrepare(target: String, flags: Int32) -> (OpaquePointer, OpaquePointer)? {
            var connection: OpaquePointer?
            let openStatus = sqlite3_open_v2(target, &connection, flags, nil)
            guard openStatus == SQLITE_OK, let conn = connection else {
                if let connection { sqlite3_close(connection) }
                return nil
            }
            sqlite3_busy_timeout(conn, 250)
            var statement: OpaquePointer?
            let prepStatus = sqlite3_prepare_v2(conn, probeSQL, -1, &statement, nil)
            if prepStatus == SQLITE_OK, let stmt = statement {
                return (conn, stmt)
            }
            if let statement { sqlite3_finalize(statement) }
            sqlite3_close(conn)
            return nil
        }

        var connection: OpaquePointer?
        let baseFlags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        let openStatus = sqlite3_open_v2(dbURL.path, &connection, baseFlags, nil)
        guard openStatus == SQLITE_OK, let conn = connection else {
            if let connection { sqlite3_close(connection) }
            if openStatus == SQLITE_BUSY || openStatus == SQLITE_LOCKED {
                return .transientFailure
            }
            return .unavailable
        }
        sqlite3_busy_timeout(conn, 250)
        var statement: OpaquePointer?
        let prepStatus = sqlite3_prepare_v2(conn, probeSQL, -1, &statement, nil)
        if prepStatus == SQLITE_OK, let stmt = statement {
            return .opened(connection: conn, statement: stmt)
        }
        if let statement { sqlite3_finalize(statement) }
        sqlite3_close(conn)

        // Closed WAL databases with no -shm/-wal fail SQLITE_OPEN_READONLY with SQLITE_CANTOPEN/SQLITE_READONLY.
        // Only fall back to immutable=1 when both -wal and -shm are absent so live WAL frames are never skipped.
        if (prepStatus == SQLITE_CANTOPEN || prepStatus == SQLITE_READONLY),
           isClosedWithoutWAL(dbURL),
           let fallback = openAndPrepare(
               target: sqliteReadOnlyURI(for: dbURL),
               flags: baseFlags | SQLITE_OPEN_URI
           ) {
            return .opened(connection: fallback.0, statement: fallback.1)
        }
        if prepStatus == SQLITE_BUSY || prepStatus == SQLITE_LOCKED || prepStatus == SQLITE_CANTOPEN || prepStatus == SQLITE_READONLY {
            return .transientFailure
        }
        return .unavailable
    }

    private static func openReadOnlyDatabase(
        at dbURL: URL,
        probeSQL: String
    ) -> (connection: OpaquePointer, statement: OpaquePointer)? {
        if case .opened(let conn, let stmt) = openReadOnlyDatabaseResult(at: dbURL, probeSQL: probeSQL) {
            return (conn, stmt)
        }
        return nil
    }

    static func transcriptURL(root: URL, conversationID: String) -> URL {
        root.appendingPathComponent("brain", isDirectory: true)
            .appendingPathComponent(conversationID, isDirectory: true)
            .appendingPathComponent(".system_generated/logs/transcript.jsonl")
    }

    /// Reads modification timestamps of active step/transcript files (metadata only,
    /// no content) so a running turn whose `conversation_summaries.last_modified_time`
    /// lags behind live WAL writes is not misclassified as silent.
    static func liveFileActivityDate(root: URL, conversationID: String, now: Date) -> Date? {
        let dbURL = conversationDBURL(root: root, conversationID: conversationID)
        let walURL = URL(fileURLWithPath: dbURL.path + "-wal")
        let logURL = transcriptURL(root: root, conversationID: conversationID)
        let maxAllowed = now.addingTimeInterval(5)
        var newest: Date?
        for url in [dbURL, walURL, logURL] {
            guard isSafeRegularFile(url),
                  let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                  mtime <= maxAllowed else { continue }
            if let existing = newest {
                if mtime > existing { newest = mtime }
            } else {
                newest = mtime
            }
        }
        return newest
    }

    static func recentSummaries(in root: URL, limit: Int = 6, pinnedIDs: [String] = []) -> [SummaryRow] {
        guard (try? root.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink != true else { return [] }
        let dbURL = root.appendingPathComponent("conversation_summaries.db")
        guard isSafeRegularFile(dbURL) else { return [] }
        let validPinned = pinnedIDs.filter { isValidConversationID($0) }.prefix(8)
        let pinnedClause: String
        if validPinned.isEmpty {
            pinnedClause = ""
        } else {
            let placeholders = Array(repeating: "?", count: validPinned.count).joined(separator: ", ")
            pinnedClause = """
            UNION
            SELECT conversation_id, status, step_count, killed, last_user_input_time, last_modified_time
            FROM conversation_summaries
            WHERE parent_conversation_id = '' AND nesting_depth = 0
              AND status != ''
              AND conversation_id IN (\(placeholders))
            """
        }
        // Fetch the most recently modified top-level conversations (excluding empty-status
        // cross-root summary stubs such as Orca's mirrored rows), actively running ones
        // whose `last_modified_time` lags behind live WAL writes, and already-tracked
        // conversations so a turn transitioning to IDLE before summary timestamps catch up
        // is never evicted before emitting its completion event.
        let sql = """
        SELECT conversation_id, status, step_count, killed, last_user_input_time, last_modified_time
        FROM (
            SELECT conversation_id, status, step_count, killed, last_user_input_time, last_modified_time
            FROM conversation_summaries
            WHERE parent_conversation_id = '' AND nesting_depth = 0
              AND status != ''
            ORDER BY last_modified_time DESC
            LIMIT ?
        )
        UNION
        SELECT conversation_id, status, step_count, killed, last_user_input_time, last_modified_time
        FROM (
            SELECT conversation_id, status, step_count, killed, last_user_input_time, last_modified_time
            FROM conversation_summaries
            WHERE parent_conversation_id = '' AND nesting_depth = 0
              AND status = 'CASCADE_RUN_STATUS_RUNNING'
            ORDER BY last_modified_time DESC
            LIMIT ?
        )
        \(pinnedClause)
        ORDER BY last_modified_time DESC
        """
        guard let opened = openReadOnlyDatabase(at: dbURL, probeSQL: sql) else { return [] }
        let connection = opened.connection
        let query = opened.statement
        defer {
            sqlite3_finalize(query)
            sqlite3_close(connection)
        }
        sqlite3_bind_int(query, 1, Int32(limit))
        sqlite3_bind_int(query, 2, Int32(limit))
        let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, pinnedID) in validPinned.enumerated() {
            sqlite3_bind_text(query, Int32(3 + offset), pinnedID, -1, sqliteTransient)
        }
        var rows: [SummaryRow] = []
        var seenIDs: Set<String> = []
        while sqlite3_step(query) == SQLITE_ROW {
            guard let idPtr = sqlite3_column_text(query, 0),
                  let modPtr = sqlite3_column_text(query, 5) else { continue }
            let id = String(cString: idPtr)
            guard isValidConversationID(id),
                  seenIDs.insert(id).inserted,
                  let lastModifiedAt = parseTimestamp(String(cString: modPtr)) else { continue }
            let status = sqlite3_column_text(query, 1).map { String(cString: $0) } ?? ""
            let stepCount = Int(sqlite3_column_int(query, 2))
            let killed = sqlite3_column_int(query, 3) != 0
            let userInputAt = sqlite3_column_text(query, 4).flatMap { parseTimestamp(String(cString: $0)) }
            rows.append(SummaryRow(
                root: root,
                conversationID: id,
                runStatus: status,
                stepCount: stepCount,
                killed: killed,
                userInputAt: userInputAt,
                lastModifiedAt: lastModifiedAt
            ))
        }
        return rows
    }

    enum StepsReadResult: Sendable {
        case loaded(userStepIdx: Int, steps: [StepRecord])
        case missing
        case unreadable
    }

    static func readCurrentTurnSteps(root: URL, conversationID: String) -> StepsReadResult {
        let dbURL = conversationDBURL(root: root, conversationID: conversationID)
        guard FileManager.default.fileExists(atPath: dbURL.path) else { return .missing }
        guard isSafeRegularFile(dbURL) else { return .unreadable }
        guard let opened = openReadOnlyDatabase(
            at: dbURL,
            probeSQL: "SELECT MAX(idx) FROM steps WHERE step_type IN (3, 14)"
        ) else {
            return .unreadable
        }
        let connection = opened.connection
        let userQuery = opened.statement
        defer {
            sqlite3_finalize(userQuery)
            sqlite3_close(connection)
        }

        guard sqlite3_step(userQuery) == SQLITE_ROW,
              sqlite3_column_type(userQuery, 0) != SQLITE_NULL else { return .unreadable }
        let userStepIdx = Int(sqlite3_column_int(userQuery, 0))

        var stepQuery: OpaquePointer?
        guard sqlite3_prepare_v2(
            connection,
            "SELECT idx, step_type, status FROM steps WHERE idx > ? ORDER BY idx ASC LIMIT 2048",
            -1, &stepQuery, nil
        ) == SQLITE_OK else { return .unreadable }
        defer { sqlite3_finalize(stepQuery) }
        sqlite3_bind_int(stepQuery, 1, Int32(userStepIdx))
        var steps: [StepRecord] = []
        while sqlite3_step(stepQuery) == SQLITE_ROW {
            steps.append(StepRecord(
                idx: Int(sqlite3_column_int(stepQuery, 0)),
                stepType: Int(sqlite3_column_int(stepQuery, 1)),
                status: Int(sqlite3_column_int(stepQuery, 2))
            ))
        }
        return .loaded(userStepIdx: userStepIdx, steps: steps)
    }

    /// Reads only `step_index`, `created_at`, `type`, `model` and `tool_calls[].name`
    /// from the tail of `transcript.jsonl` to classify `GENERIC` tool steps and obtain
    /// the current turn's newest step timestamp.
    static func readTranscriptMetadata(root: URL, conversationID: String, after stepIdx: Int) -> (tools: [Int: String], model: String?, latestStepAt: Date?) {
        let url = transcriptURL(root: root, conversationID: conversationID)
        guard isSafeRegularFile(url),
              let handle = FileHandle(forReadingAtPath: url.path) else { return ([:], nil, nil) }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        guard size > 0 else { return ([:], nil, nil) }
        var start = UInt64(max(0, Int(size) - maxTranscriptTailBytes))
        guard (try? handle.seek(toOffset: start)) != nil,
              var bytes = try? handle.read(upToCount: Int(size - start)), !bytes.isEmpty else { return ([:], nil, nil) }
        if start > 0, let firstNewline = bytes.firstIndex(of: 0x0A) {
            start += UInt64(bytes.distance(from: bytes.startIndex, to: firstNewline)) + 1
            bytes = Data(bytes[bytes.index(after: firstNewline)...])
        }
        if let lastNewline = bytes.lastIndex(of: 0x0A) {
            bytes = Data(bytes[...lastNewline])
        } else {
            return ([:], nil, nil)
        }
        guard let text = String(data: bytes, encoding: .utf8) else { return ([:], nil, nil) }
        var tools: [Int: String] = [:]
        var latestModel: String?
        var latestStepAt: Date?
        for piece in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let rowData = String(piece).data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: rowData) as? [String: Any],
                  let idx = object["step_index"] as? Int,
                  idx >= stepIdx else { continue }
            if let createdRaw = object["created_at"] as? String,
               let createdAt = parseTimestamp(createdRaw) {
                if let existing = latestStepAt {
                    if createdAt > existing { latestStepAt = createdAt }
                } else {
                    latestStepAt = createdAt
                }
            }
            guard object["type"] as? String == "PLANNER_RESPONSE" else { continue }
            if let model = cleanModelName(object["model"] as? String) {
                latestModel = model
            }
            if let calls = object["tool_calls"] as? [[String: Any]] {
                for (offset, call) in calls.enumerated() {
                    if let name = call["name"] as? String, !name.isEmpty, name.utf8.count <= 64 {
                        tools[idx + 1 + offset] = name
                    }
                }
            }
        }
        return (tools, latestModel, latestStepAt)
    }

    static func resolveContentRoot(for summary: SummaryRow, fallbackRoots: [URL] = []) -> URL {
        if isSafeRegularFile(conversationDBURL(root: summary.root, conversationID: summary.conversationID)) {
            return summary.root
        }
        if let found = fallbackRoots.first(where: {
            isSafeRegularFile(conversationDBURL(root: $0, conversationID: summary.conversationID))
        }) {
            return found
        }
        return summary.root
    }

    static func effectiveActivityDate(for summary: SummaryRow, fallbackRoots: [URL] = [], now: Date) -> Date {
        var best = max(summary.lastModifiedAt, summary.userInputAt ?? .distantPast)
        if summary.runStatus == "CASCADE_RUN_STATUS_RUNNING" {
            let contentRoot = resolveContentRoot(for: summary, fallbackRoots: fallbackRoots)
            if let liveMtime = liveFileActivityDate(root: contentRoot, conversationID: summary.conversationID, now: now) {
                best = max(best, liveMtime)
            }
        }
        return best
    }

    static func observation(from summary: SummaryRow, fallbackRoots: [URL] = [], now: Date = Date()) -> Observation? {
        let contentRoot = resolveContentRoot(for: summary, fallbackRoots: fallbackRoots)

        switch readCurrentTurnSteps(root: contentRoot, conversationID: summary.conversationID) {
        case .loaded(let userStepIdx, let steps):
            let meta = readTranscriptMetadata(
                root: contentRoot,
                conversationID: summary.conversationID,
                after: userStepIdx
            )
            let maxAllowed = now.addingTimeInterval(5)
            var liveAt: Date?
            if let stepAt = meta.latestStepAt, stepAt <= maxAllowed {
                liveAt = stepAt
            }
            let hasActiveStep = steps.last.map { [1, 2, 8, 9, 11].contains($0.status) } ?? false
            if summary.runStatus == "CASCADE_RUN_STATUS_RUNNING" || hasActiveStep,
               let fileMtime = liveFileActivityDate(root: contentRoot, conversationID: summary.conversationID, now: now) {
                liveAt = liveAt.map { max($0, fileMtime) } ?? fileMtime
            }
            return Observation(
                conversationID: summary.conversationID,
                turnKey: "step:\(userStepIdx)",
                runStatus: summary.runStatus,
                killed: summary.killed,
                lastModifiedAt: summary.lastModifiedAt,
                userInputAt: summary.userInputAt,
                liveActivityAt: liveAt,
                userStepIdx: userStepIdx,
                steps: steps,
                toolNamesByStep: meta.tools,
                modelName: meta.model
            )
        case .unreadable:
            return nil
        case .missing:
            // Only adopt an initial running turn before `conversations/<id>.db` appears on disk.
            guard summary.runStatus == "CASCADE_RUN_STATUS_RUNNING",
                  summary.stepCount <= 1,
                  let userAt = summary.userInputAt else { return nil }
            let fileMtime = liveFileActivityDate(root: contentRoot, conversationID: summary.conversationID, now: now)
            return Observation(
                conversationID: summary.conversationID,
                turnKey: "step:0",
                runStatus: summary.runStatus,
                killed: summary.killed,
                lastModifiedAt: summary.lastModifiedAt,
                userInputAt: userAt,
                liveActivityAt: fileMtime,
                userStepIdx: 0,
                steps: []
            )
        }
    }

    // MARK: - Tool Step & Lifecycle Mapping

    private static func stepTypeToolLabel(_ stepType: Int) -> String? {
        switch stepType {
        case 21, 28, 100, 112: return "执行命令"
        case 8, 13, 32, 47, 51, 52, 129: return "读取文件"
        case 5, 6, 86, 87, 92, 126, 128: return "编辑文件"
        case 7, 9, 25, 54, 60, 73, 84, 140: return "检索文件"
        case 33: return "搜索资料"
        case 31, 56, 61, 62, 63, 64, 66, 67, 68, 74, 75, 76, 77, 78, 79, 80, 88: return "读取网页"
        default: return nil
        }
    }

    public static func toolSteps(for observation: Observation) -> [ToolStep] {
        let anchorIndex = observation.steps.last?.idx ?? observation.userStepIdx
        var result: [ToolStep] = []
        for step in observation.steps {
            let label: String
            if step.stepType == 132 {
                let rawName = observation.toolNamesByStep[step.idx]
                if rawName == "update_focus" || rawName == "update_steps" { continue }
                label = ToolStep.label(for: rawName)
            } else if let mapped = stepTypeToolLabel(step.stepType) {
                label = mapped
            } else {
                continue
            }
            let state: ToolStep.State
            switch step.status {
            case 1, 2, 8, 9, 11: state = .running
            case 3: state = .returned
            case 7: state = .failed
            default: continue
            }
            let delta = Double(max(0, anchorIndex - step.idx)) * 0.001
            result.append(ToolStep(
                id: "agy_step_\(step.idx)",
                label: label,
                state: state,
                updatedAt: observation.lastActivityAt.addingTimeInterval(-delta)
            ))
        }
        return result
    }

    private static func runningDetail(for label: String) -> String {
        label == "工具调用" ? "正在调用工具" : "正在\(label)"
    }

    private static func returnedDetail(for label: String) -> String {
        label == "工具调用" ? "刚调用工具，正在继续" : "刚\(label)，正在继续"
    }

    public static func phase(of observation: Observation, now: Date) -> Phase {
        let quiet = max(0, now.timeIntervalSince(observation.lastActivityAt))
        if observation.killed || observation.runStatus == "CASCADE_RUN_STATUS_CANCELING" {
            return .cancelled
        }
        if observation.runStatus == "CASCADE_RUN_STATUS_IDLE" {
            guard let last = observation.steps.last else {
                return .unknown(quiet: quiet)
            }
            if last.status == 6 || last.status == 12 { return .cancelled }
            if last.stepType == 17 || last.status == 7 { return .failed }
            if last.status == 3 { return .finished }
            return quiet >= staleAfter ? .unknown(quiet: quiet) : .running(detail: "正在处理本轮请求")
        }
        guard observation.runStatus == "CASCADE_RUN_STATUS_RUNNING" else {
            return .unknown(quiet: quiet)
        }
        if quiet >= staleAfter {
            return .unknown(quiet: quiet)
        }
        let waitingSteps = observation.steps.filter {
            $0.status == 9 || ($0.stepType == 138 && [1, 2, 9].contains($0.status))
        }
        if !waitingSteps.isEmpty {
            let asking = waitingSteps.contains {
                $0.stepType == 138 || observation.toolNamesByStep[$0.idx] == "ask_question"
            }
            return .waiting(askingQuestion: asking)
        }
        let tools = toolSteps(for: observation)
        if let active = tools.last(where: { $0.state == .running }) {
            return .running(detail: runningDetail(for: active.label))
        }
        if let returned = tools.last(where: { $0.state != .running }) {
            return .running(detail: returnedDetail(for: returned.label))
        }
        return .running(detail: "已收到你的请求，正在处理")
    }

    // MARK: - Events

    public static func event(for observation: Observation, now: Date) -> AgentEvent {
        let phase = phase(of: observation, now: now)
        let sessionID = ConversationTitles.sessionKey(provider: .antigravity, rawID: observation.conversationID)
        let turnID = "t_" + IdentityDigest.digest(namespace: "antigravity-turn-v1", components: [sessionID, observation.turnKey])
        let kind = AgentKind.antigravity
        var event = AgentEvent(
            type: "upsert",
            id: IdentityDigest.uuid(namespace: "antigravity-task-v1", components: [sessionID, turnID]),
            agent: kind.displayName,
            title: "Antigravity 会话",
            status: phase.status,
            detail: phase.detail,
            model: observation.modelName ?? kind.defaultModel,
            requiresApproval: phase.requiresApproval,
            colorHex: kind.colorHex,
            createdAt: observation.lastActivityAt,
            sourceEvent: phase.sourceEvent,
            sessionID: sessionID,
            turnID: turnID
        )
        let steps = toolSteps(for: observation)
        if !steps.isEmpty { event.toolSteps = steps }
        return event
    }
}

/// Deduplicating poller for Antigravity local SQLite state across surfaces.
public struct AntigravityTracker: Sendable {
    private var seen: [String: String] = [:]
    private var lastTurnActivity: [String: (turnKey: String, lastActivityAt: Date)] = [:]

    public init() {}

    public mutating func poll(root: URL, now: Date = Date()) -> [AgentEvent] {
        poll(roots: [root], now: now)
    }

    public mutating func poll(roots: [URL] = AntigravityActivity.defaultRoots, now: Date = Date()) -> [AgentEvent] {
        let pinnedIDs = Array(lastTurnActivity.keys).sorted()
        var candidatesByID: [String: (row: AntigravityActivity.SummaryRow, effectiveAt: Date)] = [:]
        for root in roots {
            for row in AntigravityActivity.recentSummaries(in: root, pinnedIDs: pinnedIDs) {
                let effectiveAt = max(
                    AntigravityActivity.effectiveActivityDate(for: row, fallbackRoots: roots, now: now),
                    lastTurnActivity[row.conversationID]?.lastActivityAt ?? .distantPast
                )
                if let existing = candidatesByID[row.conversationID] {
                    if existing.effectiveAt > effectiveAt {
                        continue
                    }
                    if existing.effectiveAt == effectiveAt {
                        let existingRunning = existing.row.runStatus == "CASCADE_RUN_STATUS_RUNNING"
                        let candidateRunning = row.runStatus == "CASCADE_RUN_STATUS_RUNNING"
                        if existingRunning && !candidateRunning {
                            continue
                        }
                        if existingRunning == candidateRunning {
                            let existingHasDB = FileManager.default.fileExists(
                                atPath: AntigravityActivity.conversationDBURL(root: existing.row.root, conversationID: existing.row.conversationID).path
                            )
                            let candidateHasDB = FileManager.default.fileExists(
                                atPath: AntigravityActivity.conversationDBURL(root: row.root, conversationID: row.conversationID).path
                            )
                            if existingHasDB || !candidateHasDB {
                                continue
                            }
                        }
                    }
                }
                candidatesByID[row.conversationID] = (row, effectiveAt)
            }
        }
        let tracked = Array(
            candidatesByID.values
                .sorted { lhs, rhs in
                    if lhs.effectiveAt != rhs.effectiveAt {
                        return lhs.effectiveAt > rhs.effectiveAt
                    }
                    let lhsRunning = lhs.row.runStatus == "CASCADE_RUN_STATUS_RUNNING"
                    let rhsRunning = rhs.row.runStatus == "CASCADE_RUN_STATUS_RUNNING"
                    if lhsRunning != rhsRunning {
                        return lhsRunning
                    }
                    return lhs.row.conversationID < rhs.row.conversationID
                }
                .prefix(AntigravityActivity.trackedSessionLimit)
                .map(\.row)
        )
        var changed: [AgentEvent] = []
        var alive: Set<String> = []
        for summary in tracked {
            let key = summary.conversationID
            alive.insert(key)
            guard var observation = AntigravityActivity.observation(from: summary, fallbackRoots: roots, now: now) else { continue }
            let rawPhase = AntigravityActivity.phase(of: observation, now: now)
            // If the same turn transitions from running (with live WAL mtime) to a terminal state
            // before `conversation_summaries.last_modified_time` catches up, keep `createdAt`
            // monotonic so TaskStore never drops the completion event as older than the running row.
            if let prev = lastTurnActivity[key],
               prev.turnKey == observation.turnKey,
               observation.lastActivityAt < prev.lastActivityAt,
               rawPhase == .finished || rawPhase == .failed || rawPhase == .cancelled {
                observation = AntigravityActivity.Observation(
                    conversationID: observation.conversationID,
                    turnKey: observation.turnKey,
                    runStatus: observation.runStatus,
                    killed: observation.killed,
                    lastModifiedAt: observation.lastModifiedAt,
                    userInputAt: observation.userInputAt,
                    liveActivityAt: max(observation.liveActivityAt ?? .distantPast, prev.lastActivityAt),
                    userStepIdx: observation.userStepIdx,
                    steps: observation.steps,
                    toolNamesByStep: observation.toolNamesByStep,
                    modelName: observation.modelName
                )
            }
            let phase = AntigravityActivity.phase(of: observation, now: now)
            let quiet = max(0, now.timeIntervalSince(observation.lastActivityAt))
            let bucket: Int
            if case .unknown = phase {
                bucket = min(Int(quiet / 60), Int(AntigravityActivity.abandonAfter / 60))
            } else {
                bucket = 0
            }
            let steps = AntigravityActivity.toolSteps(for: observation)
            let stepSig = "\(steps.count):\(steps.filter { $0.state != .running }.count):\(steps.filter { $0.state == .failed }.count)"
            let signature = "\(observation.turnKey):\(phase.sourceEvent):\(phase.detail):\(observation.lastActivityAt.timeIntervalSince1970):\(stepSig):\(bucket)"
            guard seen[key] != signature else { continue }
            if seen[key] == nil && quiet > AntigravityActivity.adoptAfter {
                seen[key] = signature
                continue
            }
            seen[key] = signature
            lastTurnActivity[key] = (observation.turnKey, observation.lastActivityAt)
            changed.append(AntigravityActivity.event(for: observation, now: now))
        }
        seen = seen.filter { alive.contains($0.key) }
        lastTurnActivity = lastTurnActivity.filter { alive.contains($0.key) }
        return changed
    }
}
