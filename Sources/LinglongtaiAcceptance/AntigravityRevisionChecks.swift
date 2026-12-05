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
}
