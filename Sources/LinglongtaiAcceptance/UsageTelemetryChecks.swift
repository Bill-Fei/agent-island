import Foundation
import LinglongtaiShared

private final class MockGitHubTransport: GitHubHTTPTransport, @unchecked Sendable {
    var handler: (URLRequest) throws -> (Data, Int)
    var requests: [URLRequest] = []

    init(handler: @escaping (URLRequest) throws -> (Data, Int)) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let (data, status) = try handler(request)
        let url = request.url ?? URL(string: "https://api.github.com")!
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        return (data, response)
    }
}

func runUsageTelemetryChecks(check: (String, Bool) -> Void) {
    // 1. TokenCounts arithmetic & compact formatting
    let counts = TokenCounts(input: 120_000, output: 30_000, cacheRead: 1_500_000, cacheWrite: 50_000)
    check("usage: token counts clamp negatives and compute fresh/total",
          counts.freshTotal == 150_000 && counts.total == 1_700_000 &&
          TokenCounts(input: -5, output: -1, cacheRead: -9, cacheWrite: -2).total == 0)
    check("usage: compact token formatter formats K/M/B cleanly",
          TokenFormatter.compact(0) == "0" &&
          TokenFormatter.compact(842) == "842" &&
          TokenFormatter.compact(12_400) == "12.4K" &&
          TokenFormatter.compact(1_850_000) == "1.9M")

    // 2. Model display normalization
    check("usage: model catalog normalizes Claude, GPT, Gemini, DeepSeek and strips provider prefix",
          ModelDisplayCatalog.describe("claude-opus-5-6").displayName == "Claude Opus 5.6" &&
          ModelDisplayCatalog.describe("apinebula/claude-sonnet-5-6").displayName == "Claude Sonnet 5.6" &&
          ModelDisplayCatalog.describe("claude-opus-5-5-medium").displayName == "Claude Opus 5.5 (Medium)" &&
          ModelDisplayCatalog.describe("gpt-6.3-astra").displayName == "GPT-6.3 Astra" &&
          ModelDisplayCatalog.describe("gemini-4-neon-xhigh").displayName == "Gemini 4 Neon (XHigh)" &&
          ModelDisplayCatalog.describe("deepseek-flash").displayName == "DeepSeek Flash")

    // 3. Claude Code parser deduplicates streaming chunks by message.id
    let claudeJSONL = """
    {"type":"assistant","timestamp":"2026-12-24T01:00:00.000Z","message":{"id":"msg_01DUP","model":"claude-opus-5-6","usage":{"input_tokens":10,"output_tokens":50,"cache_read_input_tokens":1000,"cache_creation_input_tokens":200}}}
    {"type":"assistant","timestamp":"2026-12-24T01:00:02.000Z","message":{"id":"msg_01DUP","model":"claude-opus-5-6","usage":{"input_tokens":10,"output_tokens":420,"cache_read_input_tokens":1000,"cache_creation_input_tokens":200}}}
    {"type":"assistant","timestamp":"2026-12-24T01:00:05.000Z","message":{"id":"msg_01ONLY","model":"claude-sonnet-5-6","usage":{"input_tokens":500,"output_tokens":300,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}}
    {"corrupted json line
    """
    let claudeRecs = ModelTokenUsageScanner.parseClaudeData(Data(claudeJSONL.utf8))
    let dupRec = claudeRecs.first { $0.dedupeKey == "resp:msg_01DUP" }
    check("usage: Claude streaming chunks deduplicate keeping final max token counts",
          claudeRecs.count == 2 && dupRec?.tokens.output == 420 && dupRec?.tokens.total == 1630)

    // 4. Codex parser ignores repeated unchanged total_token_usage and subtracts cached from input
    let codexJSONL = """
    {"type":"turn_context","timestamp":"2026-12-24T02:00:00.000Z","payload":{"model":"gpt-6.3-astra"}}
    {"ordinal":1,"type":"event_msg","timestamp":"2026-12-24T02:00:10.000Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":40000,"cached_input_tokens":0,"cache_write_input_tokens":0,"output_tokens":20,"total_tokens":40020}}}}
    {"ordinal":2,"type":"event_msg","timestamp":"2026-12-24T02:00:20.000Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":40000,"cached_input_tokens":0,"cache_write_input_tokens":0,"output_tokens":20,"total_tokens":40020}}}}
    {"ordinal":3,"type":"event_msg","timestamp":"2026-12-24T02:01:00.000Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":81000,"cached_input_tokens":40000,"cache_write_input_tokens":0,"output_tokens":120,"total_tokens":81120}}}}
    """
    let codexRecs = ModelTokenUsageScanner.parseCodexData(Data(codexJSONL.utf8))
    check("usage: Codex ignores duplicate total snapshots and computes disjoint uncached/cached input",
          codexRecs.count == 2 &&
          codexRecs[0].tokens == TokenCounts(input: 40000, output: 20, cacheRead: 0, cacheWrite: 0) &&
          codexRecs[1].tokens == TokenCounts(input: 1000, output: 100, cacheRead: 40000, cacheWrite: 0) &&
          codexRecs[1].modelID == "gpt-6.3-astra")

    // 5. Magpie parser + exact cross-source deduplication against Claude Code
    let magpieJSONL = """
    {"route_id":1,"t":"2026-12-24T01:00:02.100Z","agent":"claude","model":"claude-opus-5-6","served":"gpt-6.3-astra","in":10,"out":420,"cache_read":1000,"cache_write":200,"ms":4200,"status":200,"response_id":"msg_01DUP"}
    {"route_id":2,"t":"2026-12-24T03:00:00.000Z","agent":"node","model":"gpt-image-2.6","served":null,"in":198,"out":765,"cache_read":0,"cache_write":0,"ms":12000,"status":200,"response_id":"chatcmpl_node1"}
    {"route_id":3,"t":"2026-12-24T02:01:02.000Z","agent":"codex","model":"gpt-6.3-astra","served":"gpt-6.3-astra","in":1000,"out":100,"cache_read":40000,"cache_write":0,"ms":3000,"status":200,"response_id":"resp_codex1"}
    """
    let magpieRecs = ModelTokenUsageScanner.parseMagpieData(Data(magpieJSONL.utf8))
    check("usage: Magpie handles null served fallback and attributes node to magpie-router",
          magpieRecs.count == 3 &&
          magpieRecs[1].modelID == "gpt-image-2.6" &&
          magpieRecs[1].attribution == .magpieRouter)

    let (merged, removed) = ModelTokenUsageScanner.deduplicate(claudeRecs + codexRecs + magpieRecs)
    let winningDup = merged.first { $0.dedupeKey == "resp:msg_01DUP" }
    check("usage: cross-source dedup removes Claude+Magpie overlap and preserves Magpie served model",
          winningDup?.source == .magpie && winningDup?.modelID == "gpt-6.3-astra" &&
          removed == 2 && merged.count == 5)

    // 6. Antigravity transcript parser extracts tokens, turns and bounded local spans
    let agyJSONL = """
    {"step_index":0,"type":"USER_INPUT","created_at":"2026-12-24T04:00:00Z"}
    {"step_index":1,"type":"PLANNER_RESPONSE","created_at":"2026-12-24T04:00:10Z","model":"gemini-4-neon-xhigh","input_tokens":12000,"cache_read_tokens":0,"output_tokens":500}
    {"step_index":2,"type":"PLANNER_RESPONSE","created_at":"2026-12-24T04:01:10Z","model":"gemini-4-neon-xhigh","input_tokens":1500,"cache_read_tokens":12500,"output_tokens":400}
    """
    let agyParsed = ModelTokenUsageScanner.parseAntigravityData(Data(agyJSONL.utf8))
    check("usage: Antigravity parser extracts tokens, user turn and active span",
          agyParsed.0.count == 2 && agyParsed.2.count == 1 &&
          agyParsed.1.count == 1 && Int(agyParsed.1[0].end.timeIntervalSince(agyParsed.1[0].start)) == 70)

    // 7. Multi-day ledger: cross-midnight clipping, 6-agent union work duration, privacy guard & persistence
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = TimeZone(secondsFromGMT: 0)!
    let day1End = AntigravityActivity.parseTimestamp("2026-12-23T23:59:30Z")!
    let day2Start = AntigravityActivity.parseTimestamp("2026-12-24T00:00:30Z")!
    let taskHook = UUID()
    let hookEvents: [AgentEvent] = [
        AgentEvent(type: "upsert", id: taskHook, agent: "Claude", status: .running, createdAt: day1End, sourceEvent: "UserPromptSubmit", sessionID: "s1"),
        AgentEvent(type: "upsert", id: taskHook, agent: "Claude", status: .completed, createdAt: day2Start, sourceEvent: "Stop", sessionID: "s1")
    ]
    // Overlapping local Antigravity span on day 2 (00:00:10 -> 00:00:50) -> union with Hook (00:00:00 -> 00:00:30) = 50s!
    let overlapSpan = ModelTokenUsageScanner.ObservedActivitySpan(
        agent: .antigravity,
        start: AntigravityActivity.parseTimestamp("2026-12-24T00:00:10Z")!,
        end: AntigravityActivity.parseTimestamp("2026-12-24T00:00:50Z")!
    )
    let doubaoTask = UUID()
    let localActs = [
        LocalActivityEvent(agent: .doubao, taskID: doubaoTask, status: .running, timestamp: AntigravityActivity.parseTimestamp("2026-12-24T05:00:00Z")!),
        LocalActivityEvent(agent: .doubao, taskID: doubaoTask, status: .completed, timestamp: AntigravityActivity.parseTimestamp("2026-12-24T05:01:00Z")!)
    ]
    let built = DailyUsageAggregator.buildDailyRecords(
        tokenRecords: merged + agyParsed.0,
        hookEvents: hookEvents,
        localSpans: [overlapSpan],
        localTurnDates: [],
        localActivityEvents: localActs,
        deviceId: "mac-a1b2c3",
        now: AntigravityActivity.parseTimestamp("2026-12-24T06:00:00Z")!,
        calendar: utc
    )
    let d1 = built["2026-12-23"]
    let d2 = built["2026-12-24"]
    check("usage: cross-midnight hook work clips accurately across consecutive local days",
          d1?.workDuration.totalSeconds == 30 && d2?.workDuration.hookConfirmedSeconds == 30)
    // Day 2: Hook [00:00:00, 00:00:30] (30s) U Antigravity [00:00:10, 00:00:50] (40s) = 50s + Doubao [05:00:00, 05:01:00] (60s) = 110s!
    check("usage: parallel Hook + Local work counts union once and flags Doubao without token telemetry",
          d2?.workDuration.totalSeconds == 110 &&
          d2?.workDuration.localObservedSeconds == 100 &&
          d2?.tokens.agentsWithoutTokenTelemetry.contains("doubao") == true)

    // Privacy guard & atomic persistence
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("island-usage-test-\(UUID().uuidString)", isDirectory: true)
    let ledgerStore = DailyUsageLedgerStore(baseDirectory: tmpDir)
    if let d2, let encoded = try? DailyUsageLedgerStore.encodeSanitized(d2) {
        check("usage: privacy guard approves clean sanitized daily JSON",
              DailyUsagePrivacyGuard.validate(jsonData: encoded))
    } else {
        check("usage: privacy guard approves clean sanitized daily JSON", false)
    }
    let taintedJSON = Data(#"{"schemaVersion":1,"date":"2026-12-24","title":"secret chat"}"#.utf8)
    let nestedTaintedJSON = Data(#"{"schemaVersion":1,"date":"2026-12-24","tokens":{"prompt":"leak"}}"#.utf8)
    check("usage: privacy guard blocks top-level and nested forbidden keys",
          !DailyUsagePrivacyGuard.validate(jsonData: taintedJSON) &&
          !DailyUsagePrivacyGuard.validate(jsonData: nestedTaintedJSON))

    let changed = (try? ledgerStore.saveMerged(built)) ?? []
    let reloaded = ledgerStore.loadAllDailyRecords()
    check("usage: atomic ledger save and reload preserves multi-day records",
          changed.count == 2 && reloaded.count == 2)
    // Preserves history when a newer scan has lower numbers due to rotated logs
    if let existingD2 = reloaded.first(where: { $0.date == "2026-12-24" }) {
        let smaller = DailyUsageRecord(date: "2026-12-24", timezone: "UTC", deviceId: "mac-a1b2c3")
        let preserved = DailyUsageAggregator.mergePreservingHistory(existing: existingD2, fresh: smaller)
        check("usage: history merge retains high-water counts if client logs rotate",
              preserved.tokens.total == existingD2.tokens.total &&
              preserved.workDuration.totalSeconds == existingD2.workDuration.totalSeconds)
    }

    // Local activity JSONL: appendLocalActivity writes compact single-line JSONL, and
    // readLocalActivities decodes both compact lines and legacy pretty-printed multi-line records.
    let oldAct = LocalActivityEvent(
        agent: .doubao,
        taskID: UUID(),
        status: .running,
        timestamp: AntigravityActivity.parseTimestamp("2026-12-23T01:00:00Z")!
    )
    let legacyPrettyAct = LocalActivityEvent(
        agent: .grokBot,
        taskID: UUID(),
        status: .completed,
        timestamp: AntigravityActivity.parseTimestamp("2026-12-24T04:00:00Z")!
    )
    let compactAct = LocalActivityEvent(
        agent: .doubao,
        taskID: UUID(),
        status: .running,
        timestamp: AntigravityActivity.parseTimestamp("2026-12-24T05:30:00Z")!
    )
    if let legacyPretty = try? DailyUsageLedgerStore.makeEncoder().encode(legacyPrettyAct),
       let oldPretty = try? DailyUsageLedgerStore.makeEncoder().encode(oldAct) {
        var seed = oldPretty
        seed.append(0x0A)
        seed.append(Data("{corrupted partial line\n".utf8))
        seed.append(legacyPretty)
        seed.append(0x0A)
        try? seed.write(to: ledgerStore.localActivityURL)
    }
    ledgerStore.appendLocalActivity(compactAct)
    let rawAfterAppend = (try? String(contentsOf: ledgerStore.localActivityURL, encoding: .utf8)) ?? ""
    let lastNonEmptyLine = rawAfterAppend.split(separator: "\n", omittingEmptySubsequences: true).last.map(String.init) ?? ""
    let readCutoff = AntigravityActivity.parseTimestamp("2026-12-24T00:00:00Z")!
    let decodedActs = ledgerStore.readLocalActivities(since: readCutoff)
    check("usage: appendLocalActivity writes single-line JSONL and readLocalActivities recovers legacy multi-line records",
          lastNonEmptyLine.hasPrefix("{") && lastNonEmptyLine.hasSuffix("}") &&
          decodedActs.count == 2 &&
          decodedActs.contains(where: { $0.taskID == legacyPrettyAct.taskID && $0.agent == .grokBot }) &&
          decodedActs.contains(where: { $0.taskID == compactAct.taskID && $0.agent == .doubao }))

    try? FileManager.default.removeItem(at: tmpDir)

    // 8. GitHub sync safety, public-repo blocking, 409 retry, unchanged skip, offline queue
    final class ResultBox: @unchecked Sendable {
        var items: [(String, Bool)] = []
        func record(_ name: String, _ ok: Bool) { items.append((name, ok)) }
    }
    let box = ResultBox()
    let sem = DispatchSemaphore(value: 0)
    Task {
        guard let sampleDay = d2 else {
            box.record("sync: sample day fixture exists", false)
            sem.signal()
            return
        }
        box.record("sync: remote path isolates per-device files to avoid multi-Mac conflicts",
                   GitHubUsageSyncClient.remotePath(for: sampleDay) == "records/2026/12/2026-12-24.mac-a1b2c3.json")
        box.record("sync: repo and branch validators reject traversal and malformed names",
                   GitHubSyncConfig.isValidRepository("Bill-Fei/agent-island-usage") &&
                   !GitHubSyncConfig.isValidRepository("invalid-repo") &&
                   GitHubSyncConfig.isValidBranch("main") &&
                   !GitHubSyncConfig.isValidBranch("../escape"))

        // Case A: Public repository must be blocked by default
        let publicTransport = MockGitHubTransport { req in
            if req.url?.path == "/repos/Bill-Fei/public-repo" {
                return (Data(#"{"full_name":"Bill-Fei/public-repo","private":false,"default_branch":"main","permissions":{"push":true}}"#.utf8), 200)
            }
            return (Data(), 404)
        }
        let publicClient = GitHubUsageSyncClient(transport: publicTransport)
        let publicCfg = GitHubSyncConfig(enabled: true, repository: "Bill-Fei/public-repo", branch: "main", allowPublicRepository: false)
        do {
            _ = try await publicClient.syncRecords([sampleDay], config: publicCfg, token: "tok")
            box.record("sync: public repo is blocked unless explicitly confirmed", false)
        } catch let err as GitHubSyncError {
            box.record("sync: public repo is blocked unless explicitly confirmed",
                       err == .publicRepositoryBlocked("Bill-Fei/public-repo"))
        } catch {
            box.record("sync: public repo is blocked unless explicitly confirmed", false)
        }

        // Case B: Private repo with HTTP 409 conflict retries once and succeeds; second sync skips unchanged
        var putAttempts = 0
        let privateTransport = MockGitHubTransport { req in
            let path = req.url?.path ?? ""
            if req.httpMethod == "GET" && path == "/repos/Bill-Fei/agent-island-usage" {
                return (Data(#"{"full_name":"Bill-Fei/agent-island-usage","private":true,"default_branch":"main","permissions":{"push":true}}"#.utf8), 200)
            }
            if req.httpMethod == "GET" && path.contains("/contents/records/") {
                let sha = putAttempts == 0 ? "sha_old" : "sha_new"
                return (Data("{\"sha\":\"\(sha)\"}".utf8), 200)
            }
            if req.httpMethod == "PUT" && path.contains("/contents/records/") {
                putAttempts += 1
                return (Data("{}".utf8), putAttempts == 1 ? 409 : 200)
            }
            return (Data(), 404)
        }
        let privateClient = GitHubUsageSyncClient(transport: privateTransport)
        let privateCfg = GitHubSyncConfig(enabled: true, repository: "Bill-Fei/agent-island-usage", branch: "main")
        if let (afterFirst, report1) = try? await privateClient.syncRecords([sampleDay], config: privateCfg, token: "tok") {
            box.record("sync: 409 optimistic-lock conflict retries once and uploads cleanly",
                       putAttempts == 2 && report1.uploadedDates == ["2026-12-24"] && afterFirst.lastSyncedHashes["2026-12-24"] != nil)
            let beforeSecondCount = privateTransport.requests.count
            if let (_, report2) = try? await privateClient.syncRecords([sampleDay], config: afterFirst, token: "tok") {
                box.record("sync: unchanged daily record skips redundant PUT",
                           report2.uploadedDates.isEmpty && report2.skippedUnchangedDates == ["2026-12-24"] &&
                           privateTransport.requests.count == beforeSecondCount + 1)
            } else {
                box.record("sync: unchanged daily record skips redundant PUT", false)
            }
        } else {
            box.record("sync: 409 optimistic-lock conflict retries once and uploads cleanly", false)
        }

        // Case C: Offline failure preserves pendingDates queue
        let offlineTransport = MockGitHubTransport { req in
            if req.httpMethod == "GET" && req.url?.path == "/repos/Bill-Fei/agent-island-usage" {
                return (Data(#"{"full_name":"Bill-Fei/agent-island-usage","private":true,"default_branch":"main","permissions":{"push":true}}"#.utf8), 200)
            }
            throw GitHubSyncError.networkOffline
        }
        let offlineClient = GitHubUsageSyncClient(transport: offlineTransport)
        if let (afterOffline, offReport) = try? await offlineClient.syncRecords([sampleDay], config: privateCfg, token: "tok") {
            box.record("sync: offline upload queues failed date for later retry",
                       offReport.failedDates == ["2026-12-24"] && afterOffline.pendingDates == ["2026-12-24"])
        } else {
            box.record("sync: offline upload queues failed date for later retry", false)
        }

        sem.signal()
    }
    sem.wait()
    for (name, ok) in box.items { check(name, ok) }

    // 10. Incremental HookEventLedgerState matches batch extraction across appends & rotation
    do {
        let perfRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("island-usage-perf-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: perfRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: perfRoot) }

        let eventsURL = perfRoot.appendingPathComponent("events.jsonl")
        let id1 = UUID()
        let id2 = UUID()
        let t0 = Date(timeIntervalSince1970: 1_766_534_400)
        let ev1 = AgentEvent(type: "upsert", id: id1, agent: "Claude", title: "t1", status: .running,
                             createdAt: t0, sourceEvent: "UserPromptSubmit", sessionID: "s1")
        let ev2 = AgentEvent(type: "upsert", id: id1, agent: "Claude", title: "t1", status: .completed,
                             createdAt: t0.addingTimeInterval(120), sourceEvent: "Stop", sessionID: "s1")
        let ev3 = AgentEvent(type: "upsert", id: id2, agent: "Codex", title: "t2", status: .running,
                             createdAt: t0.addingTimeInterval(200), sourceEvent: "UserPromptSubmit", sessionID: "s2")
        let ev4 = AgentEvent(type: "upsert", id: id2, agent: "Codex", title: "t2", status: .completed,
                             createdAt: t0.addingTimeInterval(260), sourceEvent: "Stop", sessionID: "s2")
        let enc = JSONEncoder()
        func line(_ e: AgentEvent) -> Data { (try! enc.encode(e)) + Data([0x0A]) }

        try (line(ev1) + line(ev2)).write(to: eventsURL)
        var ledger = HookEventLedgerState()
        let changed1 = ledger.ingest(eventsURL: eventsURL)
        let changedIdle = ledger.ingest(eventsURL: eventsURL)
        check("ledger: incremental ingest detects initial bytes and skips unchanged polls",
              changed1 && !changedIdle && ledger.intervals.count == 1 && ledger.turns.count == 1)

        if let h = try? FileHandle(forWritingTo: eventsURL) {
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: line(ev3) + line(ev4))
            try? h.close()
        }
        let changed2 = ledger.ingest(eventsURL: eventsURL)
        let batch = DailyUsageAggregator.extractHookIntervals(from: [ev1, ev2, ev3, ev4])
        check("ledger: appended hook events match batch extraction exactly",
              changed2 && ledger.intervals.count == batch.intervals.count &&
              ledger.turns.count == batch.turns.count &&
              Int(DailyUsageAggregator.unionDuration(ledger.intervals.map(\.1)).rounded()) == 180)

        // Truncate/replace file: state resets cleanly instead of keeping stale intervals.
        try (line(ev3) + line(ev4)).write(to: eventsURL, options: .atomic)
        let changedReset = ledger.ingest(eventsURL: eventsURL)
        check("ledger: truncated/replaced events.jsonl resets incremental state cleanly",
              changedReset && ledger.intervals.count == 1 &&
              Int(DailyUsageAggregator.unionDuration(ledger.intervals.map(\.1)).rounded()) == 60)

        // 11. ModelTokenUsageScanner unchanged-window fast-path skips redundant materialization
        let scanRoot = perfRoot.appendingPathComponent("fast-scan", isDirectory: true)
        let mpDir = scanRoot.appendingPathComponent("magpie", isDirectory: true)
        try FileManager.default.createDirectory(at: mpDir, withIntermediateDirectories: true)
        let now = Date()
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let row1 = #"{"t":"\#(iso.string(from: now.addingTimeInterval(-60)))","agent":"claude-code","served":"claude-opus-4-6","in":100,"out":50,"cache_read":0,"cache_write":0,"response_id":"fast_1"}"# + "\n"
        let usageFile = mpDir.appendingPathComponent("usage.jsonl")
        try Data(row1.utf8).write(to: usageFile)

        let emptyDir = scanRoot.appendingPathComponent("empty", isDirectory: true)
        let roots = ModelTokenUsageScanner.SourceRoots(
            magpieDirectory: mpDir,
            claudeProjectsDirectory: emptyDir,
            codexSessionsDirectory: emptyDir,
            antigravityRoots: [],
            grokBotDirectory: emptyDir
        )
        var scanner = ModelTokenUsageScanner(roots: roots, lookbackDays: 35, stateURL: scanRoot.appendingPathComponent("state.json"))
        let first = scanner.scan(now: now, windowDays: 7, skipBuildIfUnchanged: true, persistImmediately: true)
        let second = scanner.scan(now: now, windowDays: 7, skipBuildIfUnchanged: true, persistImmediately: false)
        let thirdFull = scanner.scan(now: now, windowDays: nil, skipBuildIfUnchanged: true, persistImmediately: true)
        let fourthBackTo7 = scanner.scan(now: now, windowDays: 7, skipBuildIfUnchanged: true, persistImmediately: false)
        check("scanner: skipBuildIfUnchanged short-circuits unchanged window and survives 35d->7d alternation",
              !first.unchangedSinceLastScan && first.records.count == 1 &&
              second.unchangedSinceLastScan &&
              !thirdFull.unchangedSinceLastScan &&
              fourthBackTo7.unchangedSinceLastScan)

        // 12. Dynamic discovery of Orca-hosted Antigravity session roots created after scanner init
        let orcaSessionsDir = scanRoot.appendingPathComponent("orca-agy-sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: orcaSessionsDir, withIntermediateDirectories: true)
        let orcaRoots = ModelTokenUsageScanner.SourceRoots(
            magpieDirectory: emptyDir,
            claudeProjectsDirectory: emptyDir,
            codexSessionsDirectory: emptyDir,
            antigravityRoots: [],
            antigravitySessionContainers: [orcaSessionsDir],
            grokBotDirectory: emptyDir
        )
        var orcaScanner = ModelTokenUsageScanner(roots: orcaRoots, lookbackDays: 35, stateURL: scanRoot.appendingPathComponent("orca-state.json"))
        let beforeOrca = orcaScanner.scan(now: now, windowDays: 7, skipBuildIfUnchanged: true, persistImmediately: true)
        let newSessionLogs = orcaSessionsDir
            .appendingPathComponent("new-orca-hash/brain/b18fb8ff-a722-4631-9a41-ea8ba8661198/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: newSessionLogs, withIntermediateDirectories: true)
        let orcaTranscript = """
        {"step_index":0,"type":"USER_INPUT","created_at":"\(iso.string(from: now.addingTimeInterval(-30)))"}
        {"step_index":1,"type":"PLANNER_RESPONSE","created_at":"\(iso.string(from: now.addingTimeInterval(-10)))","model":"gemini-4-neon-high","input_tokens":3000,"cache_read_tokens":45000,"output_tokens":900}
        """ + "\n"
        try Data(orcaTranscript.utf8).write(to: newSessionLogs.appendingPathComponent("transcript.jsonl"))
        let afterOrca = orcaScanner.scan(now: now, windowDays: 7, skipBuildIfUnchanged: true, persistImmediately: true)
        check("scanner: dynamically discovers newly created Orca agy-sessions transcripts for Antigravity tokens",
              beforeOrca.records.isEmpty &&
              !afterOrca.unchangedSinceLastScan &&
              afterOrca.records.count == 1 &&
              afterOrca.records.first?.attribution == .antigravity &&
              afterOrca.records.first?.tokens.total == 48_900 &&
              afterOrca.localTurnDates.count == 1)

        // 13. Gemini CLI session-*.json token scanner & Magpie gemini attribution
        let geminiTmpDir = scanRoot.appendingPathComponent("gemini-tmp", isDirectory: true)
        let geminiChatsDir = geminiTmpDir.appendingPathComponent("projhash123/chats", isDirectory: true)
        try FileManager.default.createDirectory(at: geminiChatsDir, withIntermediateDirectories: true)
        let geminiSessionJSON = """
        {
          "sessionId": "gcli-sess-01",
          "projectHash": "projhash123",
          "startTime": "\(iso.string(from: now.addingTimeInterval(-120)))",
          "lastUpdated": "\(iso.string(from: now.addingTimeInterval(-10)))",
          "messages": [
            {"id":"u1","timestamp":"\(iso.string(from: now.addingTimeInterval(-100)))","type":"user","content":"GEMINI_SECRET_PROMPT"},
            {"id":"g1","timestamp":"\(iso.string(from: now.addingTimeInterval(-80)))","type":"gemini","model":"gemini-2.5-pro","content":"GEMINI_SECRET_REPLY","tokens":{"input":20000,"output":400,"cached":15000,"thoughts":300,"tool":200,"total":20900}},
            {"id":"e1","timestamp":"\(iso.string(from: now.addingTimeInterval(-20)))","type":"error","content":"ignore me"}
          ]
        }
        """
        try Data(geminiSessionJSON.utf8).write(to: geminiChatsDir.appendingPathComponent("session-2026-12-24T04-00-abc.json"))
        let geminiRoots = ModelTokenUsageScanner.SourceRoots(
            magpieDirectory: emptyDir,
            claudeProjectsDirectory: emptyDir,
            codexSessionsDirectory: emptyDir,
            antigravityRoots: [],
            grokBotDirectory: emptyDir,
            geminiCLITmpDirectory: geminiTmpDir
        )
        var geminiScanner = ModelTokenUsageScanner(roots: geminiRoots, lookbackDays: 35, stateURL: scanRoot.appendingPathComponent("gemini-state.json"))
        let geminiScan = geminiScanner.scan(now: now, windowDays: 7, skipBuildIfUnchanged: false, persistImmediately: true)
        let gRec = geminiScan.records.first
        check("scanner: Gemini CLI session JSON extracts disjoint tokens (uncached+tool, output+thoughts, cached) and Magpie maps gemini",
              geminiScan.records.count == 1 &&
              gRec?.source == .geminiCLI &&
              gRec?.attribution == .gemini &&
              gRec?.modelID == "gemini-2.5-pro" &&
              gRec?.tokens == TokenCounts(input: 5200, output: 700, cacheRead: 15000, cacheWrite: 0) &&
              gRec?.tokens.total == 20900 &&
              gRec?.reasoningOutput == 300 &&
              UsageAttribution.fromMagpieAgent("gemini-cli") == .gemini)
    } catch {
        check("perf: incremental ledger & fast-path scanner check threw unexpectedly", false)
    }
}
