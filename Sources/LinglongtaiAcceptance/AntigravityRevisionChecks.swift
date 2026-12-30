import Foundation
import LinglongtaiShared
import SQLite3

/// Antigravity is observed through its local SQLite metadata and transcript
/// tool-call names, never modifying `hooks.json` or permission decisions.
func runAntigravityRevisionChecks(check: (String, Bool) -> Void) {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    check("agy: parses Go microsecond RFC3339 timestamps",
          AntigravityActivity.parseTimestamp("2026-11-30 00:35:48.548398+00:00") != nil &&
          AntigravityActivity.parseTimestamp("2026-11-30T08:35:48+08:00") != nil &&
          AntigravityActivity.parseTimestamp("2026-11-30T00:35:48Z") != nil)
    check("agy: rejects Go zero time",
          AntigravityActivity.parseTimestamp("0001-01-01 00:00:00+00:00") == nil)

    func makeObs(
        runStatus: String = "CASCADE_RUN_STATUS_RUNNING",
        killed: Bool = false,
        age: TimeInterval = 5,
        steps: [AntigravityActivity.StepRecord],
        tools: [Int: String] = [:]
    ) -> AntigravityActivity.Observation {
        let modified = now.addingTimeInterval(-age)
        return AntigravityActivity.Observation(
            conversationID: "f343e44a-7080-4e72-88b8-5a4ecee25b8c",
            turnKey: "step:0",
            runStatus: runStatus,
            killed: killed,
            lastModifiedAt: modified,
            userInputAt: modified.addingTimeInterval(-2),
            userStepIdx: 0,
            steps: steps,
            toolNamesByStep: tools,
            modelName: "gemini-4-carbon-medium"
        )
    }

    check("agy: running generic tool step shows classified verb",
          AntigravityActivity.phase(of: makeObs(steps: [.init(idx: 1, stepType: 15, status: 3), .init(idx: 2, stepType: 132, status: 2)], tools: [2: "run_command"]), now: now)
              == .running(detail: "正在执行命令"))
    check("agy: step status 9 (WAITING) requests user approval in app",
          AntigravityActivity.phase(of: makeObs(steps: [.init(idx: 1, stepType: 15, status: 3), .init(idx: 2, stepType: 132, status: 9)], tools: [2: "run_command"]), now: now)
              == .waiting(askingQuestion: false))
    check("agy: ask_question waiting step distinguishes question from permission",
          AntigravityActivity.phase(of: makeObs(steps: [.init(idx: 1, stepType: 138, status: 9)]), now: now)
              == .waiting(askingQuestion: true))
    check("agy: mid-turn tool error followed by planner recovery completes cleanly",
          AntigravityActivity.phase(
              of: makeObs(
                  runStatus: "CASCADE_RUN_STATUS_IDLE",
                  steps: [
                      .init(idx: 1, stepType: 15, status: 3),
                      .init(idx: 2, stepType: 132, status: 7),
                      .init(idx: 3, stepType: 15, status: 3)
                  ],
                  tools: [2: "read_file"]
              ),
              now: now
          ) == .finished)
    check("agy: terminal error step fails the turn",
          AntigravityActivity.phase(
              of: makeObs(
                  runStatus: "CASCADE_RUN_STATUS_IDLE",
                  steps: [.init(idx: 1, stepType: 17, status: 7)]
              ),
              now: now
          ) == .failed)
    check("agy: killed or canceled turn reports cancelled",
          AntigravityActivity.phase(of: makeObs(killed: true, steps: [.init(idx: 1, stepType: 132, status: 2)]), now: now) == .cancelled &&
          AntigravityActivity.phase(of: makeObs(runStatus: "CASCADE_RUN_STATUS_IDLE", steps: [.init(idx: 1, stepType: 132, status: 6)]), now: now) == .cancelled)
    if case .unknown = AntigravityActivity.phase(of: makeObs(age: 600, steps: [.init(idx: 1, stepType: 132, status: 2)]), now: now) {
        check("agy: stale running turn reports unknown, never completed", true)
    } else {
        check("agy: stale running turn reports unknown, never completed", false)
    }

    // End-to-end SQLite + transcript fixture with privacy sentinels.
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("linglongtai-agy-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: base) }
    let convDir = base.appendingPathComponent("conversations", isDirectory: true)
    let convID = "f343e44a-7080-4e72-88b8-5a4ecee25b8c"
    let childID = "9d6aafb3-6ef9-4319-938c-ac4316f5bd05"
    let logDir = base.appendingPathComponent("brain/\(convID)/.system_generated/logs", isDirectory: true)
    try? FileManager.default.createDirectory(at: convDir, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)

    let secret = "AGY_PRIVACY_SENTINEL_SECRET"
    let isoFormatter = ISO8601DateFormatter()
    let modStr = isoFormatter.string(from: now.addingTimeInterval(-3))
    let userStr = isoFormatter.string(from: now.addingTimeInterval(-8))

    var sumDB: OpaquePointer?
    check("agy: summary sqlite opens", sqlite3_open(base.appendingPathComponent("conversation_summaries.db").path, &sumDB) == SQLITE_OK)
    let sumSQL = """
    CREATE TABLE conversation_summaries (
        conversation_id text PRIMARY KEY,
        title text NOT NULL DEFAULT '',
        preview text NOT NULL DEFAULT '',
        step_count integer NOT NULL DEFAULT 0,
        last_modified_time datetime NOT NULL,
        workspace_uris text NOT NULL,
        status text NOT NULL DEFAULT '',
        parent_conversation_id text NOT NULL DEFAULT '',
        nesting_depth integer NOT NULL DEFAULT 0,
        killed numeric NOT NULL DEFAULT 0,
        last_user_input_time datetime NOT NULL
    );
    INSERT INTO conversation_summaries VALUES ('\(convID)', '真实 Antigravity 标题', '\(secret)', 5, '\(modStr)', 'file:///private/\(secret)', 'CASCADE_RUN_STATUS_RUNNING', '', 0, 0, '\(userStr)');
    INSERT INTO conversation_summaries VALUES ('\(childID)', '子代理标题', '\(secret)', 3, '\(modStr)', '', 'CASCADE_RUN_STATUS_RUNNING', '\(convID)', 1, 0, '0001-01-01 00:00:00+00:00');
    """
    check("agy: summary sqlite seeded", sqlite3_exec(sumDB, sumSQL, nil, nil, nil) == SQLITE_OK)
    sqlite3_close(sumDB)

    var stepDB: OpaquePointer?
    check("agy: conversation sqlite opens", sqlite3_open(convDir.appendingPathComponent("\(convID).db").path, &stepDB) == SQLITE_OK)
    let stepSQL = """
    CREATE TABLE steps (idx integer PRIMARY KEY, step_type integer NOT NULL DEFAULT 0, status integer NOT NULL DEFAULT 0, step_payload blob);
    INSERT INTO steps VALUES (0, 14, 3, '\(secret)');
    INSERT INTO steps VALUES (1, 15, 3, '\(secret)');
    INSERT INTO steps VALUES (2, 132, 3, '\(secret)');
    INSERT INTO steps VALUES (3, 132, 3, '\(secret)');
    INSERT INTO steps VALUES (4, 132, 9, '\(secret)');
    """
    check("agy: conversation steps seeded", sqlite3_exec(stepDB, stepSQL, nil, nil, nil) == SQLITE_OK)
    sqlite3_close(stepDB)

    let transcript = """
    {"step_index":0,"type":"USER_INPUT","status":"DONE","content":"\(secret)"}
    {"step_index":1,"type":"PLANNER_RESPONSE","status":"DONE","model":"gemini-4-carbon-medium","thinking":"\(secret)","tool_calls":[{"name":"update_focus","args":{"focus":"\(secret)"}},{"name":"edit_file","args":{"Path":"/tmp/\(secret)"}},{"name":"run_command","args":{"CommandLine":"echo \(secret)"}}]}
    """ + "\n"
    try? Data(transcript.utf8).write(to: logDir.appendingPathComponent("transcript.jsonl"))

    var tracker = AntigravityTracker()
    let events = tracker.poll(root: base, now: now)
    check("agy: tracker emits only top-level conversation and ignores subagent", events.count == 1)
    if let first = events.first {
        let encoded = String(data: (try? JSONEncoder().encode(first)) ?? Data(), encoding: .utf8) ?? ""
        check("agy: events never leak prompt, args, thinking, preview or workspace paths", !encoded.contains(secret))
        check("agy: waiting step sets status waiting and requiresApproval", first.status == .waiting && first.requiresApproval == true)
        check("agy: update_focus housekeeping is excluded while edit_file and run_command are counted",
              first.toolSteps?.count == 2 &&
              first.toolSteps?.first?.label == "编辑文件" && first.toolSteps?.first?.state == .returned &&
              first.toolSteps?.last?.label == "执行命令" && first.toolSteps?.last?.state == .running)
    } else {
        check("agy: tracker emitted event", false)
    }
    check("agy: duplicate poll without changes is silent", tracker.poll(root: base, now: now).isEmpty)
    check("agy: hook channel refuses Antigravity",
          HookEventMapper.map(provider: .antigravity, payload: Data(#"{"hook_event_name":"Stop","session_id":"abc"}"#.utf8)) == nil)

    let titles = ConversationTitles.antigravitySnapshot(databases: [base.appendingPathComponent("conversation_summaries.db")]) ?? [:]
    let expectedSession = ConversationTitles.sessionKey(provider: .antigravity, rawID: convID)
    let childSession = ConversationTitles.sessionKey(provider: .antigravity, rawID: childID)
    check("agy: title resolver reads top-level display title and skips subagent",
          titles[expectedSession] == "真实 Antigravity 标题" && titles[childSession] == nil)
    check("agy: ApprovalRelay does not intercept Antigravity", !ApprovalRelay.supports(.antigravity))

    if case .unknown = AntigravityActivity.phase(of: makeObs(runStatus: "CASCADE_RUN_STATUS_IDLE", age: 2, steps: []), now: now) {
        check("agy: idle empty steps report unknown rather than running", true)
    } else {
        check("agy: idle empty steps report unknown rather than running", false)
    }

    // Closed WAL database (without -shm/-wal) and multi-root summary mirror must still read cleanly.
    let multiParent = FileManager.default.temporaryDirectory
        .appendingPathComponent("linglongtai-agy-wal-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: multiParent) }
    let rootApp = multiParent.appendingPathComponent("antigravity", isDirectory: true)
    let rootCLI = multiParent.appendingPathComponent("antigravity-cli", isDirectory: true)
    let cliConvDir = rootCLI.appendingPathComponent("conversations", isDirectory: true)
    try? FileManager.default.createDirectory(at: rootApp, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(at: cliConvDir, withIntermediateDirectories: true)

    let walConvID = "4c93a94f-1c70-4759-a264-0695d842d20e"
    for targetRoot in [rootApp, rootCLI] {
        var mirrorDB: OpaquePointer?
        let openRC = sqlite3_open(targetRoot.appendingPathComponent("conversation_summaries.db").path, &mirrorDB)
        let mirrorSQL = """
        CREATE TABLE conversation_summaries (
            conversation_id text PRIMARY KEY,
            title text NOT NULL DEFAULT '',
            preview text NOT NULL DEFAULT '',
            step_count integer NOT NULL DEFAULT 0,
            last_modified_time datetime NOT NULL,
            workspace_uris text NOT NULL,
            status text NOT NULL DEFAULT '',
            parent_conversation_id text NOT NULL DEFAULT '',
            nesting_depth integer NOT NULL DEFAULT 0,
            killed numeric NOT NULL DEFAULT 0,
            last_user_input_time datetime NOT NULL
        );
        INSERT INTO conversation_summaries VALUES ('\(walConvID)', 'CLI 任务', '', 2, '\(modStr)', '', 'CASCADE_RUN_STATUS_IDLE', '', 0, 0, '\(userStr)');
        """
        if openRC == SQLITE_OK, let mirrorDB {
            _ = sqlite3_exec(mirrorDB, mirrorSQL, nil, nil, nil)
            sqlite3_close(mirrorDB)
        }
    }

    let walDBURL = cliConvDir.appendingPathComponent("\(walConvID).db")
    var walStepDB: OpaquePointer?
    check("agy: closed WAL conversation sqlite opens", sqlite3_open(walDBURL.path, &walStepDB) == SQLITE_OK)
    let walSQL = """
    PRAGMA journal_mode=WAL;
    CREATE TABLE steps (idx integer PRIMARY KEY, step_type integer NOT NULL DEFAULT 0, status integer NOT NULL DEFAULT 0);
    INSERT INTO steps VALUES (0, 14, 3);
    INSERT INTO steps VALUES (1, 15, 3);
    PRAGMA wal_checkpoint(TRUNCATE);
    """
    if let walStepDB {
        check("agy: closed WAL steps seeded", sqlite3_exec(walStepDB, walSQL, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(walStepDB)
    }
    try? FileManager.default.removeItem(atPath: walDBURL.path + "-shm")
    try? FileManager.default.removeItem(atPath: walDBURL.path + "-wal")
    check("agy: closed WAL leaves no -shm or -wal sidecar",
          !FileManager.default.fileExists(atPath: walDBURL.path + "-shm") &&
          !FileManager.default.fileExists(atPath: walDBURL.path + "-wal"))

    var walTracker = AntigravityTracker()
    let walEvents = walTracker.poll(root: rootCLI, now: now)
    check("agy: closed WAL conversation reads steps and emits completion",
          walEvents.count == 1 && walEvents.first?.status == .completed &&
          walEvents.first?.sourceEvent == "AntigravityStop")

    var multiTracker = AntigravityTracker()
    let multiEvents = multiTracker.poll(roots: [rootApp, rootCLI], now: now)
    let expectedTurnID = "t_" + IdentityDigest.digest(
        namespace: "antigravity-turn-v1",
        components: [ConversationTitles.sessionKey(provider: .antigravity, rawID: walConvID), "step:0"]
    )
    check("agy: multi-root mirror prefers root with steps DB and uses step turn identity",
          multiEvents.count == 1 && multiEvents.first?.status == .completed &&
          multiEvents.first?.sourceEvent == "AntigravityStop" &&
          multiEvents.first?.turnID == expectedTurnID)

    let unreadableRoot = multiParent.appendingPathComponent("unreadable", isDirectory: true)
    let unreadableConvDir = unreadableRoot.appendingPathComponent("conversations", isDirectory: true)
    try? FileManager.default.createDirectory(at: unreadableConvDir, withIntermediateDirectories: true)
    var unreadableSumDB: OpaquePointer?
    if sqlite3_open(unreadableRoot.appendingPathComponent("conversation_summaries.db").path, &unreadableSumDB) == SQLITE_OK,
       let unreadableSumDB {
        let sql = """
        CREATE TABLE conversation_summaries (
            conversation_id text PRIMARY KEY,
            title text NOT NULL DEFAULT '',
            preview text NOT NULL DEFAULT '',
            step_count integer NOT NULL DEFAULT 0,
            last_modified_time datetime NOT NULL,
            workspace_uris text NOT NULL,
            status text NOT NULL DEFAULT '',
            parent_conversation_id text NOT NULL DEFAULT '',
            nesting_depth integer NOT NULL DEFAULT 0,
            killed numeric NOT NULL DEFAULT 0,
            last_user_input_time datetime NOT NULL
        );
        INSERT INTO conversation_summaries VALUES ('\(walConvID)', '损坏库', '', 5, '\(modStr)', '', 'CASCADE_RUN_STATUS_IDLE', '', 0, 0, '\(userStr)');
        """
        _ = sqlite3_exec(unreadableSumDB, sql, nil, nil, nil)
        sqlite3_close(unreadableSumDB)
    }
    try? Data().write(to: unreadableConvDir.appendingPathComponent("\(walConvID).db"))
    var unreadableTracker = AntigravityTracker()
    check("agy: unreadable existing DB skips tick instead of fabricating duplicate turn",
          unreadableTracker.poll(root: unreadableRoot, now: now).isEmpty)

    // Regression 1: Lagging conversation_summaries.last_modified_time (20 min old from previous turn)
    // while status is RUNNING and steps DB / WAL / transcript.jsonl have fresh activity must report
    // running (never AntigravitySilent), survive eviction by newer idle chats, and finish monotonically.
    let lagRoot = multiParent.appendingPathComponent("lag-root", isDirectory: true)
    let lagConvDir = lagRoot.appendingPathComponent("conversations", isDirectory: true)
    let lagConvID = "7ce4c18b-c29d-48c9-9238-304eb7b4ccad"
    let lagLogDir = lagRoot.appendingPathComponent("brain/\(lagConvID)/.system_generated/logs", isDirectory: true)
    try? FileManager.default.createDirectory(at: lagConvDir, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(at: lagLogDir, withIntermediateDirectories: true)

    let staleSummaryTime = isoFormatter.string(from: now.addingTimeInterval(-1_320)) // 22 min ago
    let recentIdleTime1 = isoFormatter.string(from: now.addingTimeInterval(-10))
    let recentIdleTime2 = isoFormatter.string(from: now.addingTimeInterval(-20))
    let recentIdleTime3 = isoFormatter.string(from: now.addingTimeInterval(-30))
    let recentIdleTime4 = isoFormatter.string(from: now.addingTimeInterval(-40))
    let lagSumURL = lagRoot.appendingPathComponent("conversation_summaries.db")
    var lagSumDB: OpaquePointer?
    if sqlite3_open(lagSumURL.path, &lagSumDB) == SQLITE_OK, let lagSumDB {
        let sql = """
        PRAGMA journal_mode=WAL;
        CREATE TABLE conversation_summaries (
            conversation_id text PRIMARY KEY,
            title text NOT NULL DEFAULT '',
            preview text NOT NULL DEFAULT '',
            step_count integer NOT NULL DEFAULT 0,
            last_modified_time datetime NOT NULL,
            workspace_uris text NOT NULL,
            status text NOT NULL DEFAULT '',
            parent_conversation_id text NOT NULL DEFAULT '',
            nesting_depth integer NOT NULL DEFAULT 0,
            killed numeric NOT NULL DEFAULT 0,
            last_user_input_time datetime NOT NULL
        );
        INSERT INTO conversation_summaries VALUES ('\(lagConvID)', '滞后时间戳的运行中会话', '', 10, '\(staleSummaryTime)', '', 'CASCADE_RUN_STATUS_RUNNING', '', 0, 0, '\(staleSummaryTime)');
        INSERT INTO conversation_summaries VALUES ('11111111-1111-1111-1111-111111111111', '较新空闲1', '', 2, '\(recentIdleTime1)', '', 'CASCADE_RUN_STATUS_IDLE', '', 0, 0, '\(recentIdleTime1)');
        INSERT INTO conversation_summaries VALUES ('22222222-2222-2222-2222-222222222222', '较新空闲2', '', 2, '\(recentIdleTime2)', '', 'CASCADE_RUN_STATUS_IDLE', '', 0, 0, '\(recentIdleTime2)');
        INSERT INTO conversation_summaries VALUES ('33333333-3333-3333-3333-333333333333', '较新空闲3', '', 2, '\(recentIdleTime3)', '', 'CASCADE_RUN_STATUS_IDLE', '', 0, 0, '\(recentIdleTime3)');
        INSERT INTO conversation_summaries VALUES ('44444444-4444-4444-4444-444444444444', '较新空闲4', '', 2, '\(recentIdleTime4)', '', 'CASCADE_RUN_STATUS_IDLE', '', 0, 0, '\(recentIdleTime4)');
        PRAGMA wal_checkpoint(TRUNCATE);
        """
        _ = sqlite3_exec(lagSumDB, sql, nil, nil, nil)
        sqlite3_close(lagSumDB)
    }
    // Remove -shm/-wal to simulate closed WAL conversation_summaries.db as well!
    try? FileManager.default.removeItem(atPath: lagSumURL.path + "-shm")
    try? FileManager.default.removeItem(atPath: lagSumURL.path + "-wal")

    let lagStepDBURL = lagConvDir.appendingPathComponent("\(lagConvID).db")
    var lagStepDB: OpaquePointer?
    if sqlite3_open(lagStepDBURL.path, &lagStepDB) == SQLITE_OK, let lagStepDB {
        let sql = """
        CREATE TABLE steps (idx integer PRIMARY KEY, step_type integer NOT NULL DEFAULT 0, status integer NOT NULL DEFAULT 0);
        INSERT INTO steps VALUES (591, 14, 3);
        INSERT INTO steps VALUES (592, 15, 3);
        INSERT INTO steps VALUES (593, 132, 2);
        """
        _ = sqlite3_exec(lagStepDB, sql, nil, nil, nil)
        sqlite3_close(lagStepDB)
    }
    let freshActivityAt = now.addingTimeInterval(-2)
    let freshTranscriptAt = isoFormatter.string(from: freshActivityAt)
    let lagTranscriptURL = lagLogDir.appendingPathComponent("transcript.jsonl")
    let lagTranscript = """
    {"step_index":591,"type":"USER_INPUT","status":"DONE","created_at":"\(isoFormatter.string(from: now.addingTimeInterval(-94)))"}
    {"step_index":592,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"\(freshTranscriptAt)","model":"gemini-4-neon-xhigh","tool_calls":[{"name":"run_command"}]}
    """ + "\n"
    try? Data(lagTranscript.utf8).write(to: lagTranscriptURL)
    try? FileManager.default.setAttributes([.modificationDate: freshActivityAt], ofItemAtPath: lagStepDBURL.path)
    try? FileManager.default.setAttributes([.modificationDate: freshActivityAt], ofItemAtPath: lagTranscriptURL.path)

    var lagTracker = AntigravityTracker()
    let lagRunningEvents = lagTracker.poll(root: lagRoot, now: now)
    let lagRunning = lagRunningEvents.first {
        $0.sessionID == ConversationTitles.sessionKey(provider: .antigravity, rawID: lagConvID)
    }
    check("agy: lagging summary timestamp with live transcript/DB reports running and is not evicted by newer idle chats",
          lagRunning?.status == .running &&
          lagRunning?.sourceEvent == "AntigravityTurn" &&
          lagRunning?.detail == "正在执行命令" &&
          abs((lagRunning?.createdAt?.timeIntervalSince(freshActivityAt)) ?? 999) < 2)

    // Transition same turn to IDLE finished while summary.last_modified_time STILL lags behind!
    // Remove transcript to verify tracker monotonic timestamp fallback even without transcript created_at.
    try? FileManager.default.removeItem(at: lagTranscriptURL)
    if sqlite3_open(lagSumURL.path, &lagSumDB) == SQLITE_OK, let lagSumDB {
        _ = sqlite3_exec(lagSumDB, "UPDATE conversation_summaries SET status = 'CASCADE_RUN_STATUS_IDLE' WHERE conversation_id = '\(lagConvID)';", nil, nil, nil)
        sqlite3_close(lagSumDB)
    }
    if sqlite3_open(lagStepDBURL.path, &lagStepDB) == SQLITE_OK, let lagStepDB {
        _ = sqlite3_exec(lagStepDB, "UPDATE steps SET status = 3 WHERE idx = 593;", nil, nil, nil)
        sqlite3_close(lagStepDB)
    }
    let lagFinishedEvents = lagTracker.poll(root: lagRoot, now: now.addingTimeInterval(5))
    let lagFinished = lagFinishedEvents.first {
        $0.sessionID == ConversationTitles.sessionKey(provider: .antigravity, rawID: lagConvID)
    }
    check("agy: completion while summary timestamp lags preserves monotonic createdAt so TaskStore accepts it",
          lagFinished?.status == .completed &&
          lagFinished?.sourceEvent == "AntigravityStop" &&
          (lagFinished?.createdAt ?? .distantPast) >= (lagRunning?.createdAt ?? .distantFuture))

    // Regression 2: Genuinely stalled RUNNING conversation (summary AND step DB AND transcript all stale >= 240s)
    // must still honestly report AntigravitySilent (unknown), never fabricate running or completed.
    let stalledRoot = multiParent.appendingPathComponent("stalled-root", isDirectory: true)
    let stalledConvDir = stalledRoot.appendingPathComponent("conversations", isDirectory: true)
    let stalledConvID = "88888888-8888-8888-8888-888888888888"
    let stalledLogDir = stalledRoot.appendingPathComponent("brain/\(stalledConvID)/.system_generated/logs", isDirectory: true)
    try? FileManager.default.createDirectory(at: stalledConvDir, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(at: stalledLogDir, withIntermediateDirectories: true)
    let stalledAt = now.addingTimeInterval(-360) // 6 min stale (> 240s staleAfter, < 600s adoptAfter)
    let stalledStr = isoFormatter.string(from: stalledAt)
    var stalledSumDB: OpaquePointer?
    if sqlite3_open(stalledRoot.appendingPathComponent("conversation_summaries.db").path, &stalledSumDB) == SQLITE_OK, let stalledSumDB {
        let sql = """
        CREATE TABLE conversation_summaries (
            conversation_id text PRIMARY KEY, title text NOT NULL DEFAULT '', preview text NOT NULL DEFAULT '',
            step_count integer NOT NULL DEFAULT 0, last_modified_time datetime NOT NULL, workspace_uris text NOT NULL,
            status text NOT NULL DEFAULT '', parent_conversation_id text NOT NULL DEFAULT '',
            nesting_depth integer NOT NULL DEFAULT 0, killed numeric NOT NULL DEFAULT 0, last_user_input_time datetime NOT NULL
        );
        INSERT INTO conversation_summaries VALUES ('\(stalledConvID)', '停滞会话', '', 3, '\(stalledStr)', '', 'CASCADE_RUN_STATUS_RUNNING', '', 0, 0, '\(stalledStr)');
        """
        _ = sqlite3_exec(stalledSumDB, sql, nil, nil, nil)
        sqlite3_close(stalledSumDB)
    }
    let stalledStepURL = stalledConvDir.appendingPathComponent("\(stalledConvID).db")
    var stalledStepDB: OpaquePointer?
    if sqlite3_open(stalledStepURL.path, &stalledStepDB) == SQLITE_OK, let stalledStepDB {
        _ = sqlite3_exec(stalledStepDB, "CREATE TABLE steps (idx integer PRIMARY KEY, step_type integer NOT NULL DEFAULT 0, status integer NOT NULL DEFAULT 0); INSERT INTO steps VALUES (0, 14, 3); INSERT INTO steps VALUES (1, 132, 2);", nil, nil, nil)
        sqlite3_close(stalledStepDB)
    }
    let stalledTranscriptURL = stalledLogDir.appendingPathComponent("transcript.jsonl")
    try? Data("{\"step_index\":0,\"type\":\"USER_INPUT\",\"created_at\":\"\(stalledStr)\"}\n".utf8).write(to: stalledTranscriptURL)
    try? FileManager.default.setAttributes([.modificationDate: stalledAt], ofItemAtPath: stalledStepURL.path)
    try? FileManager.default.setAttributes([.modificationDate: stalledAt], ofItemAtPath: stalledTranscriptURL.path)
    var stalledTracker = AntigravityTracker()
    let stalledEvents = stalledTracker.poll(root: stalledRoot, now: now)
    check("agy: genuinely stalled running conversation with stale DB/WAL/transcript still reports AntigravitySilent",
          stalledEvents.count == 1 && stalledEvents.first?.sourceEvent == "AntigravitySilent")

    // Regression 3: Closed WAL conversation_summaries.db (without -shm/-wal) alongside an open empty CLI DB
    // must still resolve real Antigravity display titles instead of returning empty `[:]` and wiping UI titles.
    let closedWalSumURL = multiParent.appendingPathComponent("closed_wal_summaries.db")
    var closedWalDB: OpaquePointer?
    if sqlite3_open(closedWalSumURL.path, &closedWalDB) == SQLITE_OK, let closedWalDB {
        let sql = """
        PRAGMA journal_mode=WAL;
        CREATE TABLE conversation_summaries (
            conversation_id text PRIMARY KEY, title text NOT NULL DEFAULT '', preview text NOT NULL DEFAULT '',
            step_count integer NOT NULL DEFAULT 0, last_modified_time datetime NOT NULL, workspace_uris text NOT NULL,
            status text NOT NULL DEFAULT '', parent_conversation_id text NOT NULL DEFAULT '',
            nesting_depth integer NOT NULL DEFAULT 0, killed numeric NOT NULL DEFAULT 0, last_user_input_time datetime NOT NULL
        );
        INSERT INTO conversation_summaries VALUES ('\(lagConvID)', '闭环 WAL 标题恢复', '', 5, '\(recentIdleTime1)', '', 'CASCADE_RUN_STATUS_IDLE', '', 0, 0, '\(recentIdleTime1)');
        PRAGMA wal_checkpoint(TRUNCATE);
        """
        _ = sqlite3_exec(closedWalDB, sql, nil, nil, nil)
        sqlite3_close(closedWalDB)
    }
    try? FileManager.default.removeItem(atPath: closedWalSumURL.path + "-shm")
    try? FileManager.default.removeItem(atPath: closedWalSumURL.path + "-wal")
    let emptyCLISumURL = multiParent.appendingPathComponent("empty_cli_summaries.db")
    var emptyCLIDB: OpaquePointer?
    if sqlite3_open(emptyCLISumURL.path, &emptyCLIDB) == SQLITE_OK, let emptyCLIDB {
        let sql = """
        CREATE TABLE conversation_summaries (
            conversation_id text PRIMARY KEY, title text NOT NULL DEFAULT '', preview text NOT NULL DEFAULT '',
            step_count integer NOT NULL DEFAULT 0, last_modified_time datetime NOT NULL, workspace_uris text NOT NULL,
            status text NOT NULL DEFAULT '', parent_conversation_id text NOT NULL DEFAULT '',
            nesting_depth integer NOT NULL DEFAULT 0, killed numeric NOT NULL DEFAULT 0, last_user_input_time datetime NOT NULL
        );
        INSERT INTO conversation_summaries VALUES ('99999999-9999-9999-9999-999999999999', '', '', 2, '\(recentIdleTime1)', '', 'CASCADE_RUN_STATUS_IDLE', '', 0, 0, '\(recentIdleTime1)');
        """
        _ = sqlite3_exec(emptyCLIDB, sql, nil, nil, nil)
        sqlite3_close(emptyCLIDB)
    }
    let closedWalTitles = ConversationTitles.antigravitySnapshot(databases: [closedWalSumURL, emptyCLISumURL])
    check("agy: closed WAL conversation_summaries.db resolves real titles even alongside empty CLI DB",
          closedWalTitles?[ConversationTitles.sessionKey(provider: .antigravity, rawID: lagConvID)] == "闭环 WAL 标题恢复")

    // Regression 4: Orca-hosted `agy acp --app-data-dir .../orca/agy-sessions/<hash>` discovery,
    // empty-status mirror stub filtering, symlink rejection, live status, and title resolution.
    let orcaHome = multiParent.appendingPathComponent("orca-home", isDirectory: true)
    let orcaContainer = orcaHome.appendingPathComponent("Library/Application Support/orca/agy-sessions", isDirectory: true)
    let orcaSessionRoot = orcaContainer.appendingPathComponent("cd6282c80a9f3f12521f8ba1d51ad07a", isDirectory: true)
    let orcaConvDir = orcaSessionRoot.appendingPathComponent("conversations", isDirectory: true)
    let orcaConvID = "b18fb8ff-a722-4631-9a41-ea8ba8661198"
    let orcaLogDir = orcaSessionRoot.appendingPathComponent("brain/\(orcaConvID)/.system_generated/logs", isDirectory: true)
    let symlinkTarget = multiParent.appendingPathComponent("symlink-escape", isDirectory: true)
    try? FileManager.default.createDirectory(at: orcaConvDir, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(at: orcaLogDir, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(at: symlinkTarget, withIntermediateDirectories: true)
    try? FileManager.default.createSymbolicLink(
        at: orcaContainer.appendingPathComponent("evil-symlink"),
        withDestinationURL: symlinkTarget
    )

    let orcaSumURL = orcaSessionRoot.appendingPathComponent("conversation_summaries.db")
    var orcaSumDB: OpaquePointer?
    if sqlite3_open(orcaSumURL.path, &orcaSumDB) == SQLITE_OK, let orcaSumDB {
        var mirrorInserts = ""
        for idx in 1...10 {
            let mirrorTS = isoFormatter.string(from: now.addingTimeInterval(TimeInterval(-idx)))
            mirrorInserts += "INSERT INTO conversation_summaries VALUES ('00000000-0000-0000-0000-0000000000\(String(format: "%02d", idx))', '镜像占位\(idx)', '', 99, '\(mirrorTS)', '', '', '', 0, 0, '0001-01-01 00:00:00+00:00');\n"
        }
        let orcaTS = isoFormatter.string(from: now.addingTimeInterval(-15))
        let sql = """
        CREATE TABLE conversation_summaries (
            conversation_id text PRIMARY KEY, title text NOT NULL DEFAULT '', preview text NOT NULL DEFAULT '',
            step_count integer NOT NULL DEFAULT 0, last_modified_time datetime NOT NULL, workspace_uris text NOT NULL,
            status text NOT NULL DEFAULT '', parent_conversation_id text NOT NULL DEFAULT '',
            nesting_depth integer NOT NULL DEFAULT 0, killed numeric NOT NULL DEFAULT 0, last_user_input_time datetime NOT NULL
        );
        \(mirrorInserts)
        INSERT INTO conversation_summaries VALUES ('\(orcaConvID)', 'Orca 群聊 Antigravity', '', 26, '\(orcaTS)', '', 'CASCADE_RUN_STATUS_RUNNING', '', 0, 0, '\(orcaTS)');
        """
        _ = sqlite3_exec(orcaSumDB, sql, nil, nil, nil)
        sqlite3_close(orcaSumDB)
    }

    let orcaStepURL = orcaConvDir.appendingPathComponent("\(orcaConvID).db")
    var orcaStepDB: OpaquePointer?
    if sqlite3_open(orcaStepURL.path, &orcaStepDB) == SQLITE_OK, let orcaStepDB {
        let sql = """
        CREATE TABLE steps (idx integer PRIMARY KEY, step_type integer NOT NULL DEFAULT 0, status integer NOT NULL DEFAULT 0);
        INSERT INTO steps VALUES (24, 14, 3);
        INSERT INTO steps VALUES (25, 15, 3);
        INSERT INTO steps VALUES (26, 132, 2);
        """
        _ = sqlite3_exec(orcaStepDB, sql, nil, nil, nil)
        sqlite3_close(orcaStepDB)
    }
    let orcaTranscript = """
    {"step_index":24,"type":"USER_INPUT","status":"DONE","created_at":"\(isoFormatter.string(from: now.addingTimeInterval(-15)))"}
    {"step_index":25,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"\(isoFormatter.string(from: now.addingTimeInterval(-3)))","model":"gemini-4-neon-high","tool_calls":[{"name":"read_file"}]}
    """ + "\n"
    try? Data(orcaTranscript.utf8).write(to: orcaLogDir.appendingPathComponent("transcript.jsonl"))
    try? FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-2)], ofItemAtPath: orcaStepURL.path)

    let discoveredRoots = AntigravityActivity.defaultRoots(home: orcaHome)
    check("agy: discovers Orca agy-sessions roots while rejecting symlinks",
          discoveredRoots.contains(where: { $0.standardizedFileURL.path == orcaSessionRoot.standardizedFileURL.path }) &&
          !discoveredRoots.contains(where: { $0.lastPathComponent == "evil-symlink" }))

    var orcaTracker = AntigravityTracker()
    let orcaRunning = orcaTracker.poll(roots: discoveredRoots, now: now)
    let orcaSessionKey = ConversationTitles.sessionKey(provider: .antigravity, rawID: orcaConvID)
    check("agy: Orca hosted session reports running and ignores empty-status mirror stubs",
          orcaRunning.count == 1 &&
          orcaRunning.first?.sessionID == orcaSessionKey &&
          orcaRunning.first?.status == .running &&
          orcaRunning.first?.sourceEvent == "AntigravityTurn" &&
          orcaRunning.first?.detail == "正在读取文件" &&
          orcaRunning.first?.model == "gemini-4-neon-high")

    if case .unknown = AntigravityActivity.phase(of: makeObs(runStatus: "", age: 2, steps: [.init(idx: 1, stepType: 15, status: 3)]), now: now) {
        check("agy: empty runStatus never fabricates running phase", true)
    } else {
        check("agy: empty runStatus never fabricates running phase", false)
    }

    let orcaTitles = ConversationTitles.antigravitySnapshot(databases: ConversationTitles.antigravityDatabases(home: orcaHome))
    check("agy: Orca hosted conversation title resolves cleanly",
          orcaTitles?[orcaSessionKey] == "Orca 群聊 Antigravity")

    // Transition Orca conversation to completed
    if sqlite3_open(orcaSumURL.path, &orcaSumDB) == SQLITE_OK, let orcaSumDB {
        _ = sqlite3_exec(orcaSumDB, "UPDATE conversation_summaries SET status = 'CASCADE_RUN_STATUS_IDLE' WHERE conversation_id = '\(orcaConvID)';", nil, nil, nil)
        sqlite3_close(orcaSumDB)
    }
    if sqlite3_open(orcaStepURL.path, &orcaStepDB) == SQLITE_OK, let orcaStepDB {
        _ = sqlite3_exec(orcaStepDB, "UPDATE steps SET status = 3 WHERE idx = 26;", nil, nil, nil)
        sqlite3_close(orcaStepDB)
    }
    let orcaDone = orcaTracker.poll(roots: discoveredRoots, now: now.addingTimeInterval(5))
    check("agy: Orca hosted session completes cleanly to AntigravityStop",
          orcaDone.count == 1 &&
          orcaDone.first?.sessionID == orcaSessionKey &&
          orcaDone.first?.status == .completed &&
          orcaDone.first?.sourceEvent == "AntigravityStop")
}
