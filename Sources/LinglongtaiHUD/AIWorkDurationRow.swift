import Combine
import LinglongtaiShared
import SwiftUI

private final class DurationExplanationState: ObservableObject {
    @Published var explains = false
}

struct AIWorkDurationRow: View {
    @ObservedObject private var duration = AIWorkDurationStore.shared
    @ObservedObject private var usageStore = UsageDashboardStore.shared
    @StateObject private var explanation = DurationExplanationState()

    private var effectiveSeconds: Int {
        max(Int(duration.summary.seconds.rounded()), usageStore.todayWorkSeconds)
    }

    private var displayLabel: String {
        if duration.summary.loading && usageStore.todayWorkSeconds == 0 {
            return duration.summary.label
        }
        return TokenFormatter.durationLabel(seconds: effectiveSeconds)
    }

    private var isIncomplete: Bool {
        duration.summary.incomplete || usageStore.todayWorkIncomplete
    }

    var body: some View {
        Button { explanation.explains.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: "clock")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.white.opacity(0.42))
                Text("AI 工作 · \(displayLabel)")
                    .foregroundStyle(.white.opacity(0.68))
                    .monospacedDigit()
                Image(systemName: "info.circle")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white.opacity(0.35))
            }
            .font(HUDTypography.caption)
            .lineLimit(1)
            .fixedSize()
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L(isIncomplete ? "AI 工作统计不完整，点击查看说明" : "点击查看 AI 工作时间统计说明"))
        .accessibilityLabel(LF(isIncomplete ? "今日 AI 工作 %@，统计不完整，查看统计说明" : "今日 AI 工作 %@，查看统计说明", displayLabel))
        .popover(isPresented: $explanation.explains) {
            VStack(alignment: .leading, spacing: 8) {
                Text("只计可确认的 AI 工作时间").font(.headline)
                Text("综合已接入 Claude Code、Codex、WorkBuddy 的真实执行回调（Hook 确认）以及 Antigravity、豆包、Grok Bot 的本地状态观察，按今天本地日期取并集汇总。")
                if usageStore.todayWorkSeconds > 0 {
                    Text(LF("今日拆解：Hook 确认 %@ · 本地观察 %@（并行任务只计一次）",
                            TokenFormatter.durationLabel(seconds: usageStore.todayHookSeconds),
                            TokenFormatter.durationLabel(seconds: usageStore.todayLocalSeconds)))
                        .foregroundStyle(.secondary)
                }
                Text("只累计真实事件之间可确认的区间；等待审批、尚未闭合的尾段及超过 30 分钟无回调的区间不推算。不是你注视屏幕或前台使用 AI 的时间。")
                Text("每日记录默认只保存在本机；仅在你主动开启 GitHub 同步后才上传脱敏后的纯统计数字。")
            }.font(.callout).frame(width: 326).padding(18)
        }
    }
}
