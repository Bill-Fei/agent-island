import AppKit
import LinglongtaiShared
import SwiftUI

/// Renders real macOS SwiftUI views (including Swift Charts, full Hover Expanded
/// Island, and dark Aqua surfaces) to high-DPI PNG snapshots in an isolated
/// directory for visual QA, then exits cleanly without affecting production.
@MainActor
enum QASnapshotRenderer {
    static func captureAll(to directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = UsageDashboardStore.shared

        let deadline = Date().addingTimeInterval(15)
        Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { timer in
            Task { @MainActor in
                let ready = !store.isScanning && (store.lastScannedAt != nil || store.isDemoMode || store.dailyRecords.isEmpty)
                guard ready || Date() >= deadline else { return }
                timer.invalidate()
                renderSnapshots(store: store, to: directory)
                NSApp.terminate(nil)
            }
        }
    }

    private static func renderSnapshots(store: UsageDashboardStore, to directory: URL) {
        // 1. Default 7-day Usage Dashboard by Model with explicit color-dot legend (900 x 720)
        render(
            UsageDashboardView(store: store, initialRange: .week, initialDimension: .model, initialMetric: .tokens),
            size: CGSize(width: 900, height: 720),
            to: directory.appendingPathComponent("01-dashboard-7d-model.png")
        )
        // 2. Today 24h hourly stacked breakdown view with real per-model colors (900 x 720)
        render(
            UsageDashboardView(store: store, initialRange: .today, initialDimension: .model, initialMetric: .tokens),
            size: CGSize(width: 900, height: 720),
            to: directory.appendingPathComponent("02-dashboard-today-hourly.png")
        )
        // 3. By Agent + AI Work Duration trend (900 x 720)
        render(
            UsageDashboardView(store: store, initialRange: .week, initialDimension: .agent, initialMetric: .duration),
            size: CGSize(width: 900, height: 720),
            to: directory.appendingPathComponent("03-dashboard-agent-duration.png")
        )
        // 4. Minimum narrow window check (780 x 580)
        render(
            UsageDashboardView(store: store, initialRange: .week, initialDimension: .model, initialMetric: .tokens),
            size: CGSize(width: 780, height: 580),
            to: directory.appendingPathComponent("04-dashboard-narrow.png")
        )
        // 5. FULL Hover Expanded Island Panel (696 x 400 inside notch shell) showing Token mode ON the island!
        let sampleTaskStore = TaskStore.shared
        if sampleTaskStore.tasks.isEmpty {
            let now = Date()
            let t1 = AgentTask(
                agent: AgentKind.antigravity.displayName,
                title: "Agent 灵动岛项目 AI 转型优化",
                status: .running,
                detail: "正在编辑文件",
                model: "gemini-4-neon-xhigh",
                updatedAt: now,
                colorHex: AgentKind.antigravity.colorHex,
                source: .liveEvent,
                sourceEvent: "AntigravityTurn",
                sessionID: "demo-agy-1"
            )
            let t2 = AgentTask(
                agent: AgentKind.claude.displayName,
                title: "梳理接口去重与每日账本",
                status: .completed,
                detail: "本轮响应已结束",
                model: "claude-opus-5-6",
                updatedAt: now.addingTimeInterval(-180),
                colorHex: AgentKind.claude.colorHex,
                source: .liveEvent,
                sourceEvent: "Stop"
            )
            sampleTaskStore.tasks = [t1, t2]
            sampleTaskStore.selectedTaskID = t1.id
        }
        render(
            ZStack(alignment: .top) {
                Color(red: 0.14, green: 0.16, blue: 0.21)
                HUDExpandedContent(store: sampleTaskStore, initialUsageBarMode: .tokens)
                    .frame(width: IslandLayout.heavyContentSize.width, height: IslandLayout.heavyContentSize.height)
                    .padding(.top, 16)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 14)
                    .background(Color.black, in: NotchSurfaceShape(shoulder: 20, bottomRadius: 26))
                    .frame(width: 736, height: 430)
            }
            .frame(width: 760, height: 454)
            .preferredColorScheme(.dark),
            size: CGSize(width: 760, height: 454),
            to: directory.appendingPathComponent("06-hover-island-full.png")
        )
        // 6. GitHub Private Repo Sync settings sheet (enabled preview, 560 x 560)
        let originalEnabled = store.syncConfig.enabled
        store.syncConfig.enabled = true
        if store.syncConfig.repository.isEmpty {
            store.syncConfig.repository = "Bill-Fei/agent-island-usage"
        }
        render(
            VStack(alignment: .leading, spacing: 14) {
                Text("每日记录与 GitHub 私有仓库同步")
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                GitHubSyncSettingsView(store: store)
            }
            .padding(22)
            .frame(width: 560, height: 560, alignment: .topLeading)
            .background(Color(red: 0.08, green: 0.085, blue: 0.095))
            .preferredColorScheme(.dark),
            size: CGSize(width: 560, height: 560),
            to: directory.appendingPathComponent("05-github-sync-settings.png")
        )
        store.syncConfig.enabled = originalEnabled
        // 7. Sanitized JSON Preview sheet (560 x 460)
        render(
            SanitizedJSONPreviewSheet(jsonText: store.previewSanitizedJSON()),
            size: CGSize(width: 560, height: 460),
            to: directory.appendingPathComponent("07-sanitized-json-preview.png")
        )
        // 8. Usage Dashboard WITH On-Device AI Diagnosis panel open (900 x 780)
        let diagSummary = LocalUsageDiagnosticsEngine.buildSummary(
            records: Array(store.dailyRecords.prefix(7)),
            rangeLabel: "近 7 天",
            byAgent: false
        )
        let demoReport = UsageDiagnosisReport(
            engine: .appleFoundationModels,
            rangeLabel: "近 7 天",
            insights: LocalUsageDiagnosticsEngine.generateDeterministicInsights(from: diagSummary)
        )
        store.setPreviewDiagnosisReport(demoReport)
        render(
            UsageDashboardView(store: store, initialRange: .week, initialDimension: .model, initialMetric: .tokens),
            size: CGSize(width: 900, height: 780),
            to: directory.appendingPathComponent("08-dashboard-ai-diagnosis.png")
        )
        store.clearDiagnosis()
    }

    private static func render<V: View>(_ view: V, size: CGSize, to url: URL) {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(red: 0.055, green: 0.058, blue: 0.066, alpha: 1)
        let hosting = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        window.contentView = hosting
        window.layoutIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))

        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: url, options: .atomic)
        }
        window.orderOut(nil)
    }
}
