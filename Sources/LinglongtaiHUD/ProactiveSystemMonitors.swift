import CoreAudio
import Darwin
import Foundation
import LinglongtaiShared

#if canImport(FoundationModels)
import FoundationModels
#endif

// MARK: - Zero-Permission Meeting / Recording Auto-Mute Detector

/// Checks whether any real (non-virtual) audio input device on the Mac is
/// actively running somewhere in the system (Zoom, Feishu, Meet, Teams,
/// FaceTime, screen recording with mic) via read-only CoreAudio hardware
/// status. Excludes virtual/aggregate loopback drivers to avoid false positives,
/// never prompts for microphone permission, and never captures audio.
enum MeetingMuteMonitor {
    static func isMicrophoneActiveInSystem() -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        ) == noErr, dataSize > 0 else {
            return isDefaultInputActiveFallback()
        }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: AudioDeviceID(kAudioObjectUnknown), count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &devices
        ) == noErr else {
            return isDefaultInputActiveFallback()
        }

        for deviceID in devices where deviceID != AudioDeviceID(kAudioObjectUnknown) {
            guard hasInputChannels(deviceID), !isVirtualOrAggregateDevice(deviceID) else { continue }
            if isDeviceRunningSomewhere(deviceID) {
                return true
            }
        }
        return false
    }

    private static func isDefaultInputActiveFallback() -> Bool {
        var defaultInputID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &defaultInputID
        )
        guard status == noErr, defaultInputID != AudioDeviceID(kAudioObjectUnknown) else {
            return false
        }
        return !isVirtualOrAggregateDevice(defaultInputID) && isDeviceRunningSomewhere(defaultInputID)
    }

    private static func hasInputChannels(_ deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr, size > 0 else {
            return false
        }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, raw) == noErr else {
            return false
        }
        let listPtr = raw.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(listPtr)
        return buffers.contains { $0.mNumberChannels > 0 }
    }

    private static func isVirtualOrAggregateDevice(_ deviceID: AudioDeviceID) -> Bool {
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transport) == noErr else {
            return false
        }
        return transport == kAudioDeviceTransportTypeVirtual || transport == kAudioDeviceTransportTypeAggregate
    }

    private static func isDeviceRunningSomewhere(_ deviceID: AudioDeviceID) -> Bool {
        var isRunning: UInt32 = 0
        var runSize = UInt32(MemoryLayout<UInt32>.size)
        var runAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let runStatus = AudioObjectGetPropertyData(
            deviceID,
            &runAddress,
            0,
            nil,
            &runSize,
            &isRunning
        )
        return runStatus == noErr && isRunning != 0
    }
}

// MARK: - Zero-Subprocess Active Coding Agent Workspace Detector (In-Memory Only)

/// Inspects user-owned running coding agent processes via Darwin `libproc` to
/// resolve active Git roots strictly in memory for multi-Agent write collision
/// warnings. Paths are never persisted or written to event logs.
enum ActiveWorkspaceMonitor {
    static func activeGitRootsByAgent() -> [AgentKind: Set<String>] {
        let uid = getuid()
        let byteCount = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard byteCount > 0 else { return [:] }
        let capacity = Int(byteCount) / MemoryLayout<pid_t>.size + 32
        var pids = [pid_t](repeating: 0, count: capacity)
        let filled = pids.withUnsafeMutableBufferPointer { buf -> Int32 in
            guard let base = buf.baseAddress else { return 0 }
            return proc_listpids(UInt32(PROC_ALL_PIDS), 0, base, Int32(buf.count * MemoryLayout<pid_t>.size))
        }
        let count = max(0, Int(filled) / MemoryLayout<pid_t>.size)
        guard count > 0 else { return [:] }

        var roots: [AgentKind: Set<String>] = [:]
        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)

        for i in 0..<count {
            let pid = pids[i]
            guard pid > 1 else { continue }

            var bsd = proc_bsdshortinfo()
            let bsdLen = proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &bsd, Int32(MemoryLayout<proc_bsdshortinfo>.size))
            guard bsdLen == MemoryLayout<proc_bsdshortinfo>.size, bsd.pbsi_uid == uid else { continue }

            let pathLen = pathBuf.withUnsafeMutableBufferPointer { buf -> Int32 in
                guard let base = buf.baseAddress else { return 0 }
                return proc_pidpath(pid, base, UInt32(buf.count))
            }
            guard pathLen > 0 else { continue }
            let execPath = String(cString: pathBuf).lowercased()
            guard let agent = classifyAgentProcess(pid: pid, execPath: execPath) else { continue }

            var vnode = proc_vnodepathinfo()
            let vLen = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &vnode, Int32(MemoryLayout<proc_vnodepathinfo>.size))
            guard vLen == MemoryLayout<proc_vnodepathinfo>.size else { continue }
            let cwd: String = withUnsafeBytes(of: vnode.pvi_cdir.vip_path) { raw in
                let ptr = raw.bindMemory(to: CChar.self)
                guard let base = ptr.baseAddress else { return "" }
                return String(cString: base)
            }
            guard let gitRoot = GitRootResolver.resolve(from: cwd) else { continue }
            roots[agent, default: []].insert(gitRoot)
        }
        return roots
    }

    private static func classifyAgentProcess(pid: pid_t, execPath: String) -> AgentKind? {
        let name = URL(fileURLWithPath: execPath).lastPathComponent
        if name == "claude" || execPath.contains("/claude-code/") || execPath.contains("/@anthropic-ai/claude-code") {
            return .claude
        }
        if name == "codex" || execPath.contains("/codex/") {
            return .codex
        }
        if name.contains("workbuddy") || execPath.contains("workbuddy") {
            return .workBuddy
        }
        if name.contains("antigravity") || execPath.contains("/antigravity") {
            return .antigravity
        }
        if name == "gemini" || execPath.contains("/@google/gemini-cli") {
            return .gemini
        }
        // Node / Bun hosted CLI agents (e.g. `node .../claude-code/cli.js` or `node .../codex`).
        // Reads ONLY argv[1] script path in memory via read-only sysctl; never stores or reads prompts.
        if name == "node" || name == "bun", let scriptPath = readFirstScriptArgPath(pid: pid)?.lowercased() {
            let scriptName = URL(fileURLWithPath: scriptPath).lastPathComponent
            if scriptName == "claude" || scriptPath.contains("/claude-code/") || scriptPath.contains("@anthropic-ai/claude-code") {
                return .claude
            }
            if scriptName == "codex" || scriptPath.contains("/@openai/codex") || scriptPath.contains("/codex/") {
                return .codex
            }
            if scriptName == "gemini" || scriptPath.contains("/@google/gemini-cli") || scriptPath.contains("/gemini-cli/") {
                return .gemini
            }
        }
        return nil
    }

    private static func readFirstScriptArgPath(pid: pid_t) -> String? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size: size_t = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size, size <= 262_144 else {
            return nil
        }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
            return nil
        }
        let argc: Int32 = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        guard argc >= 2 else { return nil }
        var idx = MemoryLayout<Int32>.size
        // Skip exec_path C-string
        while idx < size && buffer[idx] != 0 { idx += 1 }
        while idx < size && buffer[idx] == 0 { idx += 1 }
        // Skip argv[0]
        while idx < size && buffer[idx] != 0 { idx += 1 }
        while idx < size && buffer[idx] == 0 { idx += 1 }
        // Read argv[1] only if it looks like a script path (not a flag)
        let start = idx
        while idx < size && buffer[idx] != 0 { idx += 1 }
        guard idx > start else { return nil }
        let arg1 = String(decoding: buffer[start..<idx], as: UTF8.self)
        guard !arg1.hasPrefix("-"), arg1.contains("/") else { return nil }
        return arg1
    }
}

// MARK: - On-Device Apple FoundationModels Usage Diagnosis (Strictly Offline & Sanitized)

enum OnDeviceDiagnosisService {
    /// Generates 3 calm, actionable Chinese efficiency insights strictly from the
    /// sanitized numeric `DailyUsageRecord` summary. Uses Apple's on-device
    /// `FoundationModels` when available on macOS 26+, and falls back cleanly to
    /// `LocalUsageDiagnosticsEngine` on older macOS or if Apple Intelligence is off.
    static func diagnose(
        records: [DailyUsageRecord],
        rangeLabel: String,
        byAgent: Bool
    ) async -> UsageDiagnosisReport {
        let summary = LocalUsageDiagnosticsEngine.buildSummary(
            records: records,
            rangeLabel: rangeLabel,
            byAgent: byAgent
        )
        let fallback = LocalUsageDiagnosticsEngine.generateDeterministicInsights(from: summary)
        guard summary.totalTokens > 0 || summary.unionWorkSeconds > 0 else {
            return UsageDiagnosisReport(
                engine: .localAnalytics,
                rangeLabel: rangeLabel,
                insights: fallback
            )
        }

        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            if let aiInsights = await runAppleFoundationModels(summary: summary) {
                return UsageDiagnosisReport(
                    engine: .appleFoundationModels,
                    rangeLabel: rangeLabel,
                    insights: aiInsights
                )
            }
        }
        #endif

        return UsageDiagnosisReport(
            engine: .localAnalytics,
            rangeLabel: rangeLabel,
            insights: fallback
        )
    }

    #if canImport(FoundationModels)
    @available(macOS 26.0, *)
    private static func runAppleFoundationModels(
        summary: LocalUsageDiagnosticsEngine.SanitizedMetricsSummary
    ) async -> [UsageDiagnosisInsight]? {
        let model = SystemLanguageModel.default
        guard case .available = model.availability else { return nil }

        let metricsJSON = LocalUsageDiagnosticsEngine.encodeSummaryJSON(summary)
        let validKeys = Set(summary.topEntities.map(\.key))
        let instructions = """
        你是 Agent 灵动岛的本地离线效能诊断助手。
        规则：
        1. 只能根据输入的纯数字统计 JSON 输出结论，绝不编造不存在的数字或假设审批等待。
        2. 严格输出 JSON 数组，包含 3 个对象，字段为 tag(2-5个中文字)、tone("attention"|"info"|"success")、focusKey(从 topEntities.key 里选最相关的，或 null)、body(1句直白中文建议，不超过42字，不要官话和AI腔)。
        3. 只输出纯 JSON 数组，不要 Markdown 代码块或任何多余文字。
        """
        let prompt = "统计区间 \(summary.rangeLabel) 的脱敏用量 JSON：\n\(metricsJSON)"

        do {
            let session = LanguageModelSession(model: model, instructions: instructions)
            let response = try await session.respond(to: prompt)
            return parseInsightsJSON(response.content, validKeys: validKeys)
        } catch {
            return nil
        }
    }
    #endif

    static func parseInsightsJSON(
        _ rawText: String,
        validKeys: Set<String>
    ) -> [UsageDiagnosisInsight]? {
        var cleaned = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("```") {
            if let firstNewline = cleaned.firstIndex(of: "\n") {
                cleaned = String(cleaned[cleaned.index(after: firstNewline)...])
            }
            if let closing = cleaned.range(of: "```", options: .backwards) {
                cleaned = String(cleaned[..<closing.lowerBound])
            }
            cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let start = cleaned.firstIndex(of: "["), let end = cleaned.lastIndex(of: "]"), start < end {
            cleaned = String(cleaned[start...end])
        }
        guard let data = cleaned.data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return nil
        }
        var parsed: [UsageDiagnosisInsight] = []
        for (idx, item) in array.prefix(3).enumerated() {
            guard let rawTag = item["tag"] as? String,
                  let rawBody = item["body"] as? String else { continue }
            let tag = rawTag.trimmingCharacters(in: .whitespacesAndNewlines)
            let body = rawBody.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !tag.isEmpty, tag.count <= 12, !body.isEmpty, body.count <= 120 else { continue }
            let toneStr = (item["tone"] as? String ?? "info").lowercased()
            let tone = UsageDiagnosisInsight.Tone(rawValue: toneStr) ?? .info
            let rawFocus = (item["focusKey"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let focusKey = rawFocus.flatMap { validKeys.contains($0) ? $0 : nil }
            parsed.append(UsageDiagnosisInsight(
                id: "ai-\(idx)-\(tag)",
                tag: tag,
                tone: tone,
                focusKey: focusKey,
                body: body
            ))
        }
        return parsed.count >= 2 ? parsed : nil
    }
}
