import AppKit
import LinglongtaiShared
import SwiftUI

/// Renders real macOS SwiftUI views (including Swift Charts and dark Aqua
/// surfaces) to high-DPI PNG snapshots in an isolated directory for visual QA,
/// then exits cleanly without affecting any running production instance.
@MainActor
enum QASnapshotRenderer {
    static func captureAll(to directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = UsageDashboardStore.shared

        // Wait briefly for Phase 1 real-machine scan (<= 7d) to finish before snapshotting.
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
        // 1. Default 7-day Usage Dashboard by Model (900 x 700)
        render(
            UsageDashboardView(store: store, initialRange: .week, initialDimension: .model, initialMetric: .tokens),
            size: CGSize(width: 900, height: 700),
            to: directory.appendingPathComponent("01-dashboard-7d-model.png")
        )
        // 2. Today 24h hourly breakdown view (900 x 700)
        render(
            UsageDashboardView(store: store, initialRange: .today, initialDimension: .model, initialMetric: .tokens),
            size: CGSize(width: 900, height: 700),
            to: directory.appendingPathComponent("02-dashboard-today-hourly.png")
        )
        // 3. By Agent + AI Work Duration trend (900 x 700)
        render(
            UsageDashboardView(store: store, initialRange: .week, initialDimension: .agent, initialMetric: .duration),
            size: CGSize(width: 900, height: 700),
            to: directory.appendingPathComponent("03-dashboard-agent-duration.png")
        )
        // 4. Minimum narrow window check (740 x 560)
        render(
            UsageDashboardView(store: store, initialRange: .week, initialDimension: .model, initialMetric: .tokens),
            size: CGSize(width: 740, height: 560),
            to: directory.appendingPathComponent("04-dashboard-narrow.png")
        )
        // 5. GitHub Private Repo Sync settings sheet (enabled preview, 560 x 560)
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
        // 6. Upgraded TodayUsageBar inside the 696pt Hover Expanded Panel width
        let sampleUsage = [
            AgentUsageCount(kind: .claude, count: 16),
            AgentUsageCount(kind: .codex, count: 11),
            AgentUsageCount(kind: .antigravity, count: 8),
            AgentUsageCount(kind: .doubao, count: 3)
        ]
        render(
            VStack(spacing: 0) {
                TodayUsageBar(usage: sampleUsage, showsDuration: true, onOpenDashboard: {})
            }
            .frame(width: IslandLayout.heavyContentSize.width)
            .background(Color.black)
            .preferredColorScheme(.dark),
            size: CGSize(width: IslandLayout.heavyContentSize.width, height: 66),
            to: directory.appendingPathComponent("06-hover-usage-bar.png")
        )
        // 7. Sanitized JSON Preview sheet (560 x 460)
        render(
            SanitizedJSONPreviewSheet(jsonText: store.previewSanitizedJSON()),
            size: CGSize(width: 560, height: 460),
            to: directory.appendingPathComponent("07-sanitized-json-preview.png")
        )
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
