import Charts
import LinglongtaiShared
import SwiftUI

private final class UsageDashboardUIState: ObservableObject {
    @Published var range: UsageDashboardView.TimeRange = .week
    @Published var dimension: UsageDashboardView.BreakdownDimension = .model
    @Published var metric: UsageDashboardView.ChartMetric = .tokens

    init(
        range: UsageDashboardView.TimeRange = .week,
        dimension: UsageDashboardView.BreakdownDimension = .model,
        metric: UsageDashboardView.ChartMetric = .tokens
    ) {
        self.range = range
        self.dimension = dimension
        self.metric = metric
    }
    @Published var selectedEntityKey: String?
    @Published var expandedDateKey: String?
    @Published var showingSyncSheet = false
    @Published var showingJSONSheet = false
    @Published var previewJSONDate: String?
    @Published var hoveredDayKey: String?
    @Published var hoveredHour: Int?
}

/// Standalone native macOS window for reviewing daily AI work duration,
/// per-model token consumption, model share visualizations, and GitHub sync.
struct UsageDashboardView: View {
    enum TimeRange: String, CaseIterable, Identifiable {
        case today = "今日"
        case week = "近 7 天"
        case month = "近 30 天"
        var id: String { rawValue }
        var dayCount: Int {
            switch self {
            case .today: return 1
            case .week: return 7
            case .month: return 30
            }
        }
    }

    enum BreakdownDimension: String, CaseIterable, Identifiable {
        case model = "按模型"
        case agent = "按 Agent"
        var id: String { rawValue }
    }

    enum ChartMetric: String, CaseIterable, Identifiable {
        case tokens = "Token"
        case duration = "AI 工作时长"
        var id: String { rawValue }
    }

    @ObservedObject var store: UsageDashboardStore
    @StateObject private var ui: UsageDashboardUIState

    init(
        store: UsageDashboardStore,
        initialRange: TimeRange = .week,
        initialDimension: BreakdownDimension = .model,
        initialMetric: ChartMetric = .tokens
    ) {
        self.store = store
        _ui = StateObject(wrappedValue: UsageDashboardUIState(
            range: initialRange,
            dimension: initialDimension,
            metric: initialMetric
        ))
    }

    var body: some View {
        ZStack {
            Color(red: 0.055, green: 0.058, blue: 0.066)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                headerBar
                Rectangle().fill(Color.white.opacity(0.07)).frame(height: 1)

                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 20) {
                        if scopedRecords.isEmpty && !store.isScanning {
                            emptyStateView
                        } else {
                            kpiStrip
                            chartsRow
                            dailyLogSection
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 20)
                }

                Rectangle().fill(Color.white.opacity(0.07)).frame(height: 1)
                footerBar
            }
        }
        .frame(minWidth: 740, minHeight: 560)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $ui.showingSyncSheet) {
            syncSheet
        }
        .sheet(isPresented: $ui.showingJSONSheet) {
            SanitizedJSONPreviewSheet(jsonText: store.previewSanitizedJSON(for: ui.previewJSONDate))
        }
        .onChange(of: ui.dimension) { _ in
            ui.selectedEntityKey = nil
        }
        .onChange(of: ui.range) { _ in
            ui.hoveredDayKey = nil
            ui.hoveredHour = nil
        }
    }

    // MARK: - Scoped Aggregates

    private var dateKeysInRange: [String] {
        let cal = Calendar.autoupdatingCurrent
        let today = Date()
        return (0..<ui.range.dayCount).reversed().compactMap { offset in
            cal.date(byAdding: .day, value: -offset, to: today)
        }.map { DailyUsageAggregator.dayKey(for: $0, calendar: cal) }
    }

    private var scopedRecords: [DailyUsageRecord] {
        let allowed = Set(dateKeysInRange)
        return store.dailyRecords.filter { allowed.contains($0.date) }.sorted { $0.date > $1.date }
    }

    private var recordByDate: [String: DailyUsageRecord] {
        Dictionary(uniqueKeysWithValues: scopedRecords.map { ($0.date, $0) })
    }

    private var totalTokens: TokenCounts {
        scopedRecords.reduce(.zero) { $0 + $1.tokens.counts }
    }

    private var totalWorkSeconds: Int {
        scopedRecords.reduce(0) { $0 + $1.workDuration.totalSeconds }
    }

    private var totalHookSeconds: Int {
        scopedRecords.reduce(0) { $0 + $1.workDuration.hookConfirmedSeconds }
    }

    private var totalLocalSeconds: Int {
        scopedRecords.reduce(0) { $0 + $1.workDuration.localObservedSeconds }
    }

    private var totalTurns: Int {
        scopedRecords.reduce(0) { $0 + $1.turns.total }
    }

    private struct RankedItem: Identifiable, Equatable {
        let key: String
        let title: String
        let subtitleTag: String?
        let color: Color
        let tokens: TokenCounts
        let workSeconds: Int
        let requests: Int
        var id: String { key }
    }

    private var rankedItems: [RankedItem] {
        switch ui.dimension {
        case .model:
            struct Acc {
                let model: String
                let displayName: String
                let colorHex: String
                var attributions: Set<String>
                var counts: TokenCounts
                var requests: Int
            }
            var map: [String: Acc] = [:]
            for day in scopedRecords {
                for item in day.tokens.byModel {
                    let desc = ModelDisplayCatalog.describe(item.model)
                    if var existing = map[desc.canonicalID] {
                        existing.counts += item.counts
                        existing.requests += item.requests
                        existing.attributions.insert(item.attribution)
                        map[desc.canonicalID] = existing
                    } else {
                        map[desc.canonicalID] = Acc(
                            model: desc.canonicalID,
                            displayName: desc.displayName,
                            colorHex: desc.colorHex,
                            attributions: [item.attribution],
                            counts: item.counts,
                            requests: item.requests
                        )
                    }
                }
            }
            return map.values.map { acc in
                let tags = acc.attributions.sorted().compactMap { Self.compactAttributionTag($0) }
                let tagText = tags.count <= 1 ? (tags.first ?? "") : "\(tags.first ?? "") +\(tags.count - 1)"
                return RankedItem(
                    key: acc.model,
                    title: acc.displayName,
                    subtitleTag: tagText.isEmpty ? nil : tagText,
                    color: Color(usageHex: acc.colorHex),
                    tokens: acc.counts,
                    workSeconds: 0,
                    requests: acc.requests
                )
            }.sorted {
                $0.tokens.total == $1.tokens.total ? $0.title < $1.title : $0.tokens.total > $1.tokens.total
            }

        case .agent:
            var tokenMap: [UsageAttribution: TokenCounts] = [:]
            var reqMap: [UsageAttribution: Int] = [:]
            var secMap: [UsageAttribution: Int] = [:]
            for day in scopedRecords {
                for item in day.tokens.byModel {
                    let attr = UsageAttribution(rawValue: item.attribution) ?? .custom
                    tokenMap[attr, default: .zero] += item.counts
                    reqMap[attr, default: 0] += item.requests
                }
                for (rawAgent, sec) in day.workDuration.byAgent {
                    let attr = UsageAttribution.from(AgentKind.resolve(rawAgent))
                    secMap[attr, default: 0] += sec
                }
            }
            let keys = Set(tokenMap.keys).union(secMap.keys)
            return keys.map { attr in
                RankedItem(
                    key: attr.rawValue,
                    title: L(attr.displayName),
                    subtitleTag: nil,
                    color: Color(usageHex: attr.colorHex),
                    tokens: tokenMap[attr] ?? .zero,
                    workSeconds: secMap[attr] ?? 0,
                    requests: reqMap[attr] ?? 0
                )
            }.sorted {
                if ui.metric == .duration {
                    return $0.workSeconds == $1.workSeconds ? $0.tokens.total > $1.tokens.total : $0.workSeconds > $1.workSeconds
                }
                return $0.tokens.total == $1.tokens.total ? $0.workSeconds > $1.workSeconds : $0.tokens.total > $1.tokens.total
            }
        }
    }

    private var nonTelemetryAgentNames: [String] {
        var set: Set<String> = []
        for day in scopedRecords {
            for raw in day.tokens.agentsWithoutTokenTelemetry {
                set.insert(L(AgentKind.resolve(raw).displayName))
            }
        }
        return set.sorted()
    }

    // MARK: - 1. Top Control Bar

    private var headerBar: some View {
        HStack(spacing: 14) {
            HStack(spacing: 10) {
                LinglongtaiBrandMark(size: 30)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("AI 用量复盘")
                            .font(.system(size: 15, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                        if store.isDemoMode {
                            Text("演示数据")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(HUDColorTokens.attention)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(HUDColorTokens.attention.opacity(0.14), in: Capsule())
                        }
                    }
                    Text(headerSubtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.45))
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            segmentedControl(items: TimeRange.allCases, selection: $ui.range) { L($0.rawValue) }

            segmentedControl(items: BreakdownDimension.allCases, selection: $ui.dimension) { L($0.rawValue) }

            Button {
                ui.showingSyncSheet = true
            } label: {
                HStack(spacing: 5) {
                    if store.isSyncing {
                        ProgressView().controlSize(.mini)
                    } else {
                        Circle()
                            .fill(syncBadgeColor)
                            .frame(width: 6, height: 6)
                    }
                    Text(syncBadgeText)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(.white.opacity(0.84))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.06), in: Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.09), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("查看或配置 GitHub 私有仓库同步")

            Button {
                store.refreshNow()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(store.isScanning ? 0.35 : 0.72))
                    .frame(width: 28, height: 28)
                    .background(Color.white.opacity(0.06), in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(store.isScanning)
            .help(store.deduplicatedCount > 0
                  ? LF("重新扫描本地记录（已自动去重 %lld 条重合调用）", store.deduplicatedCount)
                  : L("重新扫描本地模型与工作时长记录"))
            .accessibilityLabel("刷新用量数据")
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
    }

    private var headerSubtitle: String {
        guard let first = dateKeysInRange.first, let last = dateKeysInRange.last else { return "" }
        return first == last ? first : "\(first) – \(last)"
    }

    private var syncBadgeColor: Color {
        if !store.syncConfig.enabled { return .white.opacity(0.32) }
        if store.syncConfig.lastError != nil { return HUDColorTokens.attention }
        if !store.syncConfig.pendingDates.isEmpty { return HUDColorTokens.info }
        return HUDColorTokens.success
    }

    private var syncBadgeText: String {
        if store.isSyncing { return L("同步中…") }
        if !store.syncConfig.enabled { return L("仅本地保存") }
        if store.syncConfig.lastError != nil { return L("同步待处理") }
        if !store.syncConfig.pendingDates.isEmpty {
            return LF("待同步 %lld 天", store.syncConfig.pendingDates.count)
        }
        return L("GitHub 已同步")
    }

    private func segmentedControl<T: Identifiable & Hashable>(
        items: [T],
        selection: Binding<T>,
        label: @escaping (T) -> String
    ) -> some View {
        HStack(spacing: 2) {
            ForEach(items) { item in
                let active = selection.wrappedValue == item
                Button {
                    selection.wrappedValue = item
                } label: {
                    Text(label(item))
                        .font(.system(size: 11, weight: active ? .semibold : .medium))
                        .foregroundStyle(active ? .white : .white.opacity(0.55))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(active ? Color.white.opacity(0.13) : Color.clear, in: Capsule())
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
                .fixedSize()
            }
        }
        .padding(3)
        .background(Color.white.opacity(0.04), in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.08), lineWidth: 1))
    }

    // MARK: - 2. Calm 3-Column KPI Strip

    private var kpiStrip: some View {
        HStack(spacing: 0) {
            kpiColumn(
                title: "AI 工作时间",
                value: TokenFormatter.durationLabel(seconds: totalWorkSeconds),
                tint: HUDColorTokens.info,
                detail: workDurationSubtitle
            )
            kpiDivider
            kpiColumn(
                title: "Token 总用量",
                value: TokenFormatter.compact(totalTokens.total),
                tint: HUDColorTokens.claude,
                detail: LF("新增 %@ · 缓存读 %@",
                           TokenFormatter.compact(totalTokens.freshTotal),
                           TokenFormatter.compact(totalTokens.cacheRead))
            )
            kpiDivider
            kpiColumn(
                title: "活跃模型与轮次",
                value: LF("%lld 个模型 · %lld 轮", uniqueModelCount, totalTurns),
                tint: HUDColorTokens.workBuddy,
                detail: topModelSubtitle
            )
        }
        .padding(.vertical, 16)
        .background(Color.white.opacity(0.032), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.075), lineWidth: 1))
    }

    private var kpiDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.07))
            .frame(width: 1, height: 48)
    }

    private func kpiColumn(title: String, value: String, tint: Color, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L(title))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.48))
            Text(value)
                .font(.system(size: 24, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(tint)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(detail)
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.46))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
    }

    private var uniqueModelCount: Int {
        Set(scopedRecords.flatMap { $0.tokens.byModel.map(\.model) }).count
    }

    private var workDurationSubtitle: String {
        if totalWorkSeconds == 0 {
            return L("暂无可确认的执行时长")
        }
        return LF("Hook %@ · 本地 %@",
                  TokenFormatter.compactDuration(seconds: totalHookSeconds),
                  TokenFormatter.compactDuration(seconds: totalLocalSeconds))
    }

    private var topModelSubtitle: String {
        let modelTotals = Dictionary(grouping: scopedRecords.flatMap(\.tokens.byModel), by: \.model)
            .mapValues { list in (name: list.first?.displayName ?? "", total: list.reduce(Int64(0)) { $0 + $1.total }) }
        guard let top = modelTotals.values.max(by: { $0.total < $1.total }),
              totalTokens.total > 0 else {
            return L("暂无模型 Token 记录")
        }
        let share = Int((Double(top.total) / Double(totalTokens.total) * 100).rounded())
        return LF("主力 %@ · 占 %lld%%", top.name, share)
    }

    // MARK: - 3. Main Visualizations (Trend + Share)

    private var chartsRow: some View {
        HStack(alignment: .top, spacing: 16) {
            trendCard
                .frame(maxWidth: .infinity)
            shareCard
                .frame(width: 344)
        }
    }

    private var trendCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L(ui.range == .today ? "今日分时段活跃" : "每日趋势"))
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                    Text(trendSubtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.46))
                        .lineLimit(1)
                }
                Spacer()
                if let filterKey = ui.selectedEntityKey,
                   let match = rankedItems.first(where: { $0.key == filterKey }) {
                    Button {
                        ui.selectedEntityKey = nil
                    } label: {
                        HStack(spacing: 4) {
                            Circle().fill(match.color).frame(width: 6, height: 6)
                            Text(match.title).lineLimit(1)
                            Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                        }
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(match.color.opacity(0.22), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                }
                segmentedControl(items: ChartMetric.allCases, selection: $ui.metric) { L($0.rawValue) }
            }

            if ui.range == .today {
                todayHourlyChart
                    .frame(height: 204)
            } else {
                multiDayStackedChart
                    .frame(height: 204)
            }
        }
        .padding(18)
        .background(Color.white.opacity(0.032), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.075), lineWidth: 1))
    }

    private var trendSubtitle: String {
        if ui.range == .today {
            if let hour = ui.hoveredHour,
               let bucket = todayRecord?.tokens.byHour.first(where: { $0.hour == hour }) {
                return LF("%02lld:00 · %@ tokens · %@ · %lld 次请求",
                          hour, TokenFormatter.compact(bucket.tokens),
                          TokenFormatter.compactDuration(seconds: bucket.workSeconds), bucket.requests)
            }
            return L("按本地小时汇总；横轴为 00–23 时")
        }
        if let dayKey = ui.hoveredDayKey, let rec = recordByDate[dayKey] {
            return LF("%@ · %@ tokens · AI 工作 %@",
                      dayKey, TokenFormatter.compact(rec.tokens.total),
                      TokenFormatter.durationLabel(seconds: rec.workDuration.totalSeconds))
        }
        return L(ui.metric == .tokens ? "柱段按占比着色；点击右侧条目可筛选单条曲线" : "并行执行只计一次；含 Hook 与本地观察时长")
    }

    private var todayRecord: DailyUsageRecord? {
        recordByDate[store.todayKey]
    }

    private var todayHourlyChart: some View {
        let hourMap = Dictionary(uniqueKeysWithValues: (todayRecord?.tokens.byHour ?? []).map { ($0.hour, $0) })
        let points: [DailyHourlyUsage] = (0..<24).map { h in
            hourMap[h] ?? DailyHourlyUsage(hour: h)
        }
        let barColor = ui.metric == .tokens ? HUDColorTokens.claude : HUDColorTokens.info

        return Chart(points) { pt in
            let yValue: Double = ui.metric == .tokens
                ? Double(pt.tokens)
                : Double(pt.workSeconds) / 60.0
            BarMark(
                x: .value("Hour", pt.hour),
                y: .value("Value", yValue)
            )
            .foregroundStyle(ui.hoveredHour == pt.hour ? barColor : barColor.opacity(0.78))
            .cornerRadius(4)
        }
        .chartXScale(domain: -0.5...23.5)
        .chartXAxis {
            AxisMarks(values: [0, 4, 8, 12, 16, 20, 23]) { value in
                AxisValueLabel {
                    if let h = value.as(Int.self) {
                        Text(String(format: "%02d", h))
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.45))
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.6))
                    .foregroundStyle(.white.opacity(0.06))
                AxisValueLabel {
                    if let num = value.as(Double.self) {
                        Text(formatYAxis(num))
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.45))
                    }
                }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geo in
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let loc):
                            let xPos = loc.x - geo[proxy.plotAreaFrame].origin.x
                            if let raw: Double = proxy.value(atX: xPos) {
                                let clamped = min(23, max(0, Int(raw.rounded())))
                                ui.hoveredHour = clamped
                            }
                        case .ended:
                            ui.hoveredHour = nil
                        }
                    }
            }
        }
    }

    private struct DailyChartSeriesPoint: Identifiable {
        let id: String
        let dateKey: String
        let shortLabel: String
        let seriesKey: String
        let seriesLabel: String
        let color: Color
        let value: Double
    }

    private var dailyChartPoints: [DailyChartSeriesPoint] {
        let topKeys = Array(rankedItems.prefix(7).map(\.key))
        let topColorMap = Dictionary(uniqueKeysWithValues: rankedItems.map { ($0.key, ($0.title, $0.color)) })
        var points: [DailyChartSeriesPoint] = []

        for key in dateKeysInRange {
            let short = Self.shortDateLabel(key)
            guard let rec = recordByDate[key] else {
                points.append(DailyChartSeriesPoint(
                    id: "\(key)::empty", dateKey: key, shortLabel: short,
                    seriesKey: "empty", seriesLabel: "", color: .clear, value: 0
                ))
                continue
            }

            if ui.metric == .duration {
                if let filterKey = ui.selectedEntityKey, ui.dimension == .agent {
                    let sec = rec.workDuration.byAgent[filterKey] ?? 0
                    let info = topColorMap[filterKey]
                    points.append(DailyChartSeriesPoint(
                        id: "\(key)::\(filterKey)", dateKey: key, shortLabel: short,
                        seriesKey: filterKey, seriesLabel: info?.0 ?? filterKey,
                        color: info?.1 ?? HUDColorTokens.info,
                        value: Double(sec) / 60.0
                    ))
                } else {
                    points.append(DailyChartSeriesPoint(
                        id: "\(key)::total-dur", dateKey: key, shortLabel: short,
                        seriesKey: "duration", seriesLabel: L("AI 工作时长"),
                        color: HUDColorTokens.info,
                        value: Double(rec.workDuration.totalSeconds) / 60.0
                    ))
                }
                continue
            }

            // Token stacked breakdown by selected dimension
            var bucketTotals: [String: Int64] = [:]
            for m in rec.tokens.byModel {
                let k = ui.dimension == .model ? ModelDisplayCatalog.describe(m.model).canonicalID : m.attribution
                if let filterKey = ui.selectedEntityKey, k != filterKey { continue }
                let groupedKey = (ui.selectedEntityKey != nil || topKeys.contains(k)) ? k : "__other__"
                bucketTotals[groupedKey, default: 0] += m.total
            }
            if bucketTotals.isEmpty {
                points.append(DailyChartSeriesPoint(
                    id: "\(key)::zero", dateKey: key, shortLabel: short,
                    seriesKey: "empty", seriesLabel: "", color: .clear, value: 0
                ))
            } else {
                let orderedKeys = topKeys.filter { bucketTotals[$0] != nil } +
                    (bucketTotals["__other__"] != nil ? ["__other__"] : []) +
                    bucketTotals.keys.filter { !topKeys.contains($0) && $0 != "__other__" }
                for sk in orderedKeys {
                    let val = bucketTotals[sk] ?? 0
                    let info = topColorMap[sk]
                    points.append(DailyChartSeriesPoint(
                        id: "\(key)::\(sk)",
                        dateKey: key,
                        shortLabel: short,
                        seriesKey: sk,
                        seriesLabel: sk == "__other__" ? L("其他") : (info?.0 ?? sk),
                        color: sk == "__other__" ? Color(red: 0.34, green: 0.37, blue: 0.44).opacity(0.65) : (info?.1 ?? HUDColorTokens.neutral),
                        value: Double(val)
                    ))
                }
            }
        }
        return points
    }

    private var multiDayStackedChart: some View {
        let points = dailyChartPoints
        let strideStep = ui.range == .month ? 5 : 1
        let visibleLabels: Set<String> = Set(dateKeysInRange.enumerated().compactMap { idx, key in
            (idx % strideStep == 0 || idx == dateKeysInRange.count - 1) ? Self.shortDateLabel(key) : nil
        })

        return Chart(points) { pt in
            BarMark(
                x: .value("Date", pt.shortLabel),
                y: .value("Value", pt.value)
            )
            .foregroundStyle(ui.hoveredDayKey == nil || ui.hoveredDayKey == pt.dateKey ? pt.color : pt.color.opacity(0.45))
            .cornerRadius(ui.range == .month ? 2.5 : 5)
        }
        .chartXAxis {
            AxisMarks(values: .automatic) { value in
                if let label = value.as(String.self), visibleLabels.contains(label) {
                    AxisValueLabel {
                        Text(label)
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.45))
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.6))
                    .foregroundStyle(.white.opacity(0.06))
                AxisValueLabel {
                    if let num = value.as(Double.self) {
                        Text(formatYAxis(num))
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.45))
                    }
                }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geo in
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let loc):
                            let xPos = loc.x - geo[proxy.plotAreaFrame].origin.x
                            if let short: String = proxy.value(atX: xPos),
                               let matched = dateKeysInRange.first(where: { Self.shortDateLabel($0) == short }) {
                                ui.hoveredDayKey = matched
                            }
                        case .ended:
                            ui.hoveredDayKey = nil
                        }
                    }
            }
        }
    }

    private func formatYAxis(_ value: Double) -> String {
        if ui.metric == .tokens {
            return TokenFormatter.compact(Int64(max(0, value)))
        }
        let mins = Int(max(0, value).rounded())
        return mins >= 60 ? "\(mins / 60)h" : "\(mins)m"
    }

    // MARK: - Right Card: Model / Agent Share

    private var shareCard: some View {
        let items = rankedItems
        let denominator: Double = {
            if ui.dimension == .agent && ui.metric == .duration {
                return Double(max(1, items.reduce(0) { $0 + $1.workSeconds }))
            }
            return Double(max(1, items.reduce(Int64(0)) { $0 + $1.tokens.total }))
        }()

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L(ui.dimension == .model ? "模型用量占比" : "Agent 用量占比"))
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                Spacer()
                Text(L("点击筛选"))
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.36))
            }

            // Horizontal stacked proportion bar (capped to Top 6 + Other so it never overflows)
            GeometryReader { proxy in
                let active = items.filter { itemValue($0) > 0 }
                let topSegments = Array(active.prefix(6))
                let restTotal = active.dropFirst(6).reduce(0.0) { $0 + itemValue($1) }
                let segments: [(id: String, color: Color, val: Double, dimmed: Bool)] = topSegments.map { item in
                    (item.key, item.color, itemValue(item), ui.selectedEntityKey != nil && ui.selectedEntityKey != item.key)
                } + (restTotal > 0 ? [("__other_bar__", Color(red: 0.38, green: 0.41, blue: 0.48), restTotal, ui.selectedEntityKey != nil)] : [])
                let gap: CGFloat = 2
                let usable = max(0, proxy.size.width - gap * CGFloat(max(0, segments.count - 1)))
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.06))
                    HStack(spacing: gap) {
                        ForEach(segments, id: \.id) { seg in
                            let ratio = seg.val / denominator
                            Capsule()
                                .fill(seg.color.opacity(seg.dimmed ? 0.25 : 0.92))
                                .frame(width: max(4, usable * CGFloat(ratio)))
                        }
                    }
                    .clipShape(Capsule())
                }
            }
            .frame(height: 8)

            if items.isEmpty {
                Text("当前时间范围暂无模型消耗数据")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.45))
                    .padding(.vertical, 24)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 8) {
                        ForEach(items) { item in
                            let val = itemValue(item)
                            let pct = denominator > 0 ? Int((val / denominator * 100).rounded()) : 0
                            let isSelected = ui.selectedEntityKey == item.key
                            Button {
                                ui.selectedEntityKey = isSelected ? nil : item.key
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Circle()
                                            .fill(item.color)
                                            .frame(width: 7, height: 7)
                                        Text(item.title)
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundStyle(.white.opacity(0.92))
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                        if let tag = item.subtitleTag {
                                            Text(L(tag))
                                                .font(.system(size: 9.5, weight: .medium))
                                                .foregroundStyle(.white.opacity(0.48))
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(Color.white.opacity(0.06), in: Capsule())
                                                .lineLimit(1)
                                                .fixedSize()
                                        }
                                        Spacer(minLength: 4)
                                        HStack(spacing: 6) {
                                            Text("\(pct)%")
                                                .font(.system(size: 11).monospacedDigit())
                                                .foregroundStyle(.white.opacity(0.48))
                                                .lineLimit(1)
                                                .fixedSize()
                                            Text(ui.dimension == .agent && ui.metric == .duration
                                                 ? TokenFormatter.compactDuration(seconds: item.workSeconds)
                                                 : TokenFormatter.compact(item.tokens.total))
                                                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                                                .foregroundStyle(.white.opacity(0.9))
                                                .lineLimit(1)
                                                .fixedSize()
                                        }
                                        .layoutPriority(2)
                                    }

                                    // Compact detail line (fresh vs cache)
                                    HStack(spacing: 6) {
                                        if !item.tokens.isEmpty {
                                            Text(LF("输入 %@ · 输出 %@ · 缓存 %@",
                                                    TokenFormatter.compact(item.tokens.input),
                                                    TokenFormatter.compact(item.tokens.output),
                                                    TokenFormatter.compact(item.tokens.cacheRead)))
                                                .font(.system(size: 10).monospacedDigit())
                                                .foregroundStyle(.white.opacity(0.42))
                                                .lineLimit(1)
                                        } else if item.workSeconds > 0 {
                                            Text(LF("工作时长 %@ · 未上报 Token", TokenFormatter.durationLabel(seconds: item.workSeconds)))
                                                .font(.system(size: 10))
                                                .foregroundStyle(.white.opacity(0.42))
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        if item.requests > 0 {
                                            Text(LF("%lld 次", item.requests))
                                                .font(.system(size: 10).monospacedDigit())
                                                .foregroundStyle(.white.opacity(0.36))
                                                .fixedSize()
                                        }
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(
                                    isSelected ? item.color.opacity(0.14) : Color.white.opacity(0.025),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .stroke(isSelected ? item.color.opacity(0.45) : Color.clear, lineWidth: 1)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.bottom, 12)
                }
                .frame(height: 184)
                .mask(
                    VStack(spacing: 0) {
                        Color.black
                        LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                            .frame(height: 16)
                    }
                )
            }

            if !nonTelemetryAgentNames.isEmpty {
                Text(LF("%@ 暂未提供逐轮 Token，已计入轮次与工作时长。", nonTelemetryAgentNames.joined(separator: "、")))
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.36))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(18)
        .background(Color.white.opacity(0.032), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.075), lineWidth: 1))
    }

    private func itemValue(_ item: RankedItem) -> Double {
        if ui.dimension == .agent && ui.metric == .duration {
            return Double(item.workSeconds)
        }
        return Double(item.tokens.total)
    }

    // MARK: - 4. Expandable Daily Records Log

    private var dailyLogSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("每日记录")
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                Text(LF("%lld 天有记录", scopedRecords.count))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.42))
                Spacer()
                Text("点按日期展开当天模型明细")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.36))
            }

            VStack(spacing: 0) {
                // Header row
                HStack(spacing: 12) {
                    Text("日期").frame(width: 96, alignment: .leading)
                    Text("AI 工作时间").frame(width: 112, alignment: .leading)
                    Text("轮次").frame(width: 56, alignment: .trailing)
                    Text("Token 总用量").frame(width: 110, alignment: .trailing)
                    Text("主力模型").frame(maxWidth: .infinity, alignment: .leading)
                    Text("留存").frame(width: 66, alignment: .trailing)
                }
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.4))
                .padding(.horizontal, 16)
                .padding(.vertical, 9)

                Rectangle().fill(Color.white.opacity(0.06)).frame(height: 1)

                ForEach(scopedRecords) { rec in
                    let isExpanded = ui.expandedDateKey == rec.date
                    VStack(spacing: 0) {
                        Button {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                ui.expandedDateKey = isExpanded ? nil : rec.date
                            }
                        } label: {
                            HStack(spacing: 12) {
                                HStack(spacing: 6) {
                                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                        .font(.system(size: 8.5, weight: .semibold))
                                        .foregroundStyle(.white.opacity(0.38))
                                    Text(rec.date)
                                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                                        .foregroundStyle(.white.opacity(0.9))
                                }
                                .frame(width: 96, alignment: .leading)

                                Text(TokenFormatter.durationLabel(seconds: rec.workDuration.totalSeconds))
                                    .font(.system(size: 12).monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.76))
                                    .frame(width: 112, alignment: .leading)

                                Text("\(rec.turns.total)")
                                    .font(.system(size: 12).monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.68))
                                    .frame(width: 56, alignment: .trailing)

                                Text(TokenFormatter.compact(rec.tokens.total))
                                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(HUDColorTokens.claude)
                                    .frame(width: 110, alignment: .trailing)

                                Text(rec.tokens.byModel.first?.displayName ?? "—")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.white.opacity(0.76))
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                syncCell(for: rec.date)
                                    .frame(width: 66, alignment: .trailing)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if isExpanded {
                            expandedDayDetail(rec)
                        }

                        if rec.date != scopedRecords.last?.date {
                            Rectangle().fill(Color.white.opacity(0.05)).frame(height: 1)
                                .padding(.horizontal, 16)
                        }
                    }
                }
            }
            .background(Color.white.opacity(0.032), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.white.opacity(0.075), lineWidth: 1))
        }
    }

    private func syncCell(for dateKey: String) -> some View {
        let synced = store.syncConfig.enabled && store.syncConfig.lastSyncedHashes[dateKey] != nil &&
            !store.syncConfig.pendingDates.contains(dateKey)
        let pending = store.syncConfig.enabled && store.syncConfig.pendingDates.contains(dateKey)
        return HStack(spacing: 4) {
            Circle()
                .fill(synced ? HUDColorTokens.success : pending ? HUDColorTokens.attention : .white.opacity(0.32))
                .frame(width: 5, height: 5)
            Text(L(synced ? "已同步" : pending ? "待同步" : "本地"))
                .font(.system(size: 10.5))
                .foregroundStyle(.white.opacity(0.5))
        }
    }

    private func expandedDayDetail(_ rec: DailyUsageRecord) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                Text(LF("有效输入输出 %@ · 缓存读 %@ · 缓存写 %@",
                        TokenFormatter.compact(rec.tokens.freshTotal),
                        TokenFormatter.compact(rec.tokens.cacheRead),
                        TokenFormatter.compact(rec.tokens.cacheWrite)))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.55))
                Spacer()
                Button("查看当天脱敏 JSON") {
                    ui.previewJSONDate = rec.date
                    ui.showingJSONSheet = true
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(HUDColorTokens.info)
            }

            if !rec.tokens.byModel.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 8)], alignment: .leading, spacing: 8) {
                    ForEach(rec.tokens.byModel) { model in
                        let desc = ModelDisplayCatalog.describe(model.model)
                        let attrName = UsageAttribution(rawValue: model.attribution)?.displayName ?? model.attribution
                        HStack(spacing: 8) {
                            Circle()
                                .fill(Color(usageHex: desc.colorHex))
                                .frame(width: 6, height: 6)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(model.displayName) · \(L(attrName))")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.86))
                                    .lineLimit(1)
                                Text(LF("总 %@（入 %@ / 出 %@ / 缓 %@）· %lld 次",
                                        TokenFormatter.compact(model.total),
                                        TokenFormatter.compact(model.input),
                                        TokenFormatter.compact(model.output),
                                        TokenFormatter.compact(model.cacheRead),
                                        model.requests))
                                    .font(.system(size: 10).monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.45))
                                    .lineLimit(1)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(Color.black.opacity(0.24))
    }

    // MARK: - Empty State & Footer

    private var emptyStateView: some View {
        VStack(spacing: 12) {
            Image(systemName: "chart.bar.xaxis")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.white.opacity(0.32))
            Text("当前时间范围还没有用量记录")
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .foregroundStyle(.white.opacity(0.76))
            Text("使用已接入的 Claude Code、Codex、Antigravity、Magpie 或豆包/Grok Bot 后，这里会自动按天汇总工作时长与各模型 Token 消耗。")
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.46))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            Button("立即扫描本机记录") { store.refreshNow() }
                .buttonStyle(.bordered)
                .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 80)
    }

    private var footerBar: some View {
        HStack(spacing: 12) {
            Button {
                store.openLocalUsageFolder()
            } label: {
                Label("打开本地记录目录", systemImage: "folder")
                    .font(.system(size: 11))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white.opacity(0.62))
            .fixedSize()

            Button {
                ui.previewJSONDate = scopedRecords.first?.date
                ui.showingJSONSheet = true
            } label: {
                Label("预览脱敏 JSON", systemImage: "doc.text.magnifyingglass")
                    .font(.system(size: 11))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white.opacity(0.62))
            .fixedSize()

            Spacer()

            if let msg = store.syncStatusMessage {
                Text(msg)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.48))
                    .lineLimit(1)
            }

            Button("GitHub 同步设置…") {
                ui.showingSyncSheet = true
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize()

            if store.syncConfig.enabled {
                Button(L(store.isSyncing ? "同步中…" : "立即同步")) {
                    store.syncToGitHubNow()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(store.isSyncing)
                .fixedSize()
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
    }

    private var syncSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("每日记录与 GitHub 私有仓库同步")
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                Spacer()
                Button("完成") { ui.showingSyncSheet = false }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
            }
            ScrollView {
                GitHubSyncSettingsView(store: store)
                    .padding(.vertical, 4)
            }
        }
        .padding(22)
        .frame(width: 540, height: 500)
        .background(Color(red: 0.075, green: 0.08, blue: 0.09))
        .preferredColorScheme(.dark)
    }

    private static func compactAttributionTag(_ raw: String) -> String? {
        guard let attr = UsageAttribution(rawValue: raw) else { return raw }
        if attr == .magpieRouter { return "Magpie" }
        return attr.displayName
    }

    private static func shortDateLabel(_ key: String) -> String {
        let parts = key.split(separator: "-")
        guard parts.count == 3 else { return key }
        return "\(parts[1])/\(parts[2])"
    }
}

private extension Color {
    init(usageHex: String) {
        let cleaned = usageHex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var value: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&value)
        self.init(
            red: Double((value >> 16) & 0xff) / 255,
            green: Double((value >> 8) & 0xff) / 255,
            blue: Double(value & 0xff) / 255
        )
    }
}
