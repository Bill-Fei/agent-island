import Foundation
import LinglongtaiShared

/// Doubao is observed through its on-disk trajectory instead of a hook, which
/// makes it the only source that can silently go stale. These checks pin both
/// the lifecycle derivation and the privacy boundary.
func runDoubaoRevisionChecks(check: (String, Bool) -> Void) {
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("linglongtai-doubao-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: base) }

    func write(_ root: URL, session: String, agent: String = "a_1", rows: [[String: Any]], age: TimeInterval, now: Date) -> URL {
        let dir = root.appendingPathComponent("\(session)/agents/\(agent)/system", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("trajectory.jsonl")
        var text = ""
        for row in rows {
            let data = try! JSONSerialization.data(withJSONObject: row)
            text += String(data: data, encoding: .utf8)! + "\n"
        }
        try? text.write(to: file, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: file.path)
        return file
    }

    func user(_ text: String = "你好") -> [String: Any] { ["role": "user", "content": text] }
    func assistant(tool: String? = nil) -> [String: Any] {
        var row: [String: Any] = ["role": "assistant", "content": "正在处理"]
        if let tool {
            row["tool_calls"] = [["function": ["name": tool]]]
        }
        return row
    }
    func toolResult(_ text: String = "输出") -> [String: Any] { ["role": "tool", "content": text] }

    let now = Date()
    let root = base.appendingPathComponent("sessions", isDirectory: true)

    do {
        // 1. An assistant row with no pending call ends the turn.
        let file = write(root, session: "s-finished", rows: [user(), assistant()], age: 5, now: now)
        let observation = DoubaoTrajectory.observation(sessionKey: "s-finished", url: file)
        let phase = observation.map { DoubaoTrajectory.phase(of: $0, now: now) }
        check("doubao: assistant with no pending call ends the turn",
              phase == .finished)
        check("doubao: a finished turn is reported as completed",
              observation.map { DoubaoTrajectory.event(for: $0, now: now).status } == .completed)

        // 2. A call that has been announced but not returned is still in flight.
        let pending = write(root, session: "s-pending", rows: [user(), assistant(tool: "Bash")], age: 5, now: now)
        let pendingObservation = DoubaoTrajectory.observation(sessionKey: "s-pending", url: pending)
        check("doubao: an announced tool call keeps the turn running",
              pendingObservation.map { DoubaoTrajectory.phase(of: $0, now: now) } == .running(tool: "Bash"))
        let pendingDetail = pendingObservation.flatMap { DoubaoTrajectory.event(for: $0, now: now).detail } ?? ""
        check("doubao: an unreturned assistant tool becomes unknown after four minutes",
              pendingObservation.map { DoubaoTrajectory.phase(of: $0, now: now.addingTimeInterval(240)) } == .unknown(quiet: 245))
        check("doubao: an unreturned tool stops tracking without claiming completion",
              pendingObservation.map { DoubaoTrajectory.event(for: $0, now: now.addingTimeInterval(1_200)).sourceEvent } == "DoubaoSilent")
        check("doubao: a tool call is reported by classified label, never raw name",
              pendingDetail.contains("执行命令") && !pendingDetail.contains("Bash"))

        // 3. A tool result means the model is continuing.
        let returned = write(root, session: "s-tool", rows: [user(), assistant(tool: "Bash"), toolResult()], age: 5, now: now)
        check("doubao: a returned tool result keeps the turn running",
              DoubaoTrajectory.observation(sessionKey: "s-tool", url: returned)
                  .map { DoubaoTrajectory.phase(of: $0, now: now) } == .running(tool: "Bash"))

        // 4. Silence is never promoted to completion.
        let quiet = write(root, session: "s-quiet", rows: [user()], age: 300, now: now)
        let quietEvent = DoubaoTrajectory.observation(sessionKey: "s-quiet", url: quiet)
            .map { DoubaoTrajectory.event(for: $0, now: now) }
        check("doubao: a quiet trajectory is never reported as completed",
              quietEvent?.status == .running)
        check("doubao: a quiet trajectory says the state is unknown",
              quietEvent?.detail?.contains("状态未知") == true)

        // 5. Long silence stops tracking rather than holding the island forever.
        let abandoned = write(root, session: "s-abandoned", rows: [user()], age: 1_300, now: now)
        let abandonedEvent = DoubaoTrajectory.observation(sessionKey: "s-abandoned", url: abandoned)
            .map { DoubaoTrajectory.event(for: $0, now: now) }
        check("doubao: long silence remains unresolved instead of fabricating cancellation",
              abandonedEvent?.status == .running && abandonedEvent?.sourceEvent == "DoubaoSilent")
        let unknown = write(root, session: "s-unknown", rows: [user(), ["role": "unexpected"]], age: 5, now: now)
        check("doubao: unrecognized role is unknown, never completed", DoubaoTrajectory.observation(sessionKey: "s-unknown", url: unknown).map { DoubaoTrajectory.event(for: $0, now: now).status } != .completed)
        let abandonedTask = AgentTask(agent: "豆包", title: "fixture", status: .cancelled, detail: "", model: "", sourceEvent: "DoubaoAbandoned")
        check("doubao: stopped tracking does not claim provider interruption", abandonedTask.statusLabel == "已停止跟踪 · 状态未知")

        // 6. The privacy boundary: row content must never reach the island.
        let secret = "绝不外传的私密内容-9f3a"
        let secretFile = write(root, session: "s-secret", rows: [user(secret), assistant(tool: "Bash")], age: 5, now: now)
        let secretEvent = DoubaoTrajectory.observation(sessionKey: "s-secret", url: secretFile)
            .map { DoubaoTrajectory.event(for: $0, now: now) }
        let rendered = "\(secretEvent?.detail ?? "")|\(secretEvent?.title ?? "")|\(secretEvent?.sessionID ?? "")"
        check("doubao: row content never reaches the island", !rendered.contains(secret))
        check("doubao: the turn key is a byte offset, not the message",
              secretEvent?.turnID?.contains(secret) == false)

        // 7. Identity is stable within a turn and distinct across sessions.
        let first = DoubaoTrajectory.observation(sessionKey: "s-secret", url: secretFile)
        let second = DoubaoTrajectory.observation(sessionKey: "s-secret", url: secretFile)
        check("doubao: repeated reads of one turn share a single identity",
              first.map { DoubaoTrajectory.event(for: $0, now: now).id } ==
              second.map { DoubaoTrajectory.event(for: $0, now: now).id })
        let other = write(root, session: "s-other", rows: [user(), assistant(tool: "Bash")], age: 4, now: now)
        check("doubao: separate sessions never share a task identity",
              DoubaoTrajectory.observation(sessionKey: "s-other", url: other)
                  .map { DoubaoTrajectory.event(for: $0, now: now).id } != secretEvent?.id)
    }

    // 8. A long-quiet session seen for the first time is remembered, not shown.
    // Its own root: neighbouring fixtures must not be what gets reported.
    do {
        let soloBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("linglongtai-doubao-solo-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: soloBase) }
        let soloRoot = soloBase.appendingPathComponent("sessions", isDirectory: true)
        _ = write(soloRoot, session: "s-old", rows: [user()], age: 3_600, now: now)
        var tracker = DoubaoTracker()
        check("doubao: launching never resurrects a cold trajectory",
              tracker.poll(root: soloRoot, now: now).isEmpty)
        // Once live, the same session is reported normally.
        _ = write(soloRoot, session: "s-old", rows: [user(), assistant(tool: "Read")], age: 2, now: now)
        check("doubao: a revived session is reported once it moves",
              tracker.poll(root: soloRoot, now: now).count == 1)
        check("doubao: unchanged state is not re-applied",
              tracker.poll(root: soloRoot, now: now).isEmpty)
    }

    // 9. Only the newest sessions are tracked, so history cannot flood the island.
    do {
        let many = FileManager.default.temporaryDirectory
            .appendingPathComponent("linglongtai-doubao-many-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: many) }
        for index in 0..<6 {
            let dir = many.appendingPathComponent("sessions/s-\(index)/agents/a_1/system", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent("trajectory.jsonl")
            try? "{\"role\":\"user\",\"content\":\"x\"}\n".write(to: file, atomically: true, encoding: .utf8)
            // Spaced well apart: one-second gaps can collapse on disk.
            try? FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-TimeInterval(index) * 10)],
                                                   ofItemAtPath: file.path)
        }
        let manyRoot = many.appendingPathComponent("sessions")
        let files = DoubaoTrajectory.trajectoryFiles(root: manyRoot)
        check("doubao: trajectories are discovered newest first",
              files.count == 6 && files.first?.path.contains("s-0") == true)
        var tracker = DoubaoTracker()
        check("doubao: only the newest sessions are tracked",
              tracker.poll(root: manyRoot, now: now).count == DoubaoTrajectory.trackedSessionLimit)
    }

    // 10. A trajectory larger than the read budget is still parsed from its tail.
    do {
        let big = FileManager.default.temporaryDirectory
            .appendingPathComponent("linglongtai-doubao-big-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: big) }
        let dir = big.appendingPathComponent("sessions/s-big/agents/a_1/system", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("trajectory.jsonl")
        var text = ""
        for _ in 0..<4_000 { text += "{\"role\":\"tool\",\"content\":\"\(String(repeating: "填充内容", count: 40))\"}\n" }
        text += "{\"role\":\"assistant\",\"content\":\"结束\"}\n"
        try? text.write(to: file, atomically: true, encoding: .utf8)
        check("doubao: a multi-megabyte trajectory is read from its tail",
              DoubaoTrajectory.observation(sessionKey: "s-big", url: file)?.lastRole == "assistant")
    }

    // Session aggregation: real child activity must not create a second turn.
    do {
        let multi = base.appendingPathComponent("multi")
        let main = write(multi, session: "s-one", agent: "m_main", rows: [user(), assistant(tool: "OrganizeAgent")], age: 10, now: now)
        let child = write(multi, session: "s-one", agent: "s_child", rows: [user(), assistant()], age: 1, now: now)
        _ = write(multi, session: "s-two", agent: "m_second", rows: [user()], age: 2, now: now)
        var tracker = DoubaoTracker()
        let initial = tracker.poll(root: multi, now: now)
        check("doubao: two tracked sessions are not two trajectories", initial.count == 2 && Set(initial.compactMap(\.sessionID)).count == 2)
        let identity = DoubaoTrajectory.observation(sessionKey: "s-one", url: main).map { DoubaoTrajectory.event(for: $0, now: now) }
        let first = initial.first { $0.sessionID == identity?.sessionID }
        check("doubao: completed child cannot finish pending parent", first?.status == .running)
        check("doubao: child uses parent turn identity", first?.id == identity?.id && first?.turnID == identity?.turnID)
        check("doubao: unchanged multi-agent session does not oscillate", tracker.poll(root: multi, now: now).isEmpty)
        _ = write(multi, session: "s-one", agent: "s_child", rows: [user(), assistant(tool: "Bash")], age: 0, now: now)
        let active = tracker.poll(root: multi, now: now)
        check("doubao: child tool activity updates existing parent turn", active.count == 1 && active.first?.id == identity?.id && active.first?.status == .running)
        _ = write(multi, session: "s-one", agent: "m_main", rows: [user(), assistant()], age: 0, now: now.addingTimeInterval(1))
        let final = tracker.poll(root: multi, now: now.addingTimeInterval(1))
        check("doubao: only later main answer ends aggregate turn", final.first?.status == .completed && final.first?.id == identity?.id)
        check("doubao: aggregate never invents approval", (initial + active + final).allSatisfy { $0.requiresApproval == false })
        // An old child from the preceding turn must not keep a new final answer running.
        check("doubao: old child does not block new main answer", final.first?.sourceEvent == "DoubaoStop")
        let orphan = base.appendingPathComponent("orphan")
        _ = write(orphan, session: "s-orphan", agent: "s_child", rows: [user(), assistant()], age: 1, now: now)
        check("doubao: orphan child never proves session completed", DoubaoTrajectory.events(root: orphan, now: now).first?.status != .completed)
        let late = base.appendingPathComponent("late-child")
        _ = write(late, session: "s-late", agent: "m_main", rows: [user(), assistant()], age: 10, now: now)
        _ = write(late, session: "s-late", agent: "s_child", rows: [user(), assistant(tool: "Bash")], age: 0, now: now)
        var lateTracker = DoubaoTracker()
        let pendingLate = lateTracker.poll(root: late, now: now).first
        _ = write(late, session: "s-late", agent: "s_child", rows: [user(), assistant()], age: 0, now: now.addingTimeInterval(1))
        let finishedLate = lateTracker.poll(root: late, now: now.addingTimeInterval(1)).first
        check("doubao: late child completion never rewinds event timestamp", finishedLate?.status == .completed && finishedLate!.createdAt! >= pendingLate!.createdAt!)
        let brokenChild = write(late, session: "s-late", agent: "s_broken", rows: [], age: 0, now: now.addingTimeInterval(2))
        try? "{\"role\":\"assistant\"".write(to: brokenChild, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(2)], ofItemAtPath: brokenChild.path)
        check("doubao: first partial child cannot be omitted from aggregate", lateTracker.poll(root: late, now: now.addingTimeInterval(2)).first?.sourceEvent == "DoubaoSilent")
        _ = child
    }

    do {
        let tolerant = base.appendingPathComponent("tolerant")
        let file = write(tolerant, session: "s-half", rows: [user(), assistant()], age: 0, now: now)
        func append(_ value: String, date: Date = now) {
            if let handle = try? FileHandle(forWritingTo: file) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data(value.utf8))
            }
            try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        }
        var tracker = DoubaoTracker()
        let initial = tracker.poll(root: tolerant, now: now).first
        append("{\"role\":\"user\",\"content\":\"PRIVATE")
        let partial = tracker.poll(root: tolerant, now: now).first
        check("doubao: partial new row cannot reuse prior completion", partial?.status == .running && partial?.detail?.contains("状态未知") == true)
        append("\"}\n")
        let completedRow = tracker.poll(root: tolerant, now: now).first
        check("doubao: same-mtime size growth starts the next turn", completedRow?.status == .running && completedRow?.id != initial?.id)
        append("not-json\n")
        check("doubao: invalid trailing row reports unknown not idle", tracker.poll(root: tolerant, now: now).first?.detail?.contains("状态未知") == true)
        append("{\"role\":\"assistant\",\"tool_calls\":[{}]}\n")
        check("doubao: nameless nonempty call is not a final answer", tracker.poll(root: tolerant, now: now).first?.status == .running)
        append("{\"role\":\"assistant\",\"tool_calls\":[\"bad\"]}\n")
        check("doubao: malformed nonempty call array never completes", tracker.poll(root: tolerant, now: now).first?.status == .running)
        append("{\"role\":\"assistant\",\"tool_calls\":{\"bad\":true}}\n")
        check("doubao: malformed call object becomes unknown", tracker.poll(root: tolerant, now: now).first?.sourceEvent == "DoubaoSilent")
        append("{\"role\":\"assistant\"}\n")
        check("doubao: valid final row recovers after corrupt tail", tracker.poll(root: tolerant, now: now).first?.status == .completed)
        let onlyHalf = write(tolerant, session: "s-no-newline", rows: [], age: 0, now: now)
        try? "{\"role\":\"assistant\"}".write(to: onlyHalf, atomically: true, encoding: .utf8)
        check("doubao: no-newline first row is never accepted as finished", DoubaoTrajectory.observation(sessionKey: "s-no-newline", url: onlyHalf) == nil)
    }

    do {
        let touched = base.appendingPathComponent("touch")
        let file = write(touched, session: "s-touch", rows: [assistant(), user()], age: 5, now: now)
        var tracker = DoubaoTracker()
        _ = tracker.poll(root: touched, now: now)
        try? FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(10)], ofItemAtPath: file.path)
        check("doubao: mtime-only touch does not manufacture activity", tracker.poll(root: touched, now: now.addingTimeInterval(10)).isEmpty)
        check("doubao: touched pending turn still becomes unknown", tracker.poll(root: touched, now: now.addingTimeInterval(300)).first?.sourceEvent == "DoubaoSilent")
        var fresh = DoubaoTracker()
        let firstTurn = fresh.poll(root: touched, now: now.addingTimeInterval(20)).first
        if let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            var data = Data()
            for _ in 0..<20_000 { data.append(Data("{\"role\":\"tool\"}\n".utf8)) }
            try? handle.write(contentsOf: data)
        }
        let long = fresh.poll(root: touched, now: now.addingTimeInterval(20)).first
        let original = DoubaoTrajectory.observation(sessionKey: "s-touch", url: file)
        check("doubao: long append preserves nonzero cached user-turn offset", original?.turnKey == "0" && long?.turnID == firstTurn?.turnID)
        if let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            var data = Data("{\"role\":\"user\"}\n".utf8)
            for _ in 0..<20_000 { data.append(Data("{\"role\":\"tool\"}\n".utf8)) }
            try? handle.write(contentsOf: data)
        }
        let nextTurn = fresh.poll(root: touched, now: now.addingTimeInterval(20)).first
        check("doubao: new user beyond tail window creates distinct turn", nextTurn != nil && nextTurn?.status == .running && nextTurn?.turnID != firstTurn?.turnID)
        var cold = DoubaoTracker()
        check("doubao: cold tail without user cannot claim completion", cold.poll(root: touched, now: now.addingTimeInterval(20)).first?.sourceEvent == "DoubaoSilent")
        if let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            var data = Data("{\"role\":\"user\"}\n".utf8)
            for _ in 0..<280_000 { data.append(Data("{\"role\":\"tool\"}\n".utf8)) }
            try? handle.write(contentsOf: data)
        }
        check("doubao: over-budget append cannot assert turn identity", fresh.poll(root: touched, now: now.addingTimeInterval(20)).first?.sourceEvent == "DoubaoSilent")
        if let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data("{\"role\":\"assistant\"}\n".utf8))
        }
        check("doubao: small final append cannot clear lost identity", fresh.poll(root: touched, now: now.addingTimeInterval(20)).first?.sourceEvent == "DoubaoSilent")
        if let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data("{\"role\":\"user\"}\n".utf8))
        }
        check("doubao: explicit new user restores known turn identity", fresh.poll(root: touched, now: now.addingTimeInterval(20)).first?.sourceEvent == "DoubaoTurn")
    }

    // 9. Doubao 2.40+ cloud Agent mode frontend log lifecycle & boundaries.
    do {
        let logBase = base.appendingPathComponent("frontend-logs", isDirectory: true)
        let emptySessions = base.appendingPathComponent("empty-sessions", isDirectory: true)
        try? FileManager.default.createDirectory(at: logBase, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: emptySessions, withIntermediateDirectories: true)

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        let comps = cal.dateComponents([.year, .month, .day], from: now)
        let logName = String(format: "saman_frontend_%04d.%02d%02d.0.log", comps.year ?? 2026, comps.month ?? 12, comps.day ?? 27)
        let logURL = logBase.appendingPathComponent(logName)

        func fmtTS(_ date: Date) -> String {
            let c = cal.dateComponents([.month, .day, .hour, .minute, .second], from: date)
            return String(format: "%02d%02d/%02d%02d%02d.123456", c.month ?? 1, c.day ?? 1, c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
        }
        func logLine(at date: Date, eventName: String, meta: [String: Any], message: String = "telemetry") -> String {
            let payload: [String: Any] = [
                "version": 1, "type": "event", "level": "info",
                "message": message, "eventName": eventName, "meta": meta
            ]
            let json = String(data: try! JSONSerialization.data(withJSONObject: payload), encoding: .utf8)!
            return "[93226:14090845:\(fmtTS(date)):INFO:FRONTEND(0)] [neotix] [office-api-logger] \"[webview][unknown][flow-web][logifier-report]: \(json)\", source:  (0)\n"
        }
        func appendLog(_ text: String) {
            if !FileManager.default.fileExists(atPath: logURL.path) {
                try? text.write(to: logURL, atomically: true, encoding: .utf8)
                return
            }
            if let handle = try? FileHandle(forWritingTo: logURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data(text.utf8))
            }
        }

        // Cold launch ignores old Agent turns older than adoptAfter (600s) and ignores regular chats.
        let coldAt = now.addingTimeInterval(-1_800)
        appendLog(logLine(at: coldAt, eventName: "on_message_session_start", meta: [
            "conversation_id": "38450000000000001", "chat_session_id": "cold-turn-1",
            "agent_mode": 1, "mode_type": "work_task", "general_agent": "0",
            "computer_type": "cloud", "model_name": "DeepSeek V4.1 Flash"
        ]))
        appendLog(logLine(at: coldAt.addingTimeInterval(15), eventName: "on_message_session_end", meta: [
            "conversation_id": "38450000000000001", "chat_session_id": "cold-turn-1",
            "agent_mode": 1, "mode_type": "work_task", "general_agent": "1",
            "session_success": "1", "agent_error": "0", "cancel_source": ""
        ]))
        appendLog(logLine(at: now.addingTimeInterval(-10), eventName: "on_message_session_start", meta: [
            "conversation_id": "60241608706", "chat_session_id": "regular-chat-1",
            "mode_type": "fast", "general_agent": "0", "model_name": "快速"
        ]))
        appendLog(logLine(at: now.addingTimeInterval(-5), eventName: "on_message_session_end", meta: [
            "conversation_id": "60241608706", "chat_session_id": "regular-chat-1",
            "mode_type": "fast", "general_agent": "0", "session_success": "1", "agent_error": "0", "cancel_source": ""
        ]))

        var tracker = DoubaoTracker()
        let initial = tracker.poll(root: emptySessions, logDirectory: logBase, now: now)
        check("doubao 2.40+: cold old turn and regular chat are ignored", initial.isEmpty)

        // Live cloud Agent turn: start -> receiving -> update -> completed (with model name & zero content leakage).
        let secretPrompt = "绝不外传云端私密文案-8b2d"
        let tStart = now.addingTimeInterval(-20)
        appendLog(logLine(at: tStart, eventName: "on_message_session_start", meta: [
            "conversation_id": "38453551167575298", "chat_session_id": "live-turn-1",
            "agent_mode": 1, "mode_type": "work_task", "general_agent": "0",
            "computer_type": "cloud", "model_name": "DeepSeek V4.1 Flash",
            "content": secretPrompt
        ], message: secretPrompt))
        let started = tracker.poll(root: emptySessions, logDirectory: logBase, now: now)
        let startedEvent = started.first
        let startedSerialized = "\(startedEvent?.title ?? "")|\(startedEvent?.detail ?? "")|\(startedEvent?.model ?? "")|\(startedEvent?.sessionID ?? "")|\(startedEvent?.turnID ?? "")"
        check("doubao 2.40+: cloud agent start enters running with model name",
              started.count == 1 && startedEvent?.status == .running && startedEvent?.sourceEvent == "DoubaoTurn" && startedEvent?.model == "DeepSeek V4.1 Flash")
        check("doubao 2.40+: frontend log content never leaks into event",
              !startedSerialized.contains(secretPrompt))
        check("doubao 2.40+: unchanged log emits nothing on repeat poll",
              tracker.poll(root: emptySessions, logDirectory: logBase, now: now).isEmpty)

        // Receiving + partial line resilience (half-written line without newline is buffered safely).
        let recvLine = logLine(at: now.addingTimeInterval(-10), eventName: "on_message_receiving_start", meta: [
            "conversation_id": "38453551167575298", "chat_session_id": "live-turn-1",
            "agent_mode": 1, "mode_type": "work_task", "general_agent": "1"
        ])
        let splitIdx = recvLine.index(recvLine.startIndex, offsetBy: recvLine.count / 2)
        appendLog(String(recvLine[..<splitIdx]))
        check("doubao 2.40+: incomplete trailing log line is held until newline arrives",
              tracker.poll(root: emptySessions, logDirectory: logBase, now: now).isEmpty)
        appendLog(String(recvLine[splitIdx...]))
        let receiving = tracker.poll(root: emptySessions, logDirectory: logBase, now: now)
        check("doubao 2.40+: completing the line transitions to replying with stable identity",
              receiving.count == 1 && receiving.first?.id == startedEvent?.id && receiving.first?.detail == "正在回复")

        // Real completion signal finishes the same task ID cleanly.
        appendLog(logLine(at: now.addingTimeInterval(-2), eventName: "on_message_session_end", meta: [
            "conversation_id": "38453551167575298", "chat_session_id": "live-turn-1",
            "agent_mode": 1, "mode_type": "work_task", "general_agent": "1",
            "model_name": "DeepSeek V4.1 Flash",
            "session_success": "1", "agent_error": "0", "cancel_source": ""
        ]))
        let finished = tracker.poll(root: emptySessions, logDirectory: logBase, now: now)
        check("doubao 2.40+: on_message_session_end completes the same turn",
              finished.count == 1 && finished.first?.id == startedEvent?.id && finished.first?.status == .completed && finished.first?.sourceEvent == "DoubaoStop")

        // Resume task: general_agent starts "0" and turns "1" on receiving_start; session_success "0" reports unknown, never completed.
        appendLog(logLine(at: now.addingTimeInterval(-8), eventName: "on_message_session_start", meta: [
            "conversation_id": "38453551167575299", "chat_session_id": "resume-turn-1",
            "general_agent": "0", "chat_session_scene": "resume_task"
        ]))
        check("doubao 2.40+: unconfirmed resume_task waits until general_agent=1",
              tracker.poll(root: emptySessions, logDirectory: logBase, now: now).isEmpty)
        appendLog(logLine(at: now.addingTimeInterval(-6), eventName: "on_message_receiving_start", meta: [
            "conversation_id": "38453551167575299", "chat_session_id": "resume-turn-1",
            "general_agent": "1", "chat_session_scene": "resume_task"
        ]))
        let resumed = tracker.poll(root: emptySessions, logDirectory: logBase, now: now)
        check("doubao 2.40+: resume_task activates once general_agent=1 arrives",
              resumed.count == 1 && resumed.first?.status == .running)
        appendLog(logLine(at: now.addingTimeInterval(-1), eventName: "on_message_session_end", meta: [
            "conversation_id": "38453551167575299", "chat_session_id": "resume-turn-1",
            "general_agent": "1", "session_success": "0", "agent_error": "0", "cancel_source": ""
        ]))
        let unknownEnd = tracker.poll(root: emptySessions, logDirectory: logBase, now: now)
        check("doubao 2.40+: session_success=0 without explicit error reports unknown, never completed",
              unknownEnd.count == 1 && unknownEnd.first?.status == .cancelled && unknownEnd.first?.sourceEvent == "DoubaoAbandoned")

        // Cancel & error end states map honestly.
        appendLog(logLine(at: now, eventName: "on_message_session_start", meta: [
            "conversation_id": "38453551167575298", "chat_session_id": "cancel-turn-2",
            "agent_mode": 1, "mode_type": "work_task"
        ]))
        _ = tracker.poll(root: emptySessions, logDirectory: logBase, now: now)
        appendLog(logLine(at: now.addingTimeInterval(1), eventName: "on_message_session_end", meta: [
            "conversation_id": "38453551167575298", "chat_session_id": "cancel-turn-2",
            "agent_mode": 1, "session_success": "0", "agent_error": "0", "cancel_source": "user_stop"
        ]))
        let cancelled = tracker.poll(root: emptySessions, logDirectory: logBase, now: now.addingTimeInterval(1))
        check("doubao 2.40+: cancel_source reports cancelled",
              cancelled.count == 1 && cancelled.first?.status == .cancelled && cancelled.first?.sourceEvent == "DoubaoCancel")

        appendLog(logLine(at: now.addingTimeInterval(2), eventName: "on_message_session_start", meta: [
            "conversation_id": "38453551167575298", "chat_session_id": "error-turn-3",
            "agent_mode": 1, "mode_type": "work_task"
        ]))
        _ = tracker.poll(root: emptySessions, logDirectory: logBase, now: now.addingTimeInterval(2))
        appendLog(logLine(at: now.addingTimeInterval(3), eventName: "on_message_session_end", meta: [
            "conversation_id": "38453551167575298", "chat_session_id": "error-turn-3",
            "agent_mode": 1, "session_success": "0", "agent_error": "1", "cancel_source": ""
        ]))
        let errored = tracker.poll(root: emptySessions, logDirectory: logBase, now: now.addingTimeInterval(3))
        check("doubao 2.40+: agent_error=1 reports failed",
              errored.count == 1 && errored.first?.status == .failed && errored.first?.sourceEvent == "DoubaoError")

        // Stale running turn becomes unknown (DoubaoSilent) after staleAfter, never completed.
        appendLog(logLine(at: now.addingTimeInterval(4), eventName: "on_message_session_start", meta: [
            "conversation_id": "38453551167575298", "chat_session_id": "stale-turn-4",
            "agent_mode": 1, "mode_type": "work_task"
        ]))
        _ = tracker.poll(root: emptySessions, logDirectory: logBase, now: now.addingTimeInterval(4))
        let stale = tracker.poll(root: emptySessions, logDirectory: logBase, now: now.addingTimeInterval(300))
        check("doubao 2.40+: silent in-flight turn becomes unknown, never completed",
              stale.count == 1 && stale.first?.status == .running && stale.first?.sourceEvent == "DoubaoSilent")

        // Coexistence deduplication: when an active local trajectory.jsonl exists for the same conversation,
        // the frontend log does not emit a duplicate event.
        let coexSessions = base.appendingPathComponent("coex-sessions", isDirectory: true)
        _ = write(coexSessions, session: "38453551167575300", agent: "m_main", rows: [user(), assistant(tool: "Bash")], age: 2, now: now)
        let coexLogs = base.appendingPathComponent("coex-logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: coexLogs, withIntermediateDirectories: true)
        let coexLogFile = coexLogs.appendingPathComponent(logName)
        let coexLine = logLine(at: now.addingTimeInterval(-2), eventName: "on_message_session_start", meta: [
            "conversation_id": "38453551167575300", "chat_session_id": "local-coex-turn",
            "agent_mode": 1, "mode_type": "work_task", "computer_type": "local"
        ])
        try? coexLine.write(to: coexLogFile, atomically: true, encoding: .utf8)
        var coexTracker = DoubaoTracker()
        let coexEvents = coexTracker.poll(root: coexSessions, logDirectory: coexLogs, now: now)
        check("doubao 2.40+: active local trajectory suppresses duplicate frontend log row",
              coexEvents.count == 1 && coexEvents.first?.detail?.contains("执行命令") == true)

        // Regression: Doubao 2.40+ local Agent Turn 1 omits leading `role: "user"` in trajectory.jsonl
        // (row 0 begins at offset 0 with `role: "assistant"`). Turn 1 must report running/completed
        // cleanly, and Turn 2 (with `role: "user"`) must receive a distinct turnID.
        let turn1Sessions = base.appendingPathComponent("turn1-no-user-sessions", isDirectory: true)
        let turn1File = write(turn1Sessions, session: "38462265738415618", agent: "m_0cwruJayaEG",
                              rows: [assistant(tool: "Read"), toolResult()], age: 3, now: now)
        var turn1Tracker = DoubaoTracker()
        let turn1Running = turn1Tracker.poll(root: turn1Sessions, logDirectory: emptySessions, now: now)
        check("doubao 2.40+: Turn 1 local trajectory without leading user row reports running, not DoubaoSilent",
              turn1Running.count == 1 &&
              turn1Running.first?.status == .running &&
              turn1Running.first?.sourceEvent == "DoubaoTurn" &&
              turn1Running.first?.detail?.contains("读取文件") == true)

        _ = write(turn1Sessions, session: "38462265738415618", agent: "m_0cwruJayaEG",
                  rows: [assistant(tool: "Read"), toolResult(), assistant()], age: 1, now: now)
        let turn1Finished = turn1Tracker.poll(root: turn1Sessions, logDirectory: emptySessions, now: now)
        check("doubao 2.40+: Turn 1 without leading user row completes with same task identity",
              turn1Finished.count == 1 &&
              turn1Finished.first?.status == .completed &&
              turn1Finished.first?.sourceEvent == "DoubaoStop" &&
              turn1Finished.first?.id == turn1Running.first?.id)

        _ = write(turn1Sessions, session: "38462265738415618", agent: "m_0cwruJayaEG",
                  rows: [assistant(tool: "Read"), toolResult(), assistant(), user(), assistant(tool: "Bash")], age: 0, now: now)
        let turn2Running = turn1Tracker.poll(root: turn1Sessions, logDirectory: emptySessions, now: now)
        check("doubao 2.40+: Turn 2 user row creates distinct turn identity after Turn 1",
              turn2Running.count == 1 &&
              turn2Running.first?.status == .running &&
              turn2Running.first?.turnID != turn1Running.first?.turnID)
        _ = turn1File

        // Regression: New conversation frontend log with empty conversation_id on start + on_batch_message_receiving_start.
        let newConvLogs = base.appendingPathComponent("new-conv-logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: newConvLogs, withIntermediateDirectories: true)
        let newConvLogFile = newConvLogs.appendingPathComponent(logName)
        let newConvChunk =
            logLine(at: now.addingTimeInterval(-6), eventName: "on_message_session_start", meta: [
                "conversation_id": "", "chat_session_id": "new-conv-turn-1",
                "agent_mode": 1, "mode_type": "work_task", "general_agent": "0", "model_name": "GLM 5.4"
            ]) +
            logLine(at: now.addingTimeInterval(-5), eventName: "on_message_sending_end", meta: [
                "conversation_id": "38462265738499999", "chat_session_id": "new-conv-turn-1",
                "general_agent": "0"
            ]) +
            logLine(at: now.addingTimeInterval(-4), eventName: "on_batch_message_receiving_start", meta: [
                "conversation_id": "38462265738499999", "chat_session_id": "new-conv-turn-1",
                "general_agent": "0"
            ])
        try? newConvChunk.write(to: newConvLogFile, atomically: true, encoding: .utf8)
        var newConvTracker = DoubaoTracker()
        let newConvEvents = newConvTracker.poll(root: emptySessions, logDirectory: newConvLogs, now: now)
        check("doubao 2.40+: empty initial conversation_id merges agent mode/model and tracks on_batch_message_receiving_start",
              newConvEvents.count == 1 &&
              newConvEvents.first?.status == .running &&
              newConvEvents.first?.detail == "正在回复" &&
              newConvEvents.first?.model == "GLM 5.4")
    }
}
