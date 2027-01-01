import Foundation
import LinglongtaiShared

func runGeminiRevisionChecks(check: (String, Bool) -> Void) {
    // 1. Identity, hybrid polling property & approval relay refusal
    check("gemini: aliases resolve to unified Gemini kind",
          AgentKind.resolve("Gemini") == .gemini &&
          AgentKind.resolve("gemini-cli") == .gemini &&
          AgentKind.resolve("Google Gemini") == .gemini &&
          AgentKind.resolve("com.google.GeminiMacOS") == .gemini)
    check("gemini: kind stays hybrid (not poll-only) and approval relay stays disabled",
          !AgentKind.gemini.isPolledLocally && !ApprovalRelay.supports(.gemini))

    let now = Date(timeIntervalSince1970: 1_798_766_100) // 2027-01-01 ~09:15 local
    let secret = "GEMINI_PRIVACY_SENTINEL_9911"
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]

    // 2. Gemini CLI HookEventMapper full lifecycle + privacy + tool mapping
    func hookPayload(_ event: String, session: String = "gemini-cli-raw-session", extra: [String: Any] = [:]) -> Data {
        var obj: [String: Any] = [
            "hook_event_name": event,
            "session_id": session,
            "prompt": secret,
            "message": secret,
            "tool_input": ["command": secret],
            "tool_response": ["output": secret],
            "cwd": "/private/" + secret,
            "transcript_path": "/private/" + secret + ".json"
        ]
        obj.merge(extra) { _, new in new }
        return (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
    }

    let startEv = HookEventMapper.map(provider: .gemini, payload: hookPayload("SessionStart"), now: now)
    let beforeAgent = HookEventMapper.map(provider: .gemini, payload: hookPayload("BeforeAgent"), now: now.addingTimeInterval(1))
    let beforeTool = HookEventMapper.map(
        provider: .gemini,
        payload: hookPayload("BeforeTool", extra: ["tool_name": "run_shell_command", "call_id": "call-1"]),
        now: now.addingTimeInterval(2)
    )
    let afterTool = HookEventMapper.map(
        provider: .gemini,
        payload: hookPayload("AfterTool", extra: ["tool_name": "run_shell_command", "call_id": "call-1"]),
        now: now.addingTimeInterval(5)
    )
    let notifPerm = HookEventMapper.map(
        provider: .gemini,
        payload: hookPayload("Notification", extra: ["notification_type": "ToolPermission"]),
        now: now.addingTimeInterval(6)
    )
    let notifIgnored = HookEventMapper.map(
        provider: .gemini,
        payload: hookPayload("Notification", extra: ["notification_type": "idle_prompt"]),
        now: now.addingTimeInterval(6)
    )
    let afterAgent = HookEventMapper.map(provider: .gemini, payload: hookPayload("AfterAgent"), now: now.addingTimeInterval(10))
    let sessionEnd = HookEventMapper.map(provider: .gemini, payload: hookPayload("SessionEnd"), now: now.addingTimeInterval(12))
    let nested = HookEventMapper.map(provider: .gemini, payload: hookPayload("AfterAgent", extra: ["agent_id": "sub-1"]), now: now.addingTimeInterval(12))

    let allMapped = [startEv, beforeAgent, beforeTool, afterTool, notifPerm, afterAgent, sessionEnd].compactMap { $0 }
    let encodedAll = allMapped.compactMap { try? encoder.encode($0) }.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n")
    check("gemini cli: maps full Gemini CLI hook lifecycle cleanly",
          startEv?.type == "connection" &&
          beforeAgent?.status == .running && beforeAgent?.sourceEvent == "BeforeAgent" &&
          beforeTool?.status == .running && beforeTool?.toolLabel == "执行命令" && beforeTool?.toolStepID != nil &&
          afterTool?.status == .running && afterTool?.toolStepID == beforeTool?.toolStepID &&
          notifPerm?.status == .waiting && notifPerm?.requiresApproval == true &&
          notifIgnored == nil && nested == nil &&
          afterAgent?.status == .completed && afterAgent?.sourceEvent == "AfterAgent" &&
          sessionEnd?.type == "end-session" && sessionEnd?.status == .cancelled)
    check("gemini cli: privacy sentinel and raw session id never persist in mapped events",
          !encodedAll.contains(secret) && !encodedAll.contains("gemini-cli-raw-session"))
    check("gemini cli: ToolStep classifies Gemini CLI tool names",
          ToolStep.label(for: "run_shell_command") == "执行命令" &&
          ToolStep.label(for: "replace") == "编辑文件" &&
          ToolStep.label(for: "list_directory") == "读取文件" &&
          ToolStep.label(for: "glob") == "检索文件" &&
          ToolStep.label(for: "google_web_search") == "搜索资料" &&
          ToolStep.label(for: "web_fetch") == "读取网页")

    if let beforeTool, let afterTool {
        var task = AgentTask(agent: "Gemini", title: "Gemini 会话", status: .running, detail: "working", model: "Gemini", source: .liveEvent, sourceEvent: "BeforeTool")
        task.recordToolEvent(beforeTool)
        let runningState = task.toolSteps.first?.state == .running && task.statusLabel == "执行工具" && !task.isLocallyPolled
        task.recordToolEvent(afterTool)
        check("gemini cli: BeforeTool/AfterTool update ToolStep lifecycle and remain non-polled",
              runningState && task.returnedToolSteps.count == 1 && task.returnedToolSteps.first?.label == "执行命令")
    } else {
        check("gemini cli: BeforeTool/AfterTool update ToolStep lifecycle and remain non-polled", false)
    }

    // 3. HookTurnTracker & AIWorkDuration for Gemini CLI (including interrupted turn retirement)
    var turnTracker = HookTurnTracker()
    var duration = AIWorkDuration()
    if let b1 = beforeAgent, let a1 = afterAgent {
        let r1 = turnTracker.route(b1)
        let r2 = turnTracker.route(a1)
        for ev in r1 + r2 { duration.consume(ev) }
        check("gemini cli: BeforeAgent -> AfterAgent routes to one turn and counts confirmed work time",
              r1.count == 1 && r2.count == 1 && r1[0].id == r2[0].id &&
              Int(duration.summary(now: now.addingTimeInterval(20)).seconds.rounded()) == 9)

        // Interrupted turn (no AfterAgent) followed by next BeforeAgent retires cleanly without ambiguity
        let interrupted = HookEventMapper.map(provider: .gemini, payload: hookPayload("BeforeAgent"), now: now.addingTimeInterval(30))!
        let nextPrompt = HookEventMapper.map(provider: .gemini, payload: hookPayload("BeforeAgent"), now: now.addingTimeInterval(50))!
        let nextDone = HookEventMapper.map(provider: .gemini, payload: hookPayload("AfterAgent"), now: now.addingTimeInterval(65))!
        let ri = turnTracker.route(interrupted)
        let rn = turnTracker.route(nextPrompt)
        let rd = turnTracker.route(nextDone)
        for ev in ri + rn + rd { duration.consume(ev) }
        check("gemini cli: interrupted turn followed by BeforeAgent retires without wedging ambiguous",
              ri.count == 1 && rn.count == 1 && rd.count == 1 &&
              rn[0].type == "upsert" && rn[0].id != ri[0].id && rd[0].id == rn[0].id &&
              Int(duration.summary(now: now.addingTimeInterval(70)).seconds.rounded()) == 24)
    } else {
        check("gemini cli: BeforeAgent -> AfterAgent routes to one turn and counts confirmed work time", false)
    }

    // 4. IntegrationConfiguration for Gemini CLI: 5000 ms timeout + preserves Orca hooks & mcpServers
    do {
        let binary = URL(fileURLWithPath: "/Users/fixture/Library/Application Support/LinglongtaiHUD/bin/linglongtaictl")
        let home = URL(fileURLWithPath: "/Users/fixture")
        let orcaSeed: [String: Any] = [
            "mcpServers": ["pencil": ["command": "/tmp/mcp"]],
            "security": ["auth": ["selectedType": "gemini-api-key"]],
            "hooks": [
                "BeforeAgent": [["hooks": [["type": "command", "command": "/bin/sh '/Users/fixture/.orca/agent-hooks/gemini-hook.sh'", "timeout": 10000]]]]
            ]
        ]
        let original = try JSONSerialization.data(withJSONObject: orcaSeed)
        let merged = try IntegrationConfiguration.merge(original, binary: binary, provider: .gemini, home: home)
        let mergedObj = try JSONSerialization.jsonObject(with: merged) as! [String: Any]
        let mergedHooks = mergedObj["hooks"] as! [String: [[String: Any]]]
        let beforeAgentGroups = mergedHooks["BeforeAgent"] ?? []
        let notifGroups = mergedHooks["Notification"] ?? []
        let islandEntry = beforeAgentGroups.flatMap { $0["hooks"] as? [[String: Any]] ?? [] }
            .first { ($0["command"] as? String)?.contains("hook --provider gemini") == true }
        let mergedText = String(decoding: merged, as: UTF8.self)

        check("gemini cli: IntegrationConfiguration uses 5000ms timeout, ToolPermission matcher, and preserves Orca/mcpServers/security",
              IntegrationConfiguration.relativePath(for: .gemini) == ".gemini/settings.json" &&
              IntegrationConfiguration.observerTimeout(for: .gemini) == 5000 &&
              IntegrationConfiguration.observerTimeout(for: .claude) == 2 &&
              IntegrationConfiguration.isInstalled(merged, binary: binary, provider: .gemini) &&
              islandEntry?["timeout"] as? Int == 5000 &&
              beforeAgentGroups.count == 2 &&
              notifGroups.first?["matcher"] as? String == "ToolPermission|permission_prompt|elicitation_dialog|agent_needs_input" &&
              mergedText.contains("gemini-hook.sh") &&
              mergedText.contains("gemini-api-key") &&
              mergedText.contains("/tmp/mcp"))

        let uninstalled = try IntegrationConfiguration.merge(merged, binary: binary, provider: .gemini, uninstall: true, home: home)
        let uninstalledText = String(decoding: uninstalled, as: UTF8.self)
        check("gemini cli: uninstall removes only island hooks and preserves Orca hooks",
              !IntegrationConfiguration.isInstalled(uninstalled, binary: binary, provider: .gemini) &&
              uninstalledText.contains("gemini-hook.sh") &&
              uninstalledText.contains("gemini-api-key"))
    } catch {
        check("gemini cli: IntegrationConfiguration merge/uninstall fixture threw", false)
    }

    // 5. Gemini Desktop diagnostic*.log observer: lifecycle, partial line, silence, cold launch, cancel/error, symlink refusal
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("island-gemini-desktop-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    do {
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        func logStamp(_ date: Date) -> String {
            let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second, .nanosecond], from: date)
            let ms = (c.nanosecond ?? 0) / 1_000_000
            return String(format: "%04d%02d%02d-%02d%02d%02d.%03d",
                          c.year ?? 2027, c.month ?? 1, c.day ?? 1,
                          c.hour ?? 0, c.minute ?? 0, c.second ?? 0, ms)
        }

        let logFile = tmpDir.appendingPathComponent("diagnostic20270101-092212-8F9F.log")
        let t0 = now
        let startLine = "\(logStamp(t0)) [com.apple.root.user-initiated-qos.cooperative] [RobinProcessQueryStreamer.swift openTurn(_:warmStreamClaim:target:didSend:):780] [Stream] SEND#1: initialRequest\n"
        let toolSessLine = "\(logStamp(t0.addingTimeInterval(0.4))) [com.apple.root.user-initiated-qos.cooperative] [RobinProcessQueryStreamer.swift ensureRemoteToolSession(routingKey:host:):1805] [Stream] [0.400s] Starting ExecuteRemoteTools session (routingKey from conversation_id)\n"
        let benignErrLine = "\(logStamp(t0.addingTimeInterval(0.5))) [com.apple.root.user-initiated-qos.cooperative] [RobinProcessQueryStreamer.swift loadTools():900] [Stream] Failed to load tools: \(secret)\n"
        try Data((startLine + toolSessLine + benignErrLine).utf8).write(to: logFile)

        var desktopTracker = GeminiDesktopTracker()
        let firstEvents = desktopTracker.poll(directory: tmpDir, now: t0.addingTimeInterval(1))
        let firstEv = firstEvents.first
        let firstEncoded = firstEv.flatMap { try? encoder.encode($0) }.map { String(decoding: $0, as: UTF8.self) } ?? ""
        check("gemini desktop: openTurn emits running sending state, ignores benign load error, leaks zero secret",
              firstEvents.count == 1 &&
              firstEv?.agent == "Gemini" &&
              firstEv?.status == .running &&
              firstEv?.sourceEvent == "GeminiDesktopTurn" &&
              firstEv?.detail == "已收到你的请求，正在处理" &&
              firstEv?.sessionID != beforeAgent?.sessionID &&
              !firstEncoded.contains(secret))

        // Verify AgentTask.isLocallyPolled distinguishes Desktop from CLI
        if let firstEv {
            let desktopTask = AgentTask(
                id: firstEv.id ?? UUID(),
                agent: firstEv.agent ?? "Gemini",
                title: firstEv.title ?? "Gemini 会话",
                status: firstEv.status ?? .running,
                detail: firstEv.detail ?? "",
                model: firstEv.model ?? "Gemini",
                updatedAt: firstEv.createdAt ?? t0,
                source: .liveEvent,
                sourceEvent: firstEv.sourceEvent,
                sessionID: firstEv.sessionID,
                turnID: firstEv.turnID
            )
            check("gemini desktop: task isLocallyPolled is true and AIWorkDuration ignores desktop event",
                  desktopTask.isLocallyPolled && AgentActivityMotion.isExecuting(desktopTask, now: t0.addingTimeInterval(2)))
            var desktopDur = AIWorkDuration()
            desktopDur.consume(firstEv)
            check("gemini desktop: AIWorkDuration ignores GeminiDesktop events defensively",
                  !desktopDur.summary(now: t0.addingTimeInterval(10)).incomplete &&
                  desktopDur.summary(now: t0.addingTimeInterval(10)).seconds == 0)
        }

        // Unchanged poll emits nothing
        check("gemini desktop: unchanged log emits no duplicate event",
              desktopTracker.poll(directory: tmpDir, now: t0.addingTimeInterval(2)).isEmpty)

        // Append RECV# + partial completion line (without trailing newline) -> stays receiving
        let recvLine = "\(logStamp(t0.addingTimeInterval(3))) [com.apple.root.user-initiated-qos.cooperative] [RobinProcessQueryStreamer.swift finishGenerateResponse(isMessageTreeCompleted:host:):1869] [Stream] [3.000s] RECV#1: ClientGenerateResponseStream.data (treeComplete=false) [raw=128B]\n"
        let partialEndPrefix = "\(logStamp(t0.addingTimeInterval(9))) [com.apple.root.user-initiated-qos.cooperative] [RobinProcessQueryStreamer.swift end():1532] [Stream] ProcessQuery"
        let partialEndSuffix = " complete, keeping ExecuteRemoteTools session alive\n"
        let fh = try FileHandle(forWritingTo: logFile)
        try fh.seekToEnd()
        try fh.write(contentsOf: Data((recvLine + partialEndPrefix).utf8))
        try fh.close()

        let recvEvents = desktopTracker.poll(directory: tmpDir, now: t0.addingTimeInterval(9.5))
        check("gemini desktop: RECV transitions to receiving and partial trailing line is buffered",
              recvEvents.count == 1 &&
              recvEvents[0].id == firstEv?.id &&
              recvEvents[0].status == .running &&
              recvEvents[0].detail == "正在回复")

        // Complete the trailing line -> transitions to finished (.completed)
        let fh2 = try FileHandle(forWritingTo: logFile)
        try fh2.seekToEnd()
        try fh2.write(contentsOf: Data(partialEndSuffix.utf8))
        try fh2.close()

        let doneEvents = desktopTracker.poll(directory: tmpDir, now: t0.addingTimeInterval(10))
        check("gemini desktop: completed trailing end() line marks turn completed with same task ID",
              doneEvents.count == 1 &&
              doneEvents[0].id == firstEv?.id &&
              doneEvents[0].status == .completed &&
              doneEvents[0].sourceEvent == "GeminiDesktopStop")

        // Fresh tracker restarting on the same log produces deterministic task ID (within adoptAfter)
        var restartedTracker = GeminiDesktopTracker()
        let restartedEvents = restartedTracker.poll(directory: tmpDir, now: t0.addingTimeInterval(30))
        check("gemini desktop: restart produces deterministic task ID for the same turn",
              restartedEvents.count == 1 && restartedEvents[0].id == firstEv?.id && restartedEvents[0].status == .completed)

        // Cold launch guard: older than adoptAfter (600s) is silently ignored
        var coldTracker = GeminiDesktopTracker()
        let coldEvents = coldTracker.poll(directory: tmpDir, now: t0.addingTimeInterval(900))
        check("gemini desktop: cold launch ignores turns older than adoptAfter", coldEvents.isEmpty)

        // Second turn that stalls silently -> GeminiDesktopSilent after staleAfter (240s), never completed
        let t2 = t0.addingTimeInterval(100)
        let turn2Start = "\(logStamp(t2)) [com.apple.root.user-initiated-qos.cooperative] [RobinProcessQueryStreamer.swift openTurn(_:warmStreamClaim:target:didSend:):780] [Stream] SEND#1: initialRequest\n"
        let fh3 = try FileHandle(forWritingTo: logFile)
        try fh3.seekToEnd()
        try fh3.write(contentsOf: Data(turn2Start.utf8))
        try fh3.close()

        let t2Running = desktopTracker.poll(directory: tmpDir, now: t2.addingTimeInterval(2))
        let t2Silent = desktopTracker.poll(directory: tmpDir, now: t2.addingTimeInterval(DoubaoTrajectory.staleAfter + 15))
        check("gemini desktop: new openTurn gets distinct task ID and silence >= 240s reports GeminiDesktopSilent",
              t2Running.count == 1 && t2Running[0].id != firstEv?.id && t2Running[0].status == .running &&
              t2Silent.count == 1 && t2Silent[0].id == t2Running[0].id &&
              t2Silent[0].status == .running && t2Silent[0].sourceEvent == "GeminiDesktopSilent")

        // Third turn cancelled & fourth turn failed
        let t3 = t2.addingTimeInterval(400)
        let cancelLines =
            "\(logStamp(t3)) [q] [RobinProcessQueryStreamer.swift openTurn(_:):780] [Stream] SEND#1: initialRequest\n" +
            "\(logStamp(t3.addingTimeInterval(2))) [q] [RobinProcessQueryStreamer.swift end():1540] [Stream] Stream cancelled by user\n"
        let fh4 = try FileHandle(forWritingTo: logFile)
        try fh4.seekToEnd()
        try fh4.write(contentsOf: Data(cancelLines.utf8))
        try fh4.close()
        let t3Cancel = desktopTracker.poll(directory: tmpDir, now: t3.addingTimeInterval(3))
        check("gemini desktop: explicit cancellation maps to cancelled (GeminiDesktopCancel)",
              t3Cancel.count == 1 && t3Cancel[0].status == .cancelled && t3Cancel[0].sourceEvent == "GeminiDesktopCancel")

        let t4 = t3.addingTimeInterval(20)
        let failLines =
            "\(logStamp(t4)) [q] [RobinProcessQueryStreamer.swift openTurn(_:):780] [Stream] SEND#1: initialRequest\n" +
            "\(logStamp(t4.addingTimeInterval(2))) [q] [ChatQueryHandler.swift processStreamResponses():2880] [Stream] Stream failed with transport error\n"
        let fh5 = try FileHandle(forWritingTo: logFile)
        try fh5.seekToEnd()
        try fh5.write(contentsOf: Data(failLines.utf8))
        try fh5.close()
        let t4Fail = desktopTracker.poll(directory: tmpDir, now: t4.addingTimeInterval(3))
        check("gemini desktop: explicit stream failure maps to failed (GeminiDesktopError)",
              t4Fail.count == 1 && t4Fail[0].status == .failed && t4Fail[0].sourceEvent == "GeminiDesktopError")

        // Symlink log directory/file must be refused
        let symDir = tmpDir.appendingPathComponent("sym-only", isDirectory: true)
        try FileManager.default.createDirectory(at: symDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: symDir.appendingPathComponent("diagnostic20270101-100000-ABCD.log"),
            withDestinationURL: logFile
        )
        var symTracker = GeminiDesktopTracker()
        check("gemini desktop: symlinked diagnostic log is refused",
              symTracker.poll(directory: symDir, now: t4.addingTimeInterval(5)).isEmpty)
    } catch {
        check("gemini desktop: fixture setup threw \(error)", false)
    }
}
