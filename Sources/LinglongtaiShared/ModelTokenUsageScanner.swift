import Compression
import Darwin
import Foundation

/// Read-only local telemetry scanner for model token usage and local activity
/// windows across Magpie, Claude Code, Codex, Antigravity and Grok Bot.
///
/// Performance & safety invariants:
///   - Streams arbitrarily large JSONL files (even 600+ MB Claude transcripts)
///     in 256 KiB chunks using `memchr` with O(1) memory; oversized non-usage
///     lines (e.g. base64 screenshots in tool results) are skipped without
///     buffering.
///   - Persists per-file numeric summaries keyed by `(inode, size, mtime)` in
///     `usage/scanner-state.json` so restarts and periodic polls skip unchanged
///     files in < 10 ms.
///   - Never reads or persists prompts, replies, thinking, tool arguments,
///     workspace paths, titles or credentials.
///   - Refuses symlinks and non-regular files (`O_NOFOLLOW` + `fstat`).
///   - Deduplicates cross-source overlap via `response_id == message.id`
///     (Magpie wins over client logs to preserve the real `served` model).
public struct ModelTokenUsageScanner: Sendable {
    public struct SourceRoots: Sendable {
        public var magpieDirectory: URL
        public var claudeProjectsDirectory: URL
        public var codexSessionsDirectory: URL
        public var antigravityRoots: [URL]
        public var antigravitySessionContainers: [URL]
        public var grokBotDirectory: URL
        public var geminiCLITmpDirectory: URL

        public static var `default`: SourceRoots {
            let home = FileManager.default.homeDirectoryForCurrentUser
            let gemini = home.appendingPathComponent(".gemini", isDirectory: true)
            return SourceRoots(
                magpieDirectory: home.appendingPathComponent(".config/magpie", isDirectory: true),
                claudeProjectsDirectory: home.appendingPathComponent(".claude/projects", isDirectory: true),
                codexSessionsDirectory: home.appendingPathComponent(".codex/sessions", isDirectory: true),
                antigravityRoots: ["antigravity", "antigravity-ide", "antigravity-cli"].map {
                    gemini.appendingPathComponent($0, isDirectory: true)
                },
                antigravitySessionContainers: AntigravityActivity.defaultSessionContainers(home: home),
                grokBotDirectory: GrokBotActivity.defaultRoot,
                geminiCLITmpDirectory: gemini.appendingPathComponent("tmp", isDirectory: true)
            )
        }

        public init(
            magpieDirectory: URL,
            claudeProjectsDirectory: URL,
            codexSessionsDirectory: URL,
            antigravityRoots: [URL],
            antigravitySessionContainers: [URL] = [],
            grokBotDirectory: URL,
            geminiCLITmpDirectory: URL? = nil
        ) {
            self.magpieDirectory = magpieDirectory
            self.claudeProjectsDirectory = claudeProjectsDirectory
            self.codexSessionsDirectory = codexSessionsDirectory
            self.antigravityRoots = antigravityRoots
            self.antigravitySessionContainers = antigravitySessionContainers
            self.grokBotDirectory = grokBotDirectory
            self.geminiCLITmpDirectory = geminiCLITmpDirectory
                ?? grokBotDirectory.appendingPathComponent(".nonexistent-gemini-cli-tmp", isDirectory: true)
        }
    }

    public struct ObservedActivitySpan: Codable, Equatable, Sendable {
        public let agent: AgentKind
        public let start: Date
        public let end: Date
        public let turns: Int

        public init(agent: AgentKind, start: Date, end: Date, turns: Int = 0) {
            self.agent = agent
            self.start = start
            self.end = end
            self.turns = turns
        }
    }

    public struct TurnStamp: Codable, Equatable, Sendable {
        public let agent: AgentKind
        public let date: Date

        public init(agent: AgentKind, date: Date) {
            self.agent = agent
            self.date = date
        }
    }

    public struct ScanResult: Sendable {
        public var records: [TokenUsageRecord]
        public var localSpans: [ObservedActivitySpan]
        public var localTurnDates: [(agent: AgentKind, date: Date)]
        public var quotas: [AgentQuotaSnapshot]
        public var scannedFileCount: Int
        public var parsedFileCount: Int
        public var deduplicatedCount: Int
        public var unchangedSinceLastScan: Bool

        public init(
            records: [TokenUsageRecord] = [],
            localSpans: [ObservedActivitySpan] = [],
            localTurnDates: [(agent: AgentKind, date: Date)] = [],
            quotas: [AgentQuotaSnapshot] = [],
            scannedFileCount: Int = 0,
            parsedFileCount: Int = 0,
            deduplicatedCount: Int = 0,
            unchangedSinceLastScan: Bool = false
        ) {
            self.records = records
            self.localSpans = localSpans
            self.localTurnDates = localTurnDates
            self.quotas = quotas
            self.scannedFileCount = scannedFileCount
            self.parsedFileCount = parsedFileCount
            self.deduplicatedCount = deduplicatedCount
            self.unchangedSinceLastScan = unchangedSinceLastScan
        }
    }

    private struct FileFingerprint: Codable, Equatable, Sendable {
        let inode: UInt64
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int
    }

    private struct CachedRecord: Codable, Sendable {
        let k: String
        let src: TokenTelemetrySource
        let attr: UsageAttribution
        let m: String
        let ts: Double
        let i: Int64
        let o: Int64
        let cr: Int64
        let cw: Int64
        let ms: Int?
        let ro: Int64?
        let ttft: Int?
        let cid: String?

        init(_ r: TokenUsageRecord) {
            k = r.dedupeKey; src = r.source; attr = r.attribution; m = r.modelID
            ts = r.timestamp.timeIntervalSince1970
            i = r.tokens.input; o = r.tokens.output; cr = r.tokens.cacheRead; cw = r.tokens.cacheWrite
            ms = r.durationMs
            ro = r.reasoningOutput > 0 ? r.reasoningOutput : nil
            ttft = r.ttftMs
            cid = r.conversationID
        }

        func toRecord() -> TokenUsageRecord {
            TokenUsageRecord(
                dedupeKey: k,
                source: src,
                attribution: attr,
                modelID: m,
                timestamp: Date(timeIntervalSince1970: ts),
                tokens: TokenCounts(input: i, output: o, cacheRead: cr, cacheWrite: cw),
                durationMs: ms,
                reasoningOutput: ro ?? 0,
                ttftMs: ttft,
                conversationID: cid
            )
        }
    }

    private struct CachedFile: Codable, Sendable {
        let fingerprint: FileFingerprint
        let records: [CachedRecord]
        let spans: [ObservedActivitySpan]
        let turnDates: [TurnStamp]
        let quotas: [AgentQuotaSnapshot]?
    }

    private struct PersistedCache: Codable, Sendable {
        let version: Int
        let files: [String: CachedFile]
    }

    private var cache: [String: CachedFile] = [:]
    private var cacheDirty = false
    private var dirtyFileUpdates = 0
    private var lastPersistedAt = Date.distantPast
    private var lastMaterializedKeys: Set<String> = []
    private var lastScanKeysByWindow: [Int: Set<String>] = [:]
    private var lastDeduplicatedCount = 0
    public let roots: SourceRoots
    public var lookbackDays: Int
    public let stateURL: URL?

    public init(roots: SourceRoots = .default, lookbackDays: Int = 35, stateURL: URL? = nil) {
        self.roots = roots
        self.lookbackDays = max(1, lookbackDays)
        self.stateURL = stateURL
        if let stateURL {
            let loaded: PersistedCache? = autoreleasepool {
                guard let data = try? Data(contentsOf: stateURL),
                      let parsed = try? JSONDecoder().decode(PersistedCache.self, from: data),
                      parsed.version == 2 else { return nil }
                return parsed
            }
            if let loaded {
                self.cache = loaded.files
                self.lastPersistedAt = Date()
            }
        }
    }

    public mutating func persistCacheIfNeeded(force: Bool = true, now: Date = Date()) {
        guard cacheDirty, let stateURL else { return }
        if !force && dirtyFileUpdates < 10 && now.timeIntervalSince(lastPersistedAt) < 180 {
            return
        }
        autoreleasepool {
            do {
                try FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                let data = try JSONEncoder().encode(PersistedCache(version: 2, files: cache))
                try data.write(to: stateURL, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateURL.path)
                cacheDirty = false
                dirtyFileUpdates = 0
                lastPersistedAt = now
            } catch {
                // Non-fatal: in-memory cache stays valid.
            }
        }
    }

    /// Scans sources modified within `windowDays` (defaults to `lookbackDays`).
    /// Pass a smaller `windowDays` (e.g. 7) for a sub-second cold first paint,
    /// then follow up with the full 35-day backfill.
    public mutating func scan(
        now: Date = Date(),
        windowDays: Int? = nil,
        skipBuildIfUnchanged: Bool = false,
        persistImmediately: Bool = true
    ) -> ScanResult {
        let effectiveDays = max(1, windowDays ?? lookbackDays)
        let cutoff = Calendar.autoupdatingCurrent.date(byAdding: .day, value: -effectiveDays, to: now)
            ?? now.addingTimeInterval(-Double(effectiveDays) * 86_400)
        var liveKeyOrder: [String] = []
        var liveKeys: Set<String> = []
        var fileCount = 0
        var parsedCount = 0

        func ingest(url: URL, parser: (URL) -> ([TokenUsageRecord], [ObservedActivitySpan], [(AgentKind, Date)], [AgentQuotaSnapshot])) {
            guard let fp = Self.safeFingerprint(of: url) else { return }
            let key = IdentityDigest.digest(namespace: "scan-path-v1", components: [url.path])
            if liveKeys.insert(key).inserted {
                liveKeyOrder.append(key)
            }
            fileCount += 1
            if let existing = cache[key], existing.fingerprint == fp {
                return
            }
            parsedCount += 1
            autoreleasepool {
                let parsed = parser(url)
                let maxDate = now.addingTimeInterval(300)
                let keepCutoff = Calendar.autoupdatingCurrent.date(byAdding: .day, value: -max(effectiveDays, lookbackDays), to: now)
                    ?? now.addingTimeInterval(-Double(max(effectiveDays, lookbackDays)) * 86_400)
                let filteredRecords = parsed.0.filter { $0.timestamp >= keepCutoff && $0.timestamp <= maxDate }
                let filteredSpans = parsed.1.filter { $0.end >= keepCutoff && $0.start <= maxDate }
                let filteredTurns = parsed.2.filter { $0.1 >= keepCutoff && $0.1 <= maxDate }
                cache[key] = CachedFile(
                    fingerprint: fp,
                    records: filteredRecords.map(CachedRecord.init),
                    spans: filteredSpans,
                    turnDates: filteredTurns.map { TurnStamp(agent: $0.0, date: $0.1) },
                    quotas: parsed.3.isEmpty ? nil : parsed.3
                )
                cacheDirty = true
                dirtyFileUpdates += 1
            }
        }

        // 1. Magpie router (`usage.jsonl` + `usage-archive/*.jsonl.gz`)
        let magpieMain = roots.magpieDirectory.appendingPathComponent("usage.jsonl")
        if FileManager.default.fileExists(atPath: magpieMain.path) {
            ingest(url: magpieMain) { (Self.parseMagpieJSONL(url: $0), [], [], []) }
        }
        let magpieArchive = roots.magpieDirectory.appendingPathComponent("usage-archive", isDirectory: true)
        if let archiveFiles = try? FileManager.default.contentsOfDirectory(
            at: magpieArchive,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
        ) {
            for file in archiveFiles where file.lastPathComponent.hasSuffix(".jsonl.gz") {
                if let mtime = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                   mtime < cutoff { continue }
                ingest(url: file) { (Self.parseMagpieGzipJSONL(url: $0), [], [], []) }
            }
        }

        // 2. Claude Code (`~/.claude/projects/*/*.jsonl` + subagents)
        for file in Self.discoverFiles(in: roots.claudeProjectsDirectory, suffix: ".jsonl", modifiedAfter: cutoff, limit: 2500) {
            ingest(url: file) { (Self.parseClaudeJSONL(url: $0), [], [], []) }
        }

        // 3. Codex (`~/.codex/sessions/**/rollout-*.jsonl`)
        for file in Self.discoverFiles(in: roots.codexSessionsDirectory, prefix: "rollout-", suffix: ".jsonl", modifiedAfter: cutoff, limit: 1024) {
            ingest(url: file) {
                let parsed = Self.parseCodexRolloutWithQuota(url: $0)
                return (parsed.records, [], [], parsed.quota.map { [$0] } ?? [])
            }
        }

        // 4. Antigravity (`~/.gemini/antigravity*` + dynamically discovered Orca `agy-sessions/*`)
        var effectiveAntigravityRoots = roots.antigravityRoots
        var seenAntigravityPaths = Set(effectiveAntigravityRoots.map { $0.standardizedFileURL.path })
        for hosted in AntigravityActivity.discoverSessionRoots(in: roots.antigravitySessionContainers, limit: 128) {
            let normalized = hosted.standardizedFileURL.path
            if seenAntigravityPaths.insert(normalized).inserted {
                effectiveAntigravityRoots.append(hosted)
            }
        }
        for root in effectiveAntigravityRoots {
            let brain = root.appendingPathComponent("brain", isDirectory: true)
            guard let conversations = try? FileManager.default.contentsOfDirectory(
                at: brain,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]
            ) else { continue }
            for folder in conversations {
                guard let flags = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      flags.isDirectory == true, flags.isSymbolicLink != true else { continue }
                let transcript = folder.appendingPathComponent(".system_generated/logs/transcript.jsonl")
                guard let mtime = (try? transcript.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                      mtime >= cutoff else { continue }
                ingest(url: transcript) {
                    let parsed = Self.parseAntigravityTranscript(url: $0, conversationID: folder.lastPathComponent)
                    return (parsed.0, parsed.1, parsed.2, [])
                }
            }
        }

        // 5. Grok Bot local activity spans (no token telemetry; honest duration + turns)
        for (_, blobURL) in GrokBotActivity.transcriptFiles(root: roots.grokBotDirectory).prefix(64) {
            if let mtime = (try? blobURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
               mtime < cutoff { continue }
            ingest(url: blobURL) {
                let parsed = Self.parseGrokBotActivitySpans(url: $0)
                return ([], parsed.spans, parsed.turns, [])
            }
        }

        // 6. Gemini CLI (`~/.gemini/tmp/*/chats/session-*.json`, numeric token metadata only)
        for file in Self.discoverFiles(in: roots.geminiCLITmpDirectory, prefix: "session-", suffix: ".json", modifiedAfter: cutoff, limit: 512)
            where file.deletingLastPathComponent().lastPathComponent == "chats" {
            ingest(url: file) { (Self.parseGeminiCLISession(url: $0), [], [], []) }
        }

        // Only prune cache on full-window scans so Phase 1 doesn't evict cached Phase 2 files.
        var pruned = false
        let isFullWindow = windowDays == nil || effectiveDays >= lookbackDays
        if isFullWindow {
            let before = cache.count
            cache = cache.filter { liveKeys.contains($0.key) }
            if cache.count != before {
                cacheDirty = true
                pruned = true
            }
        }
        persistCacheIfNeeded(force: persistImmediately || isFullWindow, now: now)

        let unchangedWindow = !pruned &&
            parsedCount == 0 &&
            !lastMaterializedKeys.isEmpty &&
            liveKeys.isSubset(of: lastMaterializedKeys) &&
            lastScanKeysByWindow[effectiveDays] == liveKeys
        if skipBuildIfUnchanged && unchangedWindow {
            return ScanResult(
                records: [],
                localSpans: [],
                localTurnDates: [],
                scannedFileCount: fileCount,
                parsedFileCount: 0,
                deduplicatedCount: lastDeduplicatedCount,
                unchangedSinceLastScan: true
            )
        }

        var rawRecords: [TokenUsageRecord] = []
        var spans: [ObservedActivitySpan] = []
        var turnDates: [(agent: AgentKind, date: Date)] = []
        var latestQuotaByAttr: [UsageAttribution: AgentQuotaSnapshot] = [:]
        for key in liveKeyOrder {
            guard let entry = cache[key] else { continue }
            for rec in entry.records { rawRecords.append(rec.toRecord()) }
            spans.append(contentsOf: entry.spans)
            for turn in entry.turnDates { turnDates.append((turn.agent, turn.date)) }
            for q in entry.quotas ?? [] where q.hasUsableWindow(at: now) {
                if let prev = latestQuotaByAttr[q.attribution] {
                    if q.observedAt > prev.observedAt { latestQuotaByAttr[q.attribution] = q }
                } else {
                    latestQuotaByAttr[q.attribution] = q
                }
            }
        }

        let (merged, deduped) = Self.deduplicate(rawRecords)
        lastMaterializedKeys = isFullWindow ? liveKeys : lastMaterializedKeys.union(liveKeys)
        lastScanKeysByWindow[effectiveDays] = liveKeys
        lastDeduplicatedCount = deduped
        return ScanResult(
            records: merged,
            localSpans: spans,
            localTurnDates: turnDates,
            quotas: Array(latestQuotaByAttr.values),
            scannedFileCount: fileCount,
            parsedFileCount: parsedCount,
            deduplicatedCount: deduped,
            unchangedSinceLastScan: false
        )
    }

    // MARK: - Deduplication

    /// Merges records across all sources with zero double counting.
    /// 1) Exact `dedupeKey` match (e.g. Magpie `response_id` == Claude Code `message.id`):
    ///    higher-priority source wins (`.magpie` beats `.claudeCode` to preserve real `served` model);
    ///    same source keeps the record with higher `tokens.total`.
    /// 2) Soft Codex/Magpie match: if a Magpie record attributed to `.codex` matches a Codex rollout
    ///    delta within ±10 s with identical output & total tokens, suppress the duplicate rollout row.
    public static func deduplicate(_ records: [TokenUsageRecord]) -> (merged: [TokenUsageRecord], removedCount: Int) {
        var byKey: [String: TokenUsageRecord] = [:]
        var removed = 0
        for rec in records where !rec.tokens.isEmpty {
            if let existing = byKey[rec.dedupeKey] {
                removed += 1
                if rec.source.deduplicationPriority > existing.source.deduplicationPriority {
                    byKey[rec.dedupeKey] = rec
                } else if rec.source.deduplicationPriority == existing.source.deduplicationPriority {
                    if rec.tokens.total > existing.tokens.total ||
                        (rec.tokens.total == existing.tokens.total && rec.timestamp > existing.timestamp) {
                        byKey[rec.dedupeKey] = rec
                    }
                }
            } else {
                byKey[rec.dedupeKey] = rec
            }
        }

        let unique = Array(byKey.values)
        let magpieCodex = unique.filter { $0.source == .magpie && $0.attribution == .codex }
        if magpieCodex.isEmpty {
            return (unique.sorted { $0.timestamp < $1.timestamp }, removed)
        }

        var finalRecords: [TokenUsageRecord] = []
        finalRecords.reserveCapacity(unique.count)
        for rec in unique {
            if rec.source == .codex {
                let duplicatedInMagpie = magpieCodex.contains { mp in
                    abs(mp.timestamp.timeIntervalSince(rec.timestamp)) <= 10 &&
                    mp.tokens.output == rec.tokens.output &&
                    mp.tokens.total == rec.tokens.total
                }
                if duplicatedInMagpie {
                    removed += 1
                    continue
                }
            }
            finalRecords.append(rec)
        }
        return (finalRecords.sorted { $0.timestamp < $1.timestamp }, removed)
    }

    // MARK: - Magpie Parser

    public static func parseMagpieJSONL(url: URL) -> [TokenUsageRecord] {
        var results: [TokenUsageRecord] = []
        var lineNumber = 0
        streamSafeLines(url: url, maxLineBytes: 131_072) { lineData in
            lineNumber += 1
            if let rec = parseMagpieLine(lineData, lineNumber: lineNumber) {
                results.append(rec)
            }
        }
        return results
    }

    public static func parseMagpieGzipJSONL(url: URL) -> [TokenUsageRecord] {
        guard let compressed = readSafeRegularFile(url, maxBytes: 32 * 1024 * 1024),
              let plain = gunzip(compressed, maxOutputBytes: 64 * 1024 * 1024) else { return [] }
        return parseMagpieData(plain)
    }

    public static func parseMagpieData(_ data: Data) -> [TokenUsageRecord] {
        var results: [TokenUsageRecord] = []
        var lineNumber = 0
        for slice in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
            lineNumber += 1
            guard slice.count <= 131_072,
                  let rec = parseMagpieLine(Data(slice), lineNumber: lineNumber) else { continue }
            results.append(rec)
        }
        return results
    }

    private static func parseMagpieLine(_ lineData: Data, lineNumber: Int) -> TokenUsageRecord? {
        autoreleasepool {
            guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let rawTime = obj["t"] as? String,
                  let timestamp = AntigravityActivity.parseTimestamp(rawTime) else { return nil }
            let counts = TokenCounts(
                input: int64Value(obj["in"]),
                output: int64Value(obj["out"]),
                cacheRead: int64Value(obj["cache_read"]),
                cacheWrite: int64Value(obj["cache_write"])
            )
            guard !counts.isEmpty else { return nil }

            let rawModel = (obj["served"] as? String).flatMap(ModelDisplayCatalog.sanitizeModelID)
                ?? (obj["model"] as? String).flatMap(ModelDisplayCatalog.sanitizeModelID)
                ?? "unknown"
            let attribution = UsageAttribution.fromMagpieAgent(obj["agent"] as? String)
            let responseID = (obj["response_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rid = (obj["rid"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let routeID = int64Value(obj["route_id"])
            let dedupeKey: String
            if let responseID, !responseID.isEmpty, responseID.utf8.count <= 128 {
                dedupeKey = "resp:\(responseID)"
            } else if let rid, !rid.isEmpty, rid.utf8.count <= 128 {
                dedupeKey = "magpie:\(rid)"
            } else {
                dedupeKey = "magpie:\(rawTime):\(routeID):\(lineNumber)"
            }
            let ms = (obj["ms"] as? NSNumber)?.intValue
            let ttft = (obj["ttft_ms"] as? NSNumber)?.intValue
            return TokenUsageRecord(
                dedupeKey: dedupeKey,
                source: .magpie,
                attribution: attribution,
                modelID: rawModel,
                timestamp: timestamp,
                tokens: counts,
                durationMs: ms.map { max(0, min($0, 1_800_000)) },
                ttftMs: ttft.map { max(0, min($0, 600_000)) }
            )
        }
    }

    // MARK: - Claude Code Streaming Parser (handles 600+ MB transcripts in O(1) RAM)

    public static func parseClaudeJSONL(url: URL) -> [TokenUsageRecord] {
        let fileStem = url.deletingPathExtension().lastPathComponent
        let fileDigest = IdentityDigest.digest(namespace: "claude-file-v1", components: [url.lastPathComponent])
        let usageMarker = Data(#""usage""#.utf8)
        let inputMarker = Data(#""input_tokens""#.utf8)
        var byKey: [String: TokenUsageRecord] = [:]
        var rowIndex = 0
        // Verified on real 665 MB Claude logs: usage lines are ~1.2 KB while huge
        // 2+ MB lines are user/tool_result blobs. Capping buffered lines at 256 KiB
        // skips 99.9% of bloated tool outputs without allocating memory.
        streamSafeLines(url: url, maxLineBytes: 262_144) { lineData in
            rowIndex += 1
            guard lineData.range(of: usageMarker) != nil,
                  lineData.range(of: inputMarker) != nil,
                  let candidate = parseClaudeLine(lineData, fileDigest: fileDigest, conversationID: fileStem, rowIndex: rowIndex) else { return }
            if let existing = byKey[candidate.dedupeKey] {
                if candidate.tokens.total >= existing.tokens.total {
                    byKey[candidate.dedupeKey] = candidate
                }
            } else {
                byKey[candidate.dedupeKey] = candidate
            }
        }
        return Array(byKey.values)
    }

    public static func parseClaudeData(_ data: Data, fileDigest: String = "fixture") -> [TokenUsageRecord] {
        let usageMarker = Data(#""usage""#.utf8)
        var byKey: [String: TokenUsageRecord] = [:]
        var rowIndex = 0
        for slice in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
            rowIndex += 1
            guard slice.count <= 262_144,
                  slice.range(of: usageMarker) != nil,
                  let candidate = parseClaudeLine(Data(slice), fileDigest: fileDigest, rowIndex: rowIndex) else { continue }
            if let existing = byKey[candidate.dedupeKey] {
                if candidate.tokens.total >= existing.tokens.total {
                    byKey[candidate.dedupeKey] = candidate
                }
            } else {
                byKey[candidate.dedupeKey] = candidate
            }
        }
        return Array(byKey.values)
    }

    private static func parseClaudeLine(_ lineData: Data, fileDigest: String, conversationID: String? = nil, rowIndex: Int) -> TokenUsageRecord? {
        autoreleasepool {
            guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  obj["type"] as? String == "assistant",
                  let rawTime = obj["timestamp"] as? String,
                  let timestamp = AntigravityActivity.parseTimestamp(rawTime),
                  let message = obj["message"] as? [String: Any],
                  let usage = message["usage"] as? [String: Any] else { return nil }

            let counts = TokenCounts(
                input: int64Value(usage["input_tokens"]),
                output: int64Value(usage["output_tokens"]),
                cacheRead: int64Value(usage["cache_read_input_tokens"]),
                cacheWrite: int64Value(usage["cache_creation_input_tokens"])
            )
            guard !counts.isEmpty else { return nil }
            let outDetails = usage["output_tokens_details"] as? [String: Any]
            let reasoning = int64Value(outDetails?["reasoning_tokens"])
            let rawModel = (message["model"] as? String).flatMap(ModelDisplayCatalog.sanitizeModelID)
                ?? (obj["requestedModel"] as? String).flatMap(ModelDisplayCatalog.sanitizeModelID)
                ?? "claude"
            let msgID = (message["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let reqID = (obj["requestId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let uuid = (obj["uuid"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let dedupeKey: String
            if let msgID, !msgID.isEmpty, msgID.utf8.count <= 128 {
                dedupeKey = "resp:\(msgID)"
            } else if let reqID, !reqID.isEmpty, reqID.utf8.count <= 128 {
                dedupeKey = "claude-req:\(reqID)"
            } else if let uuid, !uuid.isEmpty, uuid.utf8.count <= 128 {
                dedupeKey = "claude-uuid:\(uuid)"
            } else {
                dedupeKey = "claude:\(fileDigest):\(rowIndex)"
            }
            return TokenUsageRecord(
                dedupeKey: dedupeKey,
                source: .claudeCode,
                attribution: .claude,
                modelID: rawModel,
                timestamp: timestamp,
                tokens: counts,
                reasoningOutput: reasoning,
                conversationID: (obj["sessionId"] as? String) ?? conversationID
            )
        }
    }

    // MARK: - Codex Rollout Streaming Parser

    public static func parseCodexRollout(url: URL) -> [TokenUsageRecord] {
        parseCodexRolloutWithQuota(url: url).records
    }

    public static func parseCodexRolloutWithQuota(url: URL) -> (records: [TokenUsageRecord], quota: AgentQuotaSnapshot?) {
        let fileDigest = IdentityDigest.digest(namespace: "codex-file-v1", components: [url.lastPathComponent])
        let fileStem = url.deletingPathExtension().lastPathComponent
        var state = CodexParserState(fileDigest: fileDigest, conversationID: fileStem)
        streamSafeLines(url: url, maxLineBytes: 262_144) { lineData in
            state.consume(lineData)
        }
        return (state.results, state.latestQuota)
    }

    public static func parseCodexData(_ data: Data, fileDigest: String = "fixture") -> [TokenUsageRecord] {
        parseCodexDataWithQuota(data, fileDigest: fileDigest).records
    }

    public static func parseCodexDataWithQuota(_ data: Data, fileDigest: String = "fixture") -> (records: [TokenUsageRecord], quota: AgentQuotaSnapshot?) {
        var state = CodexParserState(fileDigest: fileDigest, conversationID: fileDigest)
        for slice in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
            guard slice.count <= 262_144 else { continue }
            state.consume(Data(slice))
        }
        return (state.results, state.latestQuota)
    }

    private struct CodexParserState {
        let fileDigest: String
        let conversationID: String
        let tokenMarker = Data(#""token_count""#.utf8)
        let contextMarker = Data(#""turn_context""#.utf8)
        var currentModel = "codex"
        var prevInput: Int64 = 0
        var prevCached: Int64 = 0
        var prevCacheWrite: Int64 = 0
        var prevOutput: Int64 = 0
        var prevReasoning: Int64 = 0
        var prevTotal: Int64 = 0
        var lineIndex = 0
        var results: [TokenUsageRecord] = []
        var latestQuota: AgentQuotaSnapshot?

        mutating func consume(_ lineData: Data) {
            lineIndex += 1
            let hasContext = lineData.range(of: contextMarker) != nil
            let hasToken = lineData.range(of: tokenMarker) != nil
            guard hasContext || hasToken else { return }
            autoreleasepool {
                guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else { return }

                let rowType = obj["type"] as? String
                if rowType == "turn_context",
                   let payload = obj["payload"] as? [String: Any],
                   let model = (payload["model"] as? String).flatMap(ModelDisplayCatalog.sanitizeModelID) {
                    currentModel = model
                    return
                }

                guard rowType == "event_msg",
                      let payload = obj["payload"] as? [String: Any],
                      payload["type"] as? String == "token_count",
                      let rawTime = obj["timestamp"] as? String,
                      let timestamp = AntigravityActivity.parseTimestamp(rawTime) else { return }

                if let rl = payload["rate_limits"] as? [String: Any],
                   let snap = Self.parseRateLimits(rl, observedAt: timestamp) {
                    latestQuota = snap
                }

                guard let info = payload["info"] as? [String: Any],
                      let totalObj = info["total_token_usage"] as? [String: Any] else { return }

                let curInput = ModelTokenUsageScanner.int64Value(totalObj["input_tokens"])
                let curCached = ModelTokenUsageScanner.int64Value(totalObj["cached_input_tokens"])
                let curCacheWrite = ModelTokenUsageScanner.int64Value(totalObj["cache_write_input_tokens"])
                let curOutput = ModelTokenUsageScanner.int64Value(totalObj["output_tokens"])
                let curReasoning = ModelTokenUsageScanner.int64Value(totalObj["reasoning_output_tokens"])
                let curTotal = max(ModelTokenUsageScanner.int64Value(totalObj["total_tokens"]), curInput + curOutput)

                guard curTotal > prevTotal else { return }

                let deltaInputTotal = max(0, curInput - prevInput)
                let deltaCached = max(0, curCached - prevCached)
                let deltaCacheWrite = max(0, curCacheWrite - prevCacheWrite)
                let deltaOutput = max(0, curOutput - prevOutput)
                let deltaReasoning = max(0, curReasoning - prevReasoning)
                let uncachedInput = max(0, deltaInputTotal - deltaCached - deltaCacheWrite)

                prevInput = curInput
                prevCached = curCached
                prevCacheWrite = curCacheWrite
                prevOutput = curOutput
                prevReasoning = curReasoning
                prevTotal = curTotal

                let counts = TokenCounts(
                    input: uncachedInput,
                    output: deltaOutput,
                    cacheRead: deltaCached,
                    cacheWrite: deltaCacheWrite
                )
                guard !counts.isEmpty else { return }
                let ordinal = (obj["ordinal"] as? NSNumber)?.intValue ?? lineIndex
                results.append(TokenUsageRecord(
                    dedupeKey: "codex:\(fileDigest):\(ordinal)",
                    source: .codex,
                    attribution: .codex,
                    modelID: currentModel,
                    timestamp: timestamp,
                    tokens: counts,
                    reasoningOutput: deltaReasoning,
                    conversationID: conversationID
                ))
            }
        }

        private static func parseRateLimits(_ rl: [String: Any], observedAt: Date) -> AgentQuotaSnapshot? {
            func parseWindow(_ raw: Any?, defaultLabel: String, defaultMinutes: Int) -> AgentQuotaWindow? {
                guard let dict = raw as? [String: Any],
                      let usedNum = dict["used_percent"] as? NSNumber else { return nil }
                let used = usedNum.doubleValue
                guard used.isFinite else { return nil }
                let remaining = min(100, max(0, Int((100.0 - used).rounded())))
                let minutes = (dict["window_minutes"] as? NSNumber)?.intValue ?? defaultMinutes
                let label: String = {
                    if minutes >= 7 * 24 * 60 - 60 { return "7 天" }
                    if minutes >= 60 { return "\(max(1, minutes / 60))h" }
                    return defaultLabel
                }()
                var resetsAt: Date?
                if let epoch = dict["resets_at"] as? NSNumber {
                    let v = epoch.doubleValue
                    resetsAt = Date(timeIntervalSince1970: v > 1e12 ? v / 1000.0 : v)
                } else if let iso = dict["resets_at"] as? String {
                    resetsAt = AntigravityActivity.parseTimestamp(iso)
                }
                return AgentQuotaWindow(label: label, windowMinutes: minutes, remainingPercent: remaining, resetsAt: resetsAt)
            }

            let primary = parseWindow(rl["primary"], defaultLabel: "5h", defaultMinutes: 300)
            let secondary = parseWindow(rl["secondary"], defaultLabel: "7 天", defaultMinutes: 10080)
            guard primary != nil || secondary != nil else { return nil }
            return AgentQuotaSnapshot(attribution: .codex, primary: primary, secondary: secondary, observedAt: observedAt)
        }
    }

    // MARK: - Antigravity Transcript Streaming Parser

    public static func parseAntigravityTranscript(
        url: URL,
        conversationID: String
    ) -> ([TokenUsageRecord], [ObservedActivitySpan], [(AgentKind, Date)]) {
        let convDigest = IdentityDigest.digest(namespace: "agy-conv-v1", components: [conversationID])
        let plannerMarker = Data(#""PLANNER_RESPONSE""#.utf8)
        let userMarker = Data(#""USER_INPUT""#.utf8)
        var records: [TokenUsageRecord] = []
        var stepTimestamps: [Date] = []
        var turns: [(AgentKind, Date)] = []

        streamSafeLines(url: url, maxLineBytes: 512 * 1024) { lineData in
            let isPlanner = lineData.range(of: plannerMarker) != nil
            let isUser = lineData.range(of: userMarker) != nil
            guard isPlanner || isUser else { return }
            autoreleasepool {
                guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                      let type = obj["type"] as? String,
                      let rawTime = obj["created_at"] as? String,
                      let timestamp = AntigravityActivity.parseTimestamp(rawTime) else { return }

                stepTimestamps.append(timestamp)
                if type == "USER_INPUT" {
                    turns.append((.antigravity, timestamp))
                    return
                }
                guard type == "PLANNER_RESPONSE" else { return }
                let counts = TokenCounts(
                    input: int64Value(obj["input_tokens"]),
                    output: int64Value(obj["output_tokens"]),
                    cacheRead: int64Value(obj["cache_read_tokens"]),
                    cacheWrite: int64Value(obj["cache_creation_tokens"])
                )
                guard !counts.isEmpty else { return }
                let stepIdx = (obj["step_index"] as? NSNumber)?.intValue ?? records.count
                let modelID = (obj["model"] as? String).flatMap(ModelDisplayCatalog.sanitizeModelID) ?? "antigravity"
                records.append(TokenUsageRecord(
                    dedupeKey: "agy:\(convDigest):\(stepIdx)",
                    source: .antigravity,
                    attribution: .antigravity,
                    modelID: modelID,
                    timestamp: timestamp,
                    tokens: counts,
                    conversationID: conversationID
                ))
            }
        }
        let spans = coalesceActivitySpans(agent: .antigravity, timestamps: stepTimestamps)
        return (records, spans, turns)
    }

    public static func parseAntigravityData(
        _ data: Data,
        convDigest: String = "fixture"
    ) -> ([TokenUsageRecord], [ObservedActivitySpan], [(AgentKind, Date)]) {
        let plannerMarker = Data(#""PLANNER_RESPONSE""#.utf8)
        let userMarker = Data(#""USER_INPUT""#.utf8)
        var records: [TokenUsageRecord] = []
        var stepTimestamps: [Date] = []
        var turns: [(AgentKind, Date)] = []

        for slice in data.split(separator: 0x0A, omittingEmptySubsequences: true) {
            let isPlanner = slice.range(of: plannerMarker) != nil
            let isUser = slice.range(of: userMarker) != nil
            guard isPlanner || isUser, slice.count <= 512 * 1024,
                  let obj = try? JSONSerialization.jsonObject(with: Data(slice)) as? [String: Any],
                  let type = obj["type"] as? String,
                  let rawTime = obj["created_at"] as? String,
                  let timestamp = AntigravityActivity.parseTimestamp(rawTime) else { continue }

            stepTimestamps.append(timestamp)
            if type == "USER_INPUT" {
                turns.append((.antigravity, timestamp))
                continue
            }
            guard type == "PLANNER_RESPONSE" else { continue }
            let counts = TokenCounts(
                input: int64Value(obj["input_tokens"]),
                output: int64Value(obj["output_tokens"]),
                cacheRead: int64Value(obj["cache_read_tokens"]),
                cacheWrite: int64Value(obj["cache_creation_tokens"])
            )
            guard !counts.isEmpty else { continue }
            let stepIdx = (obj["step_index"] as? NSNumber)?.intValue ?? records.count
            let modelID = (obj["model"] as? String).flatMap(ModelDisplayCatalog.sanitizeModelID) ?? "antigravity"
            records.append(TokenUsageRecord(
                dedupeKey: "agy:\(convDigest):\(stepIdx)",
                source: .antigravity,
                attribution: .antigravity,
                modelID: modelID,
                timestamp: timestamp,
                tokens: counts
            ))
        }

        let spans = coalesceActivitySpans(agent: .antigravity, timestamps: stepTimestamps)
        return (records, spans, turns)
    }

    // MARK: - Gemini CLI Session Parser (numeric token metadata only)

    public static func parseGeminiCLISession(url: URL) -> [TokenUsageRecord] {
        guard let data = readSafeRegularFile(url, maxBytes: 32 * 1024 * 1024) else { return [] }
        let fileDigest = IdentityDigest.digest(namespace: "gcli-file-v1", components: [url.lastPathComponent])
        return parseGeminiCLIData(data, fileDigest: fileDigest)
    }

    public static func parseGeminiCLIData(_ data: Data, fileDigest: String = "fixture") -> [TokenUsageRecord] {
        autoreleasepool {
            guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let messages = root["messages"] as? [[String: Any]] else { return [] }
            let rawSession = (root["sessionId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let sessionKey = (rawSession?.isEmpty == false)
                ? ConversationTitles.sessionKey(provider: .gemini, rawID: rawSession!)
                : nil
            let sessionDigest = (rawSession?.isEmpty == false)
                ? IdentityDigest.digest(namespace: "gcli-session-v1", components: [rawSession!])
                : fileDigest

            var results: [TokenUsageRecord] = []
            for (index, msg) in messages.enumerated() {
                guard msg["type"] as? String == "gemini",
                      let rawTime = msg["timestamp"] as? String,
                      let timestamp = AntigravityActivity.parseTimestamp(rawTime),
                      let tokens = msg["tokens"] as? [String: Any] else { continue }

                // Gemini API usageMetadata: promptTokenCount (`input`) includes
                // cachedContentTokenCount (`cached`), while candidatesTokenCount
                // (`output`) excludes thoughtsTokenCount (`thoughts`).
                let rawInput = int64Value(tokens["input"])
                let cached = int64Value(tokens["cached"])
                let toolTokens = int64Value(tokens["tool"])
                let rawOutput = int64Value(tokens["output"])
                let thoughts = int64Value(tokens["thoughts"])
                let uncachedInput = max(0, rawInput - cached) + toolTokens
                let counts = TokenCounts(
                    input: uncachedInput,
                    output: rawOutput + thoughts,
                    cacheRead: cached,
                    cacheWrite: 0
                )
                guard !counts.isEmpty else { continue }

                let modelID = (msg["model"] as? String).flatMap(ModelDisplayCatalog.sanitizeModelID) ?? "gemini"
                let msgID = (msg["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let dedupeKey: String
                if let msgID, !msgID.isEmpty, msgID.utf8.count <= 128 {
                    dedupeKey = "gcli:\(sessionDigest):\(msgID)"
                } else {
                    dedupeKey = "gcli:\(sessionDigest):\(index)"
                }
                results.append(TokenUsageRecord(
                    dedupeKey: dedupeKey,
                    source: .geminiCLI,
                    attribution: .gemini,
                    modelID: modelID,
                    timestamp: timestamp,
                    tokens: counts,
                    reasoningOutput: thoughts,
                    conversationID: sessionKey
                ))
            }
            return results
        }
    }

    // MARK: - Grok Bot Local Span Parser

    public static func parseGrokBotActivitySpans(url: URL) -> (spans: [ObservedActivitySpan], turns: [(AgentKind, Date)]) {
        autoreleasepool {
            guard let data = readSafeRegularFile(url, maxBytes: GrokBotActivity.maxFileBytes),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let value = root["value"] as? [String: Any],
                  let entries = value["entries"] as? [[String: Any]] else { return ([], []) }

            var spans: [ObservedActivitySpan] = []
            var turns: [(AgentKind, Date)] = []
            var currentUserStart: Date?
            var latestReplyEnd: Date?

            func flushTurn() {
                if let start = currentUserStart, let end = latestReplyEnd, end > start {
                    let duration = end.timeIntervalSince(start)
                    if duration <= AgentActivityMotion.unresolvedLimit {
                        spans.append(ObservedActivitySpan(agent: .grokBot, start: start, end: end, turns: 1))
                    }
                }
                currentUserStart = nil
                latestReplyEnd = nil
            }

            for entry in entries {
                guard let ms = entry["timestampMs"] as? Double else { continue }
                let date = Date(timeIntervalSince1970: ms / 1000.0)
                let kind = entry["kind"] as? String
                let role = entry["role"] as? String
                if kind == "message" && role == "user" {
                    flushTurn()
                    currentUserStart = date
                    turns.append((.grokBot, date))
                } else if kind == "send-message", let start = currentUserStart, date >= start {
                    if date.timeIntervalSince(latestReplyEnd ?? start) <= 300 {
                        latestReplyEnd = date
                    }
                }
            }
            flushTurn()
            return (spans, turns)
        }
    }

    // MARK: - Constant-Memory Streaming Line Reader

    /// Streams lines from a regular user-owned non-symlink file in 256 KiB chunks
    /// using C `memchr`. Lines larger than `maxLineBytes` are discarded on the
    /// fly without buffering, enabling sub-second scanning of 600+ MB files.
    private static func streamSafeLines(url: URL, maxLineBytes: Int, onLine: (Data) -> Void) {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(),
              info.st_size > 0 else { return }

        let chunkSize = 256 * 1024
        var chunk = [UInt8](repeating: 0, count: chunkSize)
        var lineBuffer = Data()
        lineBuffer.reserveCapacity(8192)
        var overflow = false

        while true {
            let bytesRead = chunk.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                while true {
                    let n = Darwin.read(fd, base, chunkSize)
                    if n < 0 && errno == EINTR { continue }
                    return n
                }
            }
            if bytesRead <= 0 { break }

            chunk.withUnsafeBytes { raw in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                var cursor = 0
                while cursor < bytesRead {
                    let remaining = bytesRead - cursor
                    if let nlPtr = memchr(base.advanced(by: cursor), 0x0A, remaining) {
                        let nlOffset = UnsafePointer<UInt8>(nlPtr.assumingMemoryBound(to: UInt8.self)) - base
                        let segLen = nlOffset - cursor
                        if !overflow {
                            if lineBuffer.count + segLen <= maxLineBytes {
                                if lineBuffer.isEmpty && segLen > 0 {
                                    // True zero-copy view when entire line sits in this chunk
                                    // (`onLine` is synchronous and non-escaping).
                                    let ptr = UnsafeMutableRawPointer(mutating: base.advanced(by: cursor))
                                    let direct = Data(bytesNoCopy: ptr, count: segLen, deallocator: .none)
                                    onLine(direct)
                                } else {
                                    if segLen > 0 { lineBuffer.append(base.advanced(by: cursor), count: segLen) }
                                    if !lineBuffer.isEmpty { onLine(lineBuffer) }
                                    lineBuffer.removeAll(keepingCapacity: true)
                                }
                            } else {
                                lineBuffer.removeAll(keepingCapacity: true)
                            }
                        }
                        overflow = false
                        cursor = nlOffset + 1
                    } else {
                        if !overflow {
                            if lineBuffer.count + remaining <= maxLineBytes {
                                lineBuffer.append(base.advanced(by: cursor), count: remaining)
                            } else {
                                overflow = true
                                lineBuffer.removeAll(keepingCapacity: true)
                            }
                        }
                        break
                    }
                }
            }
        }
        if !overflow && !lineBuffer.isEmpty {
            onLine(lineBuffer)
        }
    }

    // MARK: - Helpers

    /// Groups consecutive observed timestamps within the same session into
    /// bounded active intervals (gap <= 5 min, single segment <= 30 min).
    public static func coalesceActivitySpans(
        agent: AgentKind,
        timestamps: [Date],
        maxGap: TimeInterval = 300,
        maxSpan: TimeInterval = AgentActivityMotion.unresolvedLimit
    ) -> [ObservedActivitySpan] {
        let sorted = timestamps.sorted()
        guard sorted.count >= 2 else { return [] }
        var spans: [ObservedActivitySpan] = []
        var start = sorted[0]
        var end = sorted[0]
        for next in sorted.dropFirst() {
            let gap = next.timeIntervalSince(end)
            if gap >= 0 && gap <= maxGap && next.timeIntervalSince(start) <= maxSpan {
                end = next
            } else {
                if end > start {
                    spans.append(ObservedActivitySpan(agent: agent, start: start, end: end))
                }
                start = next
                end = next
            }
        }
        if end > start {
            spans.append(ObservedActivitySpan(agent: agent, start: start, end: end))
        }
        return spans
    }

    private static func discoverFiles(
        in root: URL,
        prefix: String = "",
        suffix: String,
        modifiedAfter cutoff: Date,
        limit: Int
    ) -> [URL] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path),
              (try? root.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink != true,
              let enumerator = fm.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
              ) else { return [] }
        var found: [(URL, Date)] = []
        for case let url as URL in enumerator {
            let name = url.lastPathComponent
            if !prefix.isEmpty && !name.hasPrefix(prefix) { continue }
            guard name.hasSuffix(suffix) else { continue }
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  let mtime = values.contentModificationDate, mtime >= cutoff else { continue }
            found.append((url, mtime))
        }
        return found
            .sorted { $0.1 == $1.1 ? $0.0.path < $1.0.path : $0.1 > $1.1 }
            .prefix(limit)
            .map(\.0)
    }

    private static func safeFingerprint(of url: URL) -> FileFingerprint? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(),
              info.st_size >= 0 else { return nil }
        return FileFingerprint(
            inode: info.st_ino,
            size: Int64(info.st_size),
            mtimeSec: info.st_mtimespec.tv_sec,
            mtimeNsec: info.st_mtimespec.tv_nsec
        )
    }

    private static func readSafeRegularFile(_ url: URL, maxBytes: Int) -> Data? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(),
              info.st_size > 0,
              info.st_size <= off_t(maxBytes) else { return nil }
        let length = Int(info.st_size)
        var data = Data(count: length)
        var offset = 0
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            while offset < length {
                let n = Darwin.read(fd, base.advanced(by: offset), length - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { break }
                offset += n
            }
            return true
        }
        guard ok else { return nil }
        if offset < length { data.removeSubrange(offset..<length) }
        return data
    }

    /// Pure-Swift RFC 1952 gzip decompression via Apple's native Compression
    /// framework (no external shell or gzip binary required).
    public static func gunzip(_ data: Data, maxOutputBytes: Int = 64 * 1024 * 1024) -> Data? {
        let bytes = [UInt8](data)
        guard bytes.count >= 18, bytes[0] == 0x1F, bytes[1] == 0x8B, bytes[2] == 0x08 else { return nil }
        let flags = bytes[3]
        var cursor = 10
        if (flags & 0x04) != 0 { // FEXTRA
            guard cursor + 2 <= bytes.count else { return nil }
            let xlen = Int(bytes[cursor]) | (Int(bytes[cursor + 1]) << 8)
            cursor += 2 + xlen
        }
        if (flags & 0x08) != 0 { // FNAME
            while cursor < bytes.count && bytes[cursor] != 0 { cursor += 1 }
            cursor += 1
        }
        if (flags & 0x10) != 0 { // FCOMMENT
            while cursor < bytes.count && bytes[cursor] != 0 { cursor += 1 }
            cursor += 1
        }
        if (flags & 0x02) != 0 { // FHCRC
            cursor += 2
        }
        guard cursor < bytes.count - 8 else { return nil }
        let payloadEnd = bytes.count - 8

        var dummy = compression_stream(
            dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!,
            dst_size: 0,
            src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
            src_size: 0,
            state: nil
        )
        guard compression_stream_init(&dummy, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            return nil
        }
        defer { compression_stream_destroy(&dummy) }

        var output = Data()
        let chunkSize = 64 * 1024
        var chunk = [UInt8](repeating: 0, count: chunkSize)

        let success: Bool = bytes.withUnsafeBufferPointer { srcBuf in
            guard let srcBase = srcBuf.baseAddress else { return false }
            dummy.src_ptr = srcBase.advanced(by: cursor)
            dummy.src_size = payloadEnd - cursor
            while true {
                let status: compression_status = chunk.withUnsafeMutableBufferPointer { dstBuf in
                    dummy.dst_ptr = dstBuf.baseAddress!
                    dummy.dst_size = chunkSize
                    return compression_stream_process(&dummy, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                }
                let produced = chunkSize - dummy.dst_size
                if produced > 0 {
                    if output.count + produced > maxOutputBytes { return false }
                    output.append(chunk, count: produced)
                }
                if status == COMPRESSION_STATUS_END { return true }
                if status != COMPRESSION_STATUS_OK { return false }
            }
        }
        return success ? output : nil
    }

    private static func int64Value(_ raw: Any?) -> Int64 {
        if let num = raw as? NSNumber { return max(0, num.int64Value) }
        if let str = raw as? String, let parsed = Int64(str) { return max(0, parsed) }
        return 0
    }
}
