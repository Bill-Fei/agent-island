import LinglongtaiShared
import SwiftUI

private final class TodayUsageBarState: ObservableObject {
    @Published var mode: TodayUsageBar.DisplayMode

    init(mode: TodayUsageBar.DisplayMode) {
        self.mode = mode
    }
}

/// Retained real activity today on the Hover Expanded Island.
/// Supports instant inline switching between `Token` consumption and `轮次` (turns)
/// while keeping the exact 2-row height and unified Island Agent color language.
struct TodayUsageBar: View {
    enum DisplayMode: String, CaseIterable, Identifiable {
        case tokens = "Token"
        case turns = "轮次"
        var id: String { rawValue }
    }

    let usage: [AgentUsageCount]
    var showsDuration = true
    var onOpenDashboard: (() -> Void)? = nil

    @ObservedObject private var usageStore = UsageDashboardStore.shared
    @StateObject private var ui: TodayUsageBarState

    init(
        usage: [AgentUsageCount],
        showsDuration: Bool = true,
        initialMode: DisplayMode = .tokens,
        onOpenDashboard: (() -> Void)? = nil
    ) {
        self.usage = usage
        self.showsDuration = showsDuration
        self.onOpenDashboard = onOpenDashboard
        _ui = StateObject(wrappedValue: TodayUsageBarState(mode: initialMode))
    }

    private var totalTurns: Int { usage.reduce(0) { $0 + $1.count } }
    private var attributionTokens: [UsageDashboardStore.AttributionTokenShare] { usageStore.todayAttributionTokens }
    private var totalTokens: Int64 { usageStore.todayTokens.total }

    private var effectiveMode: DisplayMode {
        if ui.mode == .tokens && totalTokens == 0 && totalTurns > 0 {
            return .turns
        }
        return ui.mode
    }

    private struct Segment: Identifiable {
        let id: String
        let label: String
        let valueText: String
        let weight: Double
        let color: Color
    }

    private var activeSegments: [Segment] {
        switch effectiveMode {
        case .tokens:
            return attributionTokens.map { item in
                Segment(
                    id: item.attribution.rawValue,
                    label: item.attribution == .magpieRouter ? "Magpie" : L(item.attribution.displayName),
                    valueText: TokenFormatter.compact(item.total),
                    weight: Double(item.total),
                    color: Self.color(for: item.attribution)
                )
            }
        case .turns:
            return usage.filter { $0.count > 0 }.map { item in
                Segment(
                    id: item.kind.rawValue,
                    label: L(item.kind.displayName),
                    valueText: "\(item.count)",
                    weight: Double(item.count),
                    color: HUDColorTokens.agent(item.kind)
                )
            }
        }
    }

    var body: some View {
        let segments = activeSegments
        let totalWeight = segments.reduce(0.0) { $0 + $1.weight }

        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    if showsDuration {
                        inlineModeSwitch
                    }
                    if effectiveMode == .tokens {
                        Text(LF("今日 %@ tokens", TokenFormatter.compact(totalTokens)))
                            .foregroundStyle(.white.opacity(0.92))
                            .monospacedDigit()
                    } else {
                        Text("今日活跃")
                            .foregroundStyle(.white.opacity(0.66))
                        Text("· \(totalTurns) 轮")
                            .foregroundStyle(.white.opacity(0.9))
                            .monospacedDigit()
                    }
                }
                .font(HUDTypography.captionEmphasis)
                .fixedSize()

                SegmentedColorBar(segments: segments.map { ($0.id, $0.color, $0.weight) }, total: totalWeight)
                    .frame(height: 8)
            }

            HStack(spacing: 12) {
                if segments.isEmpty {
                    Text(L(effectiveMode == .tokens ? "今天还没有 Token 消耗记录" : "今天还没有真实轮次记录"))
                        .font(HUDTypography.caption)
                        .foregroundStyle(.white.opacity(0.42))
                        .lineLimit(1)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 13) {
                            ForEach(segments) { seg in
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(seg.color)
                                        .frame(width: 5.5, height: 5.5)
                                    Text(seg.label)
                                        .font(HUDTypography.caption)
                                    Text(seg.valueText)
                                        .font(HUDTypography.captionEmphasis)
                                        .monospacedDigit()
                                        .foregroundStyle(.white.opacity(0.84))
                                }
                                .foregroundStyle(.white.opacity(0.6))
                                .fixedSize()
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                Spacer(minLength: 4)

                if showsDuration {
                    HStack(spacing: 8) {
                        AIWorkDurationRow()
                        if let onOpenDashboard {
                            Button(action: onOpenDashboard) {
                                HStack(spacing: 3) {
                                    Text("复盘")
                                    Image(systemName: "arrow.up.forward")
                                        .font(.system(size: 8, weight: .bold))
                                }
                                .font(HUDTypography.captionEmphasis)
                                .foregroundStyle(HUDColorTokens.info)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(HUDColorTokens.info.opacity(0.14), in: Capsule())
                                .lineLimit(1)
                                .fixedSize()
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .help("打开 AI 用量复盘窗口，查看每日工作时长与各模型 Token 趋势")
                            .accessibilityLabel("打开 AI 用量复盘窗口")
                        }
                    }
                    .fixedSize()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .help(effectiveMode == .tokens
              ? LF("今日各来源 Token 消耗占比（有效输入输出 %@ · 缓存读取 %@）；可切换查看活跃轮次。",
                   TokenFormatter.compact(usageStore.todayTokens.freshTotal),
                   TokenFormatter.compact(usageStore.todayTokens.cacheRead))
              : L("统计保留记录中今日有活动的轮次；色段表示各 Agent 占比，不是任务完成进度。"))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilitySummary)
    }

    private var inlineModeSwitch: some View {
        HStack(spacing: 2) {
            ForEach(DisplayMode.allCases) { mode in
                let selected = effectiveMode == mode
                Button {
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.84)) {
                        ui.mode = mode
                    }
                } label: {
                    Text(L(mode.rawValue))
                        .font(.system(size: 11, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? Color.white : Color.white.opacity(0.58))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3.5)
                        .background {
                            if selected {
                                Capsule()
                                    .fill(Color.white.opacity(0.22))
                                    .overlay(
                                        Capsule().strokeBorder(Color.white.opacity(0.26), lineWidth: 0.8)
                                    )
                                    .shadow(color: .black.opacity(0.32), radius: 2, y: 1)
                            }
                        }
                        .contentShape(Capsule())
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
                .fixedSize()
            }
        }
        .padding(2.5)
        .background(Color.white.opacity(0.08), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.13), lineWidth: 0.8))
    }

    private var accessibilitySummary: String {
        if effectiveMode == .tokens {
            if totalTokens == 0 { return L("今日暂无 Token 消耗记录") }
            return LF("今日总消耗 %@ tokens", TokenFormatter.compact(totalTokens))
        }
        if usage.isEmpty { return L("今日没有真实轮次记录") }
        let details = usage.map { LF("%@ %lld 轮", L($0.kind.displayName), $0.count) }.joined(separator: L("，"))
        return LF("今日活跃轮次共 %lld 轮，%@，非模型调用次数", totalTurns, details)
    }

    private static func color(for attr: UsageAttribution) -> Color {
        if let kind = attr.agentKind { return HUDColorTokens.agent(kind) }
        if attr == .magpieRouter { return Color(red: 0.91, green: 0.69, blue: 0.50) }
        return HUDColorTokens.custom
    }
}

private struct SegmentedColorBar: View {
    let segments: [(id: String, color: Color, weight: Double)]
    let total: Double

    var body: some View {
        GeometryReader { proxy in
            let items = segments.filter { $0.weight > 0 }
            let gap: CGFloat = 2
            let usableWidth = max(0, proxy.size.width - gap * CGFloat(max(0, items.count - 1)))
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.06))
                HStack(spacing: gap) {
                    ForEach(items, id: \.id) { item in
                        Capsule()
                            .fill(LinearGradient(
                                colors: [item.color.opacity(0.78), item.color],
                                startPoint: .top, endPoint: .bottom
                            ))
                            .frame(width: max(4, usableWidth * CGFloat(item.weight / max(total, 1))))
                    }
                }
                .clipShape(Capsule())
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .leading)
        }
    }
}
