import Darwin
import Foundation

/// Strictly read-only observer for the Gemini macOS Desktop app
/// (`com.google.GeminiMacOS`) via its local diagnostic stream logs under
/// `~/Library/Caches/com.google.GeminiMacOS/Logs/diagnostic*.log`.
///
/// Privacy & honesty boundaries:
///   - Reads only stream lifecycle markers (`openTurn` / `SEND#1: initialRequest`,
///     `openResume` / `Resuming turn`, `RECV#`, `ProcessQuery complete`,
///     `Loop exited normally`, explicit stream cancellation/error) and local
///     timestamps. Never reads prompts, responses, encrypted `ChatInfo2.store`
///     blobs, or any PII.
///   - Never requires Accessibility permissions or inspects windows.
///   - Never fabricates completion from silence: if an active turn produces no
///     stream updates for `DoubaoTrajectory.staleAfter` (4 minutes), it reports
///     `GeminiDesktopSilent` (status unknown), never completed.
public enum GeminiDesktopActivity {

    public static let defaultDirectory: URL = {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.google.GeminiMacOS/Logs", isDirectory: true)
    }()

    /// Bounded initial tail budget per diagnostic log file so launch stays fast
    /// while still capturing any in-flight turn.
    static let initialTailBytes: off_t = 1_048_576
    /// Maximum bytes read from a single file in one poll tick.
    static let maxReadBytesPerPoll: off_t = 4_194_304
    /// Track only the newest two diagnostic log files (handles rollover/restart).
    static let maxTrackedLogFiles = 2

    public enum Stage: String, Sendable, Equatable {
        case sending
        case receiving
        case finished
        case cancelled
        case failed

        var isTerminal: Bool {
            switch self {
            case .sending, .receiving: return false
            case .finished, .cancelled, .failed: return true
            }
        }
    }

    public struct TurnRecord: Sendable, Equatable {
        public let turnKey: String
        public var startedAt: Date
        public var lastActivityAt: Date
        public var stage: Stage
    }

    enum ParsedEventKind: Equatable {
        case turnStart
        case turnResume
        case activity
        case receiving
        case finished
        case cancelled
        case failed
    }

    struct ParsedLine: Equatable {
        let timestamp: Date
        let kind: ParsedEventKind
    }

    struct LogFileDescriptor: Equatable {
        let url: URL
        let fileName: String
        let modifiedAt: Date
    }

    // MARK: - Discovery

    /// Returns up to the newest `maxTrackedLogFiles` `diagnostic*.log` files
    /// sorted chronologically (oldest -> newest) so rollover replays in order.
    static func relevantLogFiles(in directory: URL) -> [LogFileDescriptor] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var matched: [LogFileDescriptor] = []
        for url in urls {
            let name = url.lastPathComponent
            guard name.hasPrefix("diagnostic"), name.hasSuffix(".log") else { continue }
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]),
                  values.isRegularFile == true,
                  values.isSymbolicLink != true,
                  let mtime = values.contentModificationDate else { continue }
            matched.append(LogFileDescriptor(url: url, fileName: name, modifiedAt: mtime))
        }

        let newest = matched
            .sorted { lhs, rhs in
                if lhs.modifiedAt != rhs.modifiedAt { return lhs.modifiedAt > rhs.modifiedAt }
                return lhs.fileName > rhs.fileName
            }
            .prefix(maxTrackedLogFiles)

        return newest.sorted { lhs, rhs in
            if lhs.fileName != rhs.fileName { return lhs.fileName < rhs.fileName }
            return lhs.modifiedAt < rhs.modifiedAt
        }
    }

    // MARK: - Line Parsing

    /// Fast pre-filter + strict metadata-only extraction for one diagnostic log line.
    /// Format: `YYYYMMDD-HHMMSS.mmm [queue] [File.swift fn(...):line] message`
    static func parseLine(_ line: String) -> ParsedLine? {
        let isStreamer = line.contains("[RobinProcessQueryStreamer.swift ")
        let isHandler = !isStreamer && line.contains("[ChatQueryHandler.swift ")
        guard isStreamer || isHandler else { return nil }
        guard let timestamp = parseTimestamp(from: line) else { return nil }

        if isStreamer {
            if line.contains("openTurn(") && line.contains("SEND#1: initialRequest") {
                return ParsedLine(timestamp: timestamp, kind: .turnStart)
            }
            if line.contains("openResume(") && line.contains("Resuming turn") {
                return ParsedLine(timestamp: timestamp, kind: .turnResume)
            }
            if line.contains("end():") && line.contains("ProcessQuery complete") {
                return ParsedLine(timestamp: timestamp, kind: .finished)
            }
            if line.contains("finishGenerateResponse(") && line.contains("RECV#") {
                return ParsedLine(timestamp: timestamp, kind: .receiving)
            }
            if line.contains("ensureRemoteToolSession(") || line.contains("Steer accepted") {
                return ParsedLine(timestamp: timestamp, kind: .activity)
            }
        }

        if isHandler {
            if line.contains("processStreamResponses(") && line.contains("Loop exited normally") {
                return ParsedLine(timestamp: timestamp, kind: .finished)
            }
            if line.contains("updateChatInfo(") && line.contains("generateResponse received") {
                return ParsedLine(timestamp: timestamp, kind: .receiving)
            }
            if line.contains("logResumedFirstFrame(") {
                return ParsedLine(timestamp: timestamp, kind: .activity)
            }
        }

        // Explicit stream-level cancellation or failure (never match benign background logs).
        guard line.contains("[Stream]") else { return nil }
        let lower = line.lowercased()
        if lower.contains("cancelled") || lower.contains("canceled") || lower.contains("aborted") {
            return ParsedLine(timestamp: timestamp, kind: .cancelled)
        }
        if (lower.contains("stream failed") || lower.contains("stream error") ||
            lower.contains("exited with error") || lower.contains("processquery failed") ||
            lower.contains("query failed")) &&
            !lower.contains("failed to load tools") && !lower.contains("failed to fetch") {
            return ParsedLine(timestamp: timestamp, kind: .failed)
        }
        return nil
    }

    /// Parses leading local timestamp `YYYYMMDD-HHMMSS.mmm`.
    static func parseTimestamp(from line: String) -> Date? {
        let utf8 = line.utf8
        guard utf8.count >= 19 else { return nil }
        let bytes = Array(utf8.prefix(19))
        guard bytes[8] == 0x2D, bytes[15] == 0x2E else { return nil } // '-' and '.'

        func digit(_ index: Int) -> Int? {
            let b = bytes[index]
            guard b >= 0x30 && b <= 0x39 else { return nil }
            return Int(b - 0x30)
        }
        func number(_ start: Int, _ count: Int) -> Int? {
            var value = 0
            for offset in 0..<count {
                guard let d = digit(start + offset) else { return nil }
                value = value * 10 + d
            }
            return value
        }

        guard let year = number(0, 4), (2020...2100).contains(year),
              let month = number(4, 2), (1...12).contains(month),
              let day = number(6, 2), (1...31).contains(day),
              let hour = number(9, 2), (0...23).contains(hour),
              let minute = number(11, 2), (0...59).contains(minute),
              let second = number(13, 2), (0...59).contains(second),
              let millis = number(16, 3) else {
            return nil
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
        comps.nanosecond = millis * 1_000_000
        return comps.date
    }

    // MARK: - Event Projection

    public static func event(for record: TurnRecord, now: Date) -> AgentEvent {
        let sessionID = "s_" + IdentityDigest.digest(
            namespace: "gemini-desktop-session-v1",
            components: ["com.google.GeminiMacOS"]
        )
        let turnID = "t_" + IdentityDigest.digest(
            namespace: "gemini-desktop-turn-v1",
            components: [sessionID, record.turnKey]
        )
        let kind = AgentKind.gemini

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
                sourceEvent = "GeminiDesktopSilent"
            } else {
                status = .running
                detail = record.stage == .receiving ? "正在回复" : "已收到你的请求，正在处理"
                sourceEvent = "GeminiDesktopTurn"
            }
        case .finished:
            status = .completed
            detail = "本轮响应已结束"
            sourceEvent = "GeminiDesktopStop"
        case .cancelled:
            status = .cancelled
            detail = "本轮响应已中断"
            sourceEvent = "GeminiDesktopCancel"
        case .failed:
            status = .failed
            detail = "本轮响应发生错误，请查看原应用"
            sourceEvent = "GeminiDesktopError"
        }

        return AgentEvent(
            type: "upsert",
            id: IdentityDigest.uuid(namespace: "gemini-desktop-task-v1", components: [sessionID, turnID]),
            agent: kind.displayName,
            title: "Gemini 会话",
            status: status,
            detail: detail,
            model: kind.defaultModel,
            requiresApproval: false,
            colorHex: kind.colorHex,
            createdAt: record.lastActivityAt,
            sourceEvent: sourceEvent,
            sessionID: sessionID,
            turnID: turnID
        )
    }
}

/// Stateful incremental tail tracker for Gemini macOS Desktop diagnostic logs.
/// Keeps only per-file byte cursors and coarse turn lifecycle metadata.
public struct GeminiDesktopTracker: Sendable {
    private var offsets: [String: off_t] = [:]
    private var currentTurn: GeminiDesktopActivity.TurnRecord?
    private var lastStartKey: String?
    private var sameStartCount: Int = 0
    private var seenSignature: String?

    public init() {}

    public mutating func poll(
        directory: URL = GeminiDesktopActivity.defaultDirectory,
        now: Date = Date()
    ) -> [AgentEvent] {
        let descriptors = GeminiDesktopActivity.relevantLogFiles(in: directory)
        let activePaths = Set(descriptors.map(\.url.path))
        offsets = offsets.filter { activePaths.contains($0.key) }

        for descriptor in descriptors {
            for line in readNewLines(descriptor.url) {
                guard let parsed = GeminiDesktopActivity.parseLine(line) else { continue }
                ingest(parsed, fileName: descriptor.fileName)
            }
        }

        guard let record = currentTurn else { return [] }
        let quiet = max(0, now.timeIntervalSince(record.lastActivityAt))
        let cap = Int(DoubaoTrajectory.abandonAfter / 60)
        let quietBucket = record.stage.isTerminal ? 0 : min(Int(quiet / 60), cap)
        let signature = "\(record.turnKey):\(record.stage.rawValue):\(record.lastActivityAt.timeIntervalSince1970):\(quietBucket)"
        guard seenSignature != signature else { return [] }

        // Cold launch guard: remember old historical turns silently without resurrecting them.
        if seenSignature == nil && quiet > DoubaoTrajectory.adoptAfter {
            seenSignature = signature
            return []
        }
        seenSignature = signature
        return [GeminiDesktopActivity.event(for: record, now: now)]
    }

    private mutating func makeTurnKey(fileName: String, tag: String, timestamp: Date) -> String {
        let startMillis = Int64((timestamp.timeIntervalSince1970 * 1000).rounded())
        let base = tag.isEmpty ? "\(fileName)#\(startMillis)" : "\(fileName)#\(tag)#\(startMillis)"
        if base == lastStartKey {
            sameStartCount += 1
            return "\(base)#\(sameStartCount)"
        }
        lastStartKey = base
        sameStartCount = 0
        return base
    }

    private mutating func ingest(_ parsed: GeminiDesktopActivity.ParsedLine, fileName: String) {
        switch parsed.kind {
        case .turnStart:
            let key = makeTurnKey(fileName: fileName, tag: "", timestamp: parsed.timestamp)
            currentTurn = GeminiDesktopActivity.TurnRecord(
                turnKey: key,
                startedAt: parsed.timestamp,
                lastActivityAt: parsed.timestamp,
                stage: .sending
            )
        case .turnResume:
            if var active = currentTurn,
               !active.stage.isTerminal,
               parsed.timestamp >= active.lastActivityAt,
               parsed.timestamp.timeIntervalSince(active.lastActivityAt) <= DoubaoTrajectory.adoptAfter {
                active.lastActivityAt = parsed.timestamp
                currentTurn = active
            } else {
                let key = makeTurnKey(fileName: fileName, tag: "resume", timestamp: parsed.timestamp)
                currentTurn = GeminiDesktopActivity.TurnRecord(
                    turnKey: key,
                    startedAt: parsed.timestamp,
                    lastActivityAt: parsed.timestamp,
                    stage: .sending
                )
            }
        case .activity:
            guard var active = currentTurn, !active.stage.isTerminal,
                  parsed.timestamp >= active.startedAt else { return }
            if parsed.timestamp > active.lastActivityAt { active.lastActivityAt = parsed.timestamp }
            currentTurn = active
        case .receiving:
            guard var active = currentTurn, !active.stage.isTerminal,
                  parsed.timestamp >= active.startedAt else { return }
            if parsed.timestamp > active.lastActivityAt { active.lastActivityAt = parsed.timestamp }
            active.stage = .receiving
            currentTurn = active
        case .finished:
            guard var active = currentTurn, !active.stage.isTerminal,
                  parsed.timestamp >= active.startedAt else { return }
            if parsed.timestamp > active.lastActivityAt { active.lastActivityAt = parsed.timestamp }
            active.stage = .finished
            currentTurn = active
        case .cancelled:
            guard var active = currentTurn, !active.stage.isTerminal,
                  parsed.timestamp >= active.startedAt else { return }
            if parsed.timestamp > active.lastActivityAt { active.lastActivityAt = parsed.timestamp }
            active.stage = .cancelled
            currentTurn = active
        case .failed:
            guard var active = currentTurn, !active.stage.isTerminal,
                  parsed.timestamp >= active.startedAt else { return }
            if parsed.timestamp > active.lastActivityAt { active.lastActivityAt = parsed.timestamp }
            active.stage = .failed
            currentTurn = active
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
        var offset = offsets[url.path] ?? max(0, info.st_size - GeminiDesktopActivity.initialTailBytes)
        if info.st_size < offset { offset = 0 }
        guard info.st_size > offset else {
            offsets[url.path] = offset
            return []
        }

        let length = Int(min(info.st_size - offset, GeminiDesktopActivity.maxReadBytesPerPoll))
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
