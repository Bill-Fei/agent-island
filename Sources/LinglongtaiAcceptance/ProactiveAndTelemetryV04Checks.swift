import Foundation
import LinglongtaiShared

func runProactiveAndTelemetryV04Checks(_ check: (String, Bool) -> Void) {
    let now = Date(timeIntervalSince1970: 1_798_340_000)

    // 1. Codex reasoning_output_tokens + rate_limits quota parsing
    let codexFixture = """
    {"timestamp":"2026-12-27T02:00:00Z","type":"turn_context","payload":{"model":"gpt-6.3-codex"}}
    {"timestamp":"2026-12-27T02:05:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":10000,"cached_input_tokens":8000,"cache_write_input_tokens":0,"output_tokens":1000,"reasoning_output_tokens":450,"total_tokens":11000}},"rate_limits":{"primary":{"used_percent":15,"window_minutes":300,"resets_at":\(Int(now.timeIntervalSince1970 + 7200))},"secondary":{"used_percent":4,"window_minutes":10080,"resets_at":\(Int(now.timeIntervalSince1970 + 259200))}}}}
    """
    let codexParsed = ModelTokenUsageScanner.parseCodexDataWithQuota(Data(codexFixture.utf8), fileDigest: "v04-codex")
    check("v0.4 codex parser extracts reasoning_output_tokens", codexParsed.records.first?.reasoningOutput == 450)
    check("v0.4 codex parser computes remaining 5h/7d quota percentages",
          codexParsed.quota?.primary?.remainingPercent == 85 &&
          codexParsed.quota?.secondary?.remainingPercent == 96)
    check("v0.4 fresh quota snapshot is usable", codexParsed.quota?.hasUsableWindow(at: now) == true)

    let expiredQuota = AgentQuotaSnapshot(
        attribution: .codex,
        primary: AgentQuotaWindow(label: "5h", windowMinutes: 300, remainingPercent: 10, resetsAt: now.addingTimeInterval(-60)),
        secondary: nil,
        observedAt: now.addingTimeInterval(-3600)
    )
    check("v0.4 expired quota window is suppressed honestly", !expiredQuota.hasUsableWindow(at: now))

    // 2. Magpie ttft_ms + tok/s live telemetry calculation
    let magpieFixture = """
    {"t":"2026-12-27T02:10:00Z","agent":"antigravity","served":"gemini-4-neon-xhigh","in":1000,"out":300,"cache_read":9000,"cache_write":0,"ms":2000,"ttft_ms":1500,"response_id":"resp-v04-1"}
    """
    let magpieRecs = ModelTokenUsageScanner.parseMagpieData(Data(magpieFixture.utf8))
    check("v0.4 magpie parser extracts ttft_ms", magpieRecs.first?.ttftMs == 1500 && magpieRecs.first?.durationMs == 2000)

    let yesterdayRec = DailyUsageRecord(
        date: "2026-12-26",
        timezone: "Asia/Shanghai",
        deviceId: "test",
        tokens: DailyTokenSummary(
            input: 2000,
            output: 500,
            cacheRead: 5000,
            cacheWrite: 0,
            byModel: [
                DailyModelTokenUsage(
                    model: "gemini-4-neon-xhigh",
                    displayName: "Gemini 4 Neon (XHigh)",
                    family: ModelFamily.gemini.rawValue,
                    attribution: UsageAttribution.antigravity.rawValue,
                    input: 2000,
                    output: 500,
                    cacheRead: 5000,
                    cacheWrite: 0,
                    requests: 5
                )
            ]
        )
    )
    let liveMap = AgentLiveTelemetry.buildByAttribution(
        todayRecords: magpieRecs,
        todayDailyRecord: nil,
        yesterdayDailyRecord: yesterdayRec
    )
    let agyLive = liveMap[.antigravity]
    check("v0.4 live telemetry computes exact tok/s from ms and output",
          agyLive?.tokensPerSecond.map { abs($0 - 150.0) < 0.1 } == true)
    check("v0.4 live telemetry computes exact avg TTFT seconds",
          agyLive?.avgTTFTSeconds.map { abs($0 - 1.5) < 0.01 } == true)
    check("v0.4 live telemetry computes cache hit rate and day-over-day delta",
          agyLive?.cacheHitRate.map { abs($0 - 0.9) < 0.001 } == true &&
          (agyLive?.cacheHitDeltaPoints ?? 0) > 10.0)

    // 3. LoopSpinDetector (happy path, threshold, non-running filter)
    var okTask = AgentTask(
        agent: "Codex",
        title: "Normal",
        status: .running,
        detail: "running",
        model: "gpt-6.3-codex",
        updatedAt: now,
        source: .liveEvent
    )
    okTask.toolSteps = (0..<3).map { i in
        ToolStep(id: "ok-\(i)", label: "执行命令", state: .failed, updatedAt: now.addingTimeInterval(Double(-i * 30)))
    }
    check("v0.4 loop detector stays silent below 4 recent failures", LoopSpinDetector.detect(tasks: [okTask], now: now).isEmpty)

    var spinningTask = AgentTask(
        agent: "Codex",
        title: "Spinning",
        status: .running,
        detail: "running",
        model: "gpt-6.3-codex",
        updatedAt: now,
        source: .liveEvent
    )
    spinningTask.toolSteps = (0..<5).map { i in
        ToolStep(id: "spin-\(i)", label: "执行命令", state: .failed, updatedAt: now.addingTimeInterval(Double(-i * 25)))
    }
    let loopAlerts = LoopSpinDetector.detect(tasks: [spinningTask], now: now)
    check("v0.4 loop detector triggers on >=4 recent failures",
          loopAlerts.count == 1 && loopAlerts[0].severityWatermark == 5 && loopAlerts[0].primaryAgent == .codex)

    var endedSpin = spinningTask
    endedSpin.status = .completed
    check("v0.4 loop detector ignores completed tasks", LoopSpinDetector.detect(tasks: [endedSpin], now: now).isEmpty)

    // 4. RepoCollisionDetector (same-agent safe, cross-agent collision exposes basename only)
    let t1 = UUID()
    let t2 = UUID()
    let sameAgent = [
        ActiveAgentWorkspace(taskID: t1, agent: .codex, gitRoot: "/Users/test/secret-parent/linglongtai-hud"),
        ActiveAgentWorkspace(taskID: t2, agent: .codex, gitRoot: "/Users/test/secret-parent/linglongtai-hud")
    ]
    check("v0.4 repo collision ignores multiple tasks from same agent", RepoCollisionDetector.detect(workspaces: sameAgent).isEmpty)

    let crossAgent = [
        ActiveAgentWorkspace(taskID: t1, agent: .codex, gitRoot: "/Users/test/secret-parent/linglongtai-hud"),
        ActiveAgentWorkspace(taskID: t2, agent: .workBuddy, gitRoot: "/Users/test/secret-parent/linglongtai-hud")
    ]
    let collisionAlerts = RepoCollisionDetector.detect(workspaces: crossAgent)
    check("v0.4 repo collision triggers on 2 distinct agents in same git root", collisionAlerts.count == 1)
    check("v0.4 repo collision exposes basename only and never leaks parent path",
          collisionAlerts.first?.detail.contains("linglongtai-hud") == true &&
          collisionAlerts.first?.detail.contains("secret-parent") == false)

    // 5. LocalUsageDiagnosticsEngine (sanitized JSON + parallel leverage + low cache)
    let diagDay = DailyUsageRecord(
        date: "2026-12-27",
        timezone: "Asia/Shanghai",
        deviceId: "dev",
        workDuration: DailyWorkDurationSummary(
            totalSeconds: 3600,
            hookConfirmedSeconds: 3000,
            localObservedSeconds: 600,
            incomplete: false,
            byAgent: ["claude": 3600, "codex": 3600]
        ),
        turns: DailyTurnSummary(total: 24, byAgent: ["claude": 14, "codex": 10]),
        tokens: DailyTokenSummary(
            input: 400_000,
            output: 100_000,
            cacheRead: 300_000,
            cacheWrite: 100_000,
            byModel: [
                DailyModelTokenUsage(
                    model: "claude-opus-5-6",
                    displayName: "Claude Opus 5.6",
                    family: ModelFamily.claude.rawValue,
                    attribution: UsageAttribution.claude.rawValue,
                    input: 400_000,
                    output: 100_000,
                    cacheRead: 300_000,
                    cacheWrite: 100_000,
                    requests: 20
                )
            ],
            byHour: [DailyHourlyUsage(hour: 10, tokens: 900_000, workSeconds: 3600, requests: 20)]
        )
    )
    let summary = LocalUsageDiagnosticsEngine.buildSummary(records: [diagDay], rangeLabel: "近 7 天", byAgent: false)
    check("v0.4 diagnostics computes 2.0x parallel leverage", abs(summary.parallelLeverage - 2.0) < 0.05)
    let summaryJSON = LocalUsageDiagnosticsEngine.encodeSummaryJSON(summary)
    check("v0.4 diagnostics summary JSON contains no prompt/path keys",
          !summaryJSON.contains("prompt") && !summaryJSON.contains("cwd") && !summaryJSON.contains("conversationID"))
    let insights = LocalUsageDiagnosticsEngine.generateDeterministicInsights(from: summary)
    check("v0.4 deterministic diagnostics emits 3 grounded insights including low cache",
          insights.count == 3 && insights.contains { $0.id == "cache-low" && $0.focusKey == "claude-opus-5-6" })

    // 4. Continuous hourly pulse series never fabricates future hours beyond current wall-clock hour
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
    func localDate(hour: Int, minute: Int = 26) -> Date {
        cal.date(from: DateComponents(year: 2026, month: 12, day: 28, hour: hour, minute: minute))!
    }
    func pt(_ hour: Int, tokens: Int64 = 100_000) -> AgentLiveTelemetry.HourlyPoint {
        .init(hour: hour, cacheTokens: tokens, freshTokens: 10_000, requests: 5, cacheHitRate: 0.9, workSeconds: 300)
    }

    let morningTel = AgentLiveTelemetry(attribution: .antigravity, hourly: [pt(8), pt(9), pt(10), pt(11)])
    let morningSeries = morningTel.continuousHourlySeries(now: localDate(hour: 11, minute: 26), calendar: cal)
    check("v0.4 pulse axis at 11:26 caps at 11:00 and pads leftward to 06:00 (zero future hours)",
          morningSeries.map(\.hour) == [6, 7, 8, 9, 10, 11])

    let singleNowTel = AgentLiveTelemetry(attribution: .antigravity, hourly: [pt(11)])
    let singleNowSeries = singleNowTel.continuousHourlySeries(now: localDate(hour: 11, minute: 26), calendar: cal)
    check("v0.4 single active hour at 11:26 expands only leftward to 06:00..11:00",
          singleNowSeries.map(\.hour) == [6, 7, 8, 9, 10, 11])

    let earlyMorningTel = AgentLiveTelemetry(attribution: .antigravity, hourly: [pt(1), pt(2)])
    let earlyMorningSeries = earlyMorningTel.continuousHourlySeries(now: localDate(hour: 2, minute: 15), calendar: cal)
    check("v0.4 early morning 02:15 axis stops at 02:00 without inventing 03:00..05:00",
          earlyMorningSeries.map(\.hour) == [0, 1, 2])

    let midnightTel = AgentLiveTelemetry(attribution: .antigravity, hourly: [pt(0)])
    let midnightSeries = midnightTel.continuousHourlySeries(now: localDate(hour: 0, minute: 10), calendar: cal)
    check("v0.4 midnight 00:10 axis renders single 00:00 slot without future hours",
          midnightSeries.map(\.hour) == [0])

    let earlierIdleTel = AgentLiveTelemetry(attribution: .antigravity, hourly: [pt(8), pt(9)])
    let earlierIdleSeries = earlierIdleTel.continuousHourlySeries(now: localDate(hour: 11, minute: 26), calendar: cal)
    check("v0.4 earlier activity at 08..09 pads rightward up to elapsed 11:00 only",
          earlierIdleSeries.map(\.hour) == [6, 7, 8, 9, 10, 11])
}
