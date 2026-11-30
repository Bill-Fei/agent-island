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

    // Approval relay checks for Antigravity BypassSandbox run_command.
    check("agy: ApprovalRelay supports Antigravity with 30s lifetime",
          ApprovalRelay.supports(.antigravity) && ApprovalRelay.lifetime(for: .antigravity) == 30)
    check("agy: inferSurfaceRoot locates surface root from transcript path",
          AntigravityActivity.inferSurfaceRoot(fromPath: logDir.appendingPathComponent("transcript.jsonl").path) == base.standardizedFileURL)
    check("agy: isSubagent distinguishes top-level and child conversations",
          !AntigravityActivity.isSubagent(conversationID: convID, preferredRoot: base, roots: []) &&
          AntigravityActivity.isSubagent(conversationID: childID, preferredRoot: base, roots: []))

    let identity = AntigravityActivity.currentTurnIdentity(conversationID: convID, preferredRoot: base, roots: [])
    if let first = events.first {
        check("agy: currentTurnIdentity matches tracker event task and turn identity",
              identity.sessionID == first.sessionID && identity.turnID == first.turnID && identity.taskID == first.id)
    }

    func agyHookData(
        tool: String = "run_command",
        bypass: Any? = true,
        command: String = "rm -rf /tmp/agy-fixture",
        cwd: String = "/tmp/agy-workspace"
    ) -> Data {
        var args: [String: Any] = ["CommandLine": command, "toolSummary": "Clean temp fixture"]
        if let bypass { args["BypassSandbox"] = bypass }
        let payload: [String: Any] = [
            "hookEventName": "PreToolUse",
            "conversationId": convID,
            "cwd": cwd,
            "toolCall": ["id": "tc_1", "name": tool, "args": args]
        ]
        return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
    }
    let approvalEvent = AgentEvent(
        type: "upsert", id: identity.taskID, agent: AgentKind.antigravity.displayName,
        status: .waiting, requiresApproval: true, createdAt: now,
        sourceEvent: "PermissionRequest", sessionID: identity.sessionID, turnID: identity.turnID
    )
    if let request = ApprovalRelay.makeAntigravityRequest(payload: agyHookData(), event: approvalEvent, now: now) {
        let fields = ApprovalShortcut.fields(fromContext: request.context) ?? []
        check("agy: BypassSandbox run_command creates 30s request with leading command and risk label",
              request.provider == .antigravity &&
              request.expiresAt.timeIntervalSince(now) == 30 &&
              fields.first?.key == "command" &&
              ApprovalRisk.labels(in: fields).contains("递归删除"))
    } else {
        check("agy: BypassSandbox run_command creates request", false)
    }
    check("agy: sandboxed or missing BypassSandbox commands never create approval requests",
          ApprovalRelay.makeAntigravityRequest(payload: agyHookData(bypass: false), event: approvalEvent, now: now) == nil &&
          ApprovalRelay.makeAntigravityRequest(payload: agyHookData(bypass: nil), event: approvalEvent, now: now) == nil)
    check("agy: non-run_command tools never create approval requests",
          ApprovalRelay.makeAntigravityRequest(payload: agyHookData(tool: "read_file"), event: approvalEvent, now: now) == nil)
    check("agy: sensitive or oversized commands are excluded from island approval",
          ApprovalRelay.makeAntigravityRequest(payload: agyHookData(command: "cat .env.local"), event: approvalEvent, now: now) == nil &&
          ApprovalRelay.makeAntigravityRequest(payload: agyHookData(command: "export API_KEY=secret123"), event: approvalEvent, now: now) == nil &&
          ApprovalRelay.makeAntigravityRequest(payload: agyHookData(command: "echo sk-abcdefghijklmnopqrstu"), event: approvalEvent, now: now) == nil &&
          ApprovalRelay.makeAntigravityRequest(payload: agyHookData(command: String(repeating: "x", count: 8_193)), event: approvalEvent, now: now) == nil)
}
