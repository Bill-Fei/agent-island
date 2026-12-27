import LinglongtaiShared
import SwiftUI

private final class TelemetryPaneUIState: ObservableObject {
    @Published var selectedHour: Int?
}

/// Unified, zero-tab right pane for the Hover Expanded Island.
/// Presents top-level cache hit, fresh/thinking output, and call/speed KPIs
/// paired with a luminous continuous hourly pulse curve and a bottom
/// call-density rhythm track (Plan 1).
struct IslandTelemetryPane: View {
    let task: AgentTask
    let state: TaskVisualState
    let conversationTitle: String
    let modelBadge: String?
    @ObservedObject var store: TaskStore
    @ObservedObject var usageStore: UsageDashboardStore
    @ObservedObject var presence: AgentPresence

    @StateObject private var ui = TelemetryPaneUIState()

    private var kind: AgentKind { task.profile.kind }
    private var agentTint: Color { HUDColorTokens.agent(kind) }
    private var telemetry: AgentLiveTelemetry { usageStore.liveTelemetry(for: kind) }
    private var quota: AgentQuotaSnapshot? { usageStore.quota(for: kind) }
    private var proactiveAlert: ProactiveAlert? { store.proactiveAlert(for: task) }

    private var sessionShareText: String? {
        guard let share = telemetry.conversationShare(for: task.sessionID), share >= 0.01 else { return nil }
        let pct = Int((share * 100).rounded())
        return LF("本对话占 %lld%%", pct)
    }

    /// Continuous hourly series padded gently around active hours (at least 6
    /// slots) so the luminous pulse rises organically out of the baseline even
    /// when only 1–4 hours are active today.
    private var continuousHourlyPoints: [AgentLiveTelemetry.HourlyPoint] {
        let active = telemetry.hourly.sorted { $0.hour < $1.hour }
        guard let first = active.first?.hour, let last = active.last?.hour else { return [] }
        let byHour = Dictionary(uniqueKeysWithValues: active.map { ($0.hour, $0) })

        var lo = max(0, first - 2)
        var hi = min(23, last + 2)
        while hi - lo < 5 {
            if lo > 0 { lo -= 1 }
            if hi - lo < 5 && hi < 23 { hi += 1 }
            if lo == 0 && hi == 23 { break }
        }
        return (lo...hi).map { h in
            byHour[h] ?? AgentLiveTelemetry.HourlyPoint(
                hour: h,
                cacheTokens: 0,
                freshTokens: 0,
                requests: 0,
                cacheHitRate: nil,
                workSeconds: 0
            )
        }
    }

    private var focusedPoint: AgentLiveTelemetry.HourlyPoint? {
        let series = continuousHourlyPoints
        if let hour = ui.selectedHour, let match = series.first(where: { $0.hour == hour }) {
            return match
        }
        return telemetry.hourly.max(by: { $0.totalTokens < $1.totalTokens }) ?? series.last
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            compactHeader
            if let alert = proactiveAlert {
                proactiveAlertBanner(alert)
            } else if state == .failed || store.approvalRequest(for: task) != nil {
                criticalStatusBanner
            }

            if telemetry.hasTokenTelemetry {
                kpiRow
                unifiedChartSection
            } else {
                nonTokenFallbackSection
            }

            if let quota {
                quotaStrip(quota)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: task.id) { _ in
            ui.selectedHour = nil
        }
    }

    // MARK: - 1. Compact Header (Single Open Action, Zero Redundant Banner)

    private var compactHeader: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top, spacing: 8) {
                Text(L(conversationTitle))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)

                if kind != .custom {
                    Button {
                        presence.open(kind)
                    } label: {
                        HStack(spacing: 3) {
                            Text(L(presence.opening.contains(kind) ? "打开中…" : "打开"))
                            Image(systemName: "arrow.up.forward")
                                .font(.system(size: 9, weight: .bold))
                        }
                        .font(HUDTypography.captionEmphasis)
                        .foregroundStyle(HUDColorTokens.info)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(HUDColorTokens.info.opacity(0.14), in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .disabled(presence.opening.contains(kind))
                    .help("打开 \(L(task.agent))")
                }
            }

            HStack(spacing: 6) {
                Text(L(task.agent))
                    .foregroundStyle(agentTint)
                    .fontWeight(.medium)
                Text("·")
                    .foregroundStyle(.white.opacity(0.32))
                Text(L(store.plainStatus(for: task)))
                    .foregroundStyle(state == .completed ? HUDColorTokens.success : state.tint)
                if let modelBadge {
                    Text("· \(modelBadge)")
                        .foregroundStyle(.white.opacity(0.46))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                if let sessionShareText {
                    Text("· \(sessionShareText)")
                        .foregroundStyle(.white.opacity(0.46))
                        .lineLimit(1)
                        .fixedSize()
                }
                Spacer(minLength: 0)
            }
            .font(.system(size: 11))

            if let error = presence.launchErrors[kind] {
                Text(L(error))
                    .font(.system(size: 10.5))
                    .foregroundStyle(HUDColorTokens.attention)
                    .lineLimit(1)
            }
        }
        .padding(.bottom, 8)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)
        }
    }

    // MARK: - Optional Proactive / Critical Strip

    private func proactiveAlertBanner(_ alert: ProactiveAlert) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(HUDColorTokens.attention)
            VStack(alignment: .leading, spacing: 1) {
                Text(alert.headline)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(1)
                Text(alert.detail)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button(L("忽略")) {
                store.dismissProactiveAlert(alert)
            }
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.white.opacity(0.7))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.white.opacity(0.09), in: Capsule())
            .buttonStyle(.plain)
            .fixedSize()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(HUDColorTokens.attention.opacity(0.11), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(HUDColorTokens.attention.opacity(0.24)))
    }

    private var criticalStatusBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: state == .failed ? "exclamationmark.circle.fill" : "hand.raised.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(state == .failed ? HUDColorTokens.danger : HUDColorTokens.attention)
            Text(L(state == .failed ? "任务报错，建议打开原应用排查" : "有待批准操作，点击查看详情"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.88))
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            if store.approvalRequest(for: task) != nil {
                Button(L("批准…")) {
                    store.reviewApproval(for: task)
                }
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(HUDColorTokens.attention)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(HUDColorTokens.attention.opacity(0.18), in: Capsule())
                .buttonStyle(.plain)
                .fixedSize()
            } else if state == .failed {
                Button {
                    store.resyncStatus(for: task)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(HUDColorTokens.info)
                }
                .buttonStyle(.plain)
                .help("重新同步状态")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background((state == .failed ? HUDColorTokens.danger : HUDColorTokens.attention).opacity(0.11),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - 2. Three High-Signal Typographic KPIs (All 3 Dimensions Visible Together)

    private var kpiRow: some View {
        HStack(alignment: .top, spacing: 10) {
            // Col 1: Cache Hit Rate + Day-over-Day Delta
            VStack(alignment: .leading, spacing: 2) {
                Text("缓存命中")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.45))
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(cacheHitValueText)
                        .font(.system(size: 15, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Color(red: 0.96, green: 0.965, blue: 0.953))
                    if let deltaText = cacheDeltaText {
                        Text(deltaText.text)
                            .font(.system(size: 10.5, weight: .medium, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(deltaText.positive ? HUDColorTokens.success : HUDColorTokens.attention)
                    }
                }
                Text(LF("缓存读 %@", TokenFormatter.compact(telemetry.todayCounts.cacheRead)))
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.38))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // Col 2: Non-Cache Effective Tokens + Thinking Share
            VStack(alignment: .leading, spacing: 2) {
                Text("非缓存有效")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.45))
                Text(TokenFormatter.compact(telemetry.todayCounts.freshTotal + telemetry.todayCounts.cacheWrite))
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(Color(red: 0.96, green: 0.965, blue: 0.953))
                Text(freshSublineText)
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.38))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // Col 3: Calls & Speed (or Calls & Active Work Time)
            VStack(alignment: .leading, spacing: 2) {
                if let tps = telemetry.tokensPerSecond {
                    Text("调用与速度")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.45))
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(LF("%lld 次", telemetry.requestsToday))
                            .font(.system(size: 15, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(Color(red: 0.96, green: 0.965, blue: 0.953))
                        Text(String(format: "%.0f tok/s", tps))
                            .font(.system(size: 10.5, weight: .medium, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    Text(speedSublineText)
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.38))
                        .lineLimit(1)
                } else {
                    Text("今日调用")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.45))
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(LF("%lld 次", telemetry.requestsToday))
                            .font(.system(size: 15, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(Color(red: 0.96, green: 0.965, blue: 0.953))
                        if telemetry.workSecondsToday > 0 {
                            Text(TokenFormatter.compactDuration(seconds: telemetry.workSecondsToday))
                                .font(.system(size: 10.5, weight: .medium, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.white.opacity(0.55))
                        }
                    }
                    Text(LF("今日共 %@", TokenFormatter.compact(telemetry.todayCounts.total)))
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.38))
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var cacheHitValueText: String {
        guard let rate = telemetry.cacheHitRate else { return "—" }
        return String(format: "%.1f%%", rate * 100.0)
    }

    private var cacheDeltaText: (text: String, positive: Bool)? {
        guard let pts = telemetry.cacheHitDeltaPoints, abs(pts) >= 0.5 else { return nil }
        let sign = pts >= 0 ? "+" : ""
        return (String(format: "%@%.1f%%", sign, pts), pts >= 0)
    }

    private var freshSublineText: String {
        if let thinkShare = telemetry.reasoningShare, thinkShare >= 0.01 {
            return LF("思考占输出 %lld%%", Int((thinkShare * 100).rounded()))
        }
        return LF("入 %@ · 出 %@",
                  TokenFormatter.compact(telemetry.todayCounts.input),
                  TokenFormatter.compact(telemetry.todayCounts.output))
    }

    private var speedSublineText: String {
        if let ttft = telemetry.avgTTFTSeconds, ttft > 0 {
            return LF("首字 %.1fs · 工时 %@", ttft, TokenFormatter.compactDuration(seconds: telemetry.workSecondsToday))
        }
        return LF("工时 %@", TokenFormatter.compactDuration(seconds: telemetry.workSecondsToday))
    }

    // MARK: - 3. Plan 1: Luminous Pulse Curve + Bottom Call-Density Rhythm Track

    private var unifiedChartSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    Text("今日脉冲节奏")
                        .foregroundStyle(.white.opacity(0.62))
                    Text("·")
                        .foregroundStyle(.white.opacity(0.28))
                    Text("底轨为调用密度")
                        .foregroundStyle(.white.opacity(0.38))
                }
                .font(.system(size: 10.5))
                .lineLimit(1)

                Spacer(minLength: 4)

                Text(unifiedReadoutText)
                    .font(.system(size: 10.5, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.86))
                    .lineLimit(1)
            }

            let series = continuousHourlyPoints
            if series.isEmpty {
                Text("今日分时数据暂未生成")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.38))
                    .frame(maxWidth: .infinity, minHeight: 84, alignment: .center)
            } else {
                PulseCurveWithRhythmTrack(
                    points: series,
                    focusedHour: focusedPoint?.hour,
                    tint: agentTint,
                    onSelectHour: { hour in
                        if ui.selectedHour != hour { ui.selectedHour = hour }
                    }
                )
                .frame(height: quota == nil ? 112 : 90)
            }
        }
    }

    private var unifiedReadoutText: String {
        guard let pt = focusedPoint else { return "" }
        guard pt.totalTokens > 0 || pt.requests > 0 else {
            return LF("%@ · 无消耗", pt.hourLabel)
        }
        if let hit = pt.cacheHitRate {
            let hitPct = Int((hit * 100).rounded())
            return LF("%@ · %@ · 命中 %lld%% · %lld次",
                      pt.hourLabel,
                      TokenFormatter.compact(pt.totalTokens),
                      hitPct,
                      pt.requests)
        }
        return LF("%@ · %@ · %lld次", pt.hourLabel, TokenFormatter.compact(pt.totalTokens), pt.requests)
    }

    // MARK: - Honest Fallback for Non-Token Agents (Doubao / Grok Bot)

    private var nonTokenFallbackSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("今日活跃轮次")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.45))
                    Text(LF("%lld 轮", telemetry.turnsToday))
                        .font(.system(size: 16, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Color(red: 0.96, green: 0.965, blue: 0.953))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("今日观察工时")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.45))
                    Text(telemetry.workSecondsToday > 0 ? TokenFormatter.durationLabel(seconds: telemetry.workSecondsToday) : L("0 分钟"))
                        .font(.system(size: 16, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Color(red: 0.96, green: 0.965, blue: 0.953))
                }
                Spacer(minLength: 0)
            }

            if let summary = task.toolStepSummary {
                Text(summary)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white.opacity(0.72))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            Text(LF("%@ 暂不提供本地 Token 日志，仅展示真实观察到的轮次与活跃时长。", L(task.agent)))
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.42))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - 4. Thin 5h / 7d Quota Remaining Strip (Only Shown With Real Fresh Data)

    private func quotaStrip(_ snap: AgentQuotaSnapshot) -> some View {
        HStack(spacing: 14) {
            if let primary = snap.primary {
                quotaBar(window: primary, tint: agentTint)
            }
            if let secondary = snap.secondary {
                quotaBar(window: secondary, tint: HUDColorTokens.success)
            }
        }
        .padding(.top, 8)
        .overlay(alignment: .top) {
            Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)
        }
    }

    private func quotaBar(window: AgentQuotaWindow, tint: Color) -> some View {
        let resetText = window.resetCountdownLabel()
        let barTint = window.remainingPercent <= 20 ? HUDColorTokens.attention : tint
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(LF("%@ 额度", L(window.label)))
                    .foregroundStyle(.white.opacity(0.5))
                Spacer(minLength: 2)
                Text("\(window.remainingPercent)%")
                    .fontWeight(.semibold)
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.9))
                if !resetText.isEmpty {
                    Text("· \(resetText)")
                        .foregroundStyle(.white.opacity(0.38))
                        .lineLimit(1)
                }
            }
            .font(.system(size: 10.5))

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.1))
                    Capsule()
                        .fill(barTint)
                        .frame(width: max(4, geo.size.width * CGFloat(window.remainingPercent) / 100.0))
                }
            }
            .frame(height: 4.5)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}


// MARK: - Plan 1 Native Canvas: Luminous Monotonic Pulse Curve + Call-Density Rhythm Track

/// Draws a horizontal-tangent cubic Bezier area curve (guaranteed never to dip
/// below the baseline) paired with a bottom micro-rhythm call-density track.
/// Zero Swift Charts layout overhead during 120Hz notch expand/collapse.
private struct PulseCurveWithRhythmTrack: View {
    let points: [AgentLiveTelemetry.HourlyPoint]
    let focusedHour: Int?
    let tint: Color
    let onSelectHour: (Int) -> Void

    var body: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            let h = max(1, geo.size.height)
            let padX: CGFloat = 18
            let topY: CGFloat = 10
            let labelBand: CGFloat = 16
            let rhythmBand: CGFloat = 12
            let baseY = max(topY + 12, h - labelBand - rhythmBand)
            let usableH = max(10, baseY - topY)
            let maxTokens = max(1.0, Double(points.map(\.totalTokens).max() ?? 1))
            let maxCalls = max(1.0, Double(points.map(\.requests).max() ?? 1))
            let count = points.count
            let stepX: CGFloat = count > 1 ? (w - padX * 2) / CGFloat(count - 1) : 0

            let coords: [(point: AgentLiveTelemetry.HourlyPoint, pos: CGPoint)] = points.enumerated().map { idx, pt in
                let x = count > 1 ? padX + CGFloat(idx) * stepX : w / 2
                let ratio = CGFloat(Double(pt.totalTokens) / maxTokens)
                let y = baseY - ratio * usableH
                return (pt, CGPoint(x: x, y: y))
            }

            let labelStride = max(1, Int(ceil(Double(count) / 7.0)))
            let focusedX = coords.first(where: { $0.point.hour == focusedHour })?.pos.x
            let visibleLabelIndices: Set<Int> = {
                var selected = Set<Int>()
                var occupiedXs: [CGFloat] = []
                if let fx = focusedX, let fIdx = coords.firstIndex(where: { $0.point.hour == focusedHour }) {
                    selected.insert(fIdx)
                    occupiedXs.append(fx)
                }
                let candidates = coords.indices.filter { idx in
                    idx == 0 || idx == coords.count - 1 || (idx % labelStride == 0)
                }
                for idx in candidates where !selected.contains(idx) {
                    let x = coords[idx].pos.x
                    if occupiedXs.allSatisfy({ abs($0 - x) >= 36 }) {
                        selected.insert(idx)
                        occupiedXs.append(x)
                    }
                }
                return selected
            }()

            ZStack(alignment: .topLeading) {
                Canvas { ctx, _ in
                    // 1. Hairline baseline
                    var baseLine = Path()
                    baseLine.move(to: CGPoint(x: padX - 4, y: baseY))
                    baseLine.addLine(to: CGPoint(x: w - padX + 4, y: baseY))
                    ctx.stroke(baseLine, with: .color(Color.white.opacity(0.08)), lineWidth: 1)

                    // 2. Horizontal-tangent cubic Bezier spline + soft glowing vertical gradient fill
                    if coords.count >= 2 {
                        var strokePath = Path()
                        strokePath.move(to: coords[0].pos)
                        for i in 0..<(coords.count - 1) {
                            let p0 = coords[i].pos
                            let p1 = coords[i + 1].pos
                            let midX = (p0.x + p1.x) * 0.5
                            strokePath.addCurve(
                                to: p1,
                                control1: CGPoint(x: midX, y: p0.y),
                                control2: CGPoint(x: midX, y: p1.y)
                            )
                        }

                        var fillPath = strokePath
                        fillPath.addLine(to: CGPoint(x: coords[coords.count - 1].pos.x, y: baseY))
                        fillPath.addLine(to: CGPoint(x: coords[0].pos.x, y: baseY))
                        fillPath.closeSubpath()

                        let gradient = Gradient(stops: [
                            .init(color: tint.opacity(0.36), location: 0.0),
                            .init(color: tint.opacity(0.10), location: 0.65),
                            .init(color: tint.opacity(0.01), location: 1.0)
                        ])
                        ctx.fill(
                            fillPath,
                            with: .linearGradient(
                                gradient,
                                startPoint: CGPoint(x: 0, y: topY),
                                endPoint: CGPoint(x: 0, y: baseY)
                            )
                        )

                        // Soft luminous outer halo + crisp stroke
                        ctx.stroke(
                            strokePath,
                            with: .color(tint.opacity(0.28)),
                            style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round)
                        )
                        ctx.stroke(
                            strokePath,
                            with: .color(tint),
                            style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)
                        )
                    }

                    // 3. Focus vertical guide, active data dots, and bottom call-density rhythm pills
                    let maxPillW = min(28, max(10, stepX * 0.62))
                    for item in coords {
                        let isFocused = item.point.hour == focusedHour
                        let hasTokens = item.point.totalTokens > 0

                        if isFocused && hasTokens {
                            var guide = Path()
                            guide.move(to: CGPoint(x: item.pos.x, y: item.pos.y + 4))
                            guide.addLine(to: CGPoint(x: item.pos.x, y: baseY))
                            ctx.stroke(
                                guide,
                                with: .color(tint.opacity(0.38)),
                                style: StrokeStyle(lineWidth: 1, dash: [2.5, 2.5])
                            )
                        }

                        if hasTokens {
                            let r: CGFloat = isFocused ? 4.0 : 2.3
                            let circle = Path(ellipseIn: CGRect(x: item.pos.x - r, y: item.pos.y - r, width: r * 2, height: r * 2))
                            if isFocused {
                                let glow = Path(ellipseIn: CGRect(x: item.pos.x - 7, y: item.pos.y - 7, width: 14, height: 14))
                                ctx.fill(glow, with: .color(tint.opacity(0.30)))
                                ctx.fill(circle, with: .color(.white))
                                ctx.stroke(circle, with: .color(tint), lineWidth: 1.6)
                            } else {
                                ctx.fill(circle, with: .color(tint))
                            }
                        }

                        // Bottom micro-rhythm pill (width & opacity encode hourly call frequency)
                        let callRatio = CGFloat(Double(item.point.requests) / maxCalls)
                        let pillW: CGFloat = item.point.requests > 0 ? max(8, callRatio * maxPillW) : 6
                        let pillH: CGFloat = 3.5
                        let pillY = baseY + 5.5
                        let pillRect = CGRect(x: item.pos.x - pillW / 2, y: pillY, width: pillW, height: pillH)
                        let pillPath = Path(roundedRect: pillRect, cornerRadius: pillH / 2)
                        let pillColor: Color = {
                            if item.point.requests == 0 { return Color.white.opacity(0.08) }
                            if isFocused { return HUDColorTokens.success.opacity(0.95) }
                            return tint.opacity(Double(0.28 + callRatio * 0.45))
                        }()
                        ctx.fill(pillPath, with: .color(pillColor))
                    }
                }

                // 4. Crisp X-axis time labels (collision-free even when hovering edge hours)
                ForEach(Array(coords.enumerated()), id: \.element.point.id) { idx, item in
                    let isFocused = item.point.hour == focusedHour
                    if visibleLabelIndices.contains(idx) {
                        Text(item.point.hourLabel)
                            .font(.system(size: 10, weight: isFocused ? .semibold : .regular, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(Color.white.opacity(isFocused ? 0.90 : 0.40))
                            .position(x: item.pos.x, y: h - 7)
                    }
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    guard let nearest = coords.min(by: { abs($0.pos.x - location.x) < abs($1.pos.x - location.x) }) else { return }
                    onSelectHour(nearest.point.hour)
                case .ended:
                    break
                }
            }
            .onTapGesture { location in
                guard let nearest = coords.min(by: { abs($0.pos.x - location.x) < abs($1.pos.x - location.x) }) else { return }
                onSelectHour(nearest.point.hour)
            }
        }
    }
}
