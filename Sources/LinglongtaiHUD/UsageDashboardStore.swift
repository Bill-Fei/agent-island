import AppKit
import Combine
import Foundation
import LinglongtaiShared

/// Coordinates incremental local telemetry scans, multi-day ledger persistence,
/// and opt-in private GitHub synchronization off the main thread.
@MainActor
final class UsageDashboardStore: ObservableObject {
    static let shared = UsageDashboardStore()

    @Published private(set) var dailyRecords: [DailyUsageRecord] = []
    @Published private(set) var liveTelemetryByAttribution: [UsageAttribution: AgentLiveTelemetry] = [:]
    @Published private(set) var quotasByAttribution: [UsageAttribution: AgentQuotaSnapshot] = [:]
    @Published private(set) var diagnosisReport: UsageDiagnosisReport?
    @Published private(set) var isDiagnosing = false
    @Published private(set) var isScanning = false
    @Published private(set) var lastScannedAt: Date?
    @Published private(set) var deduplicatedCount = 0
    @Published private(set) var scannedFileCount = 0

    @Published var syncConfig: GitHubSyncConfig
    @Published private(set) var isSyncing = false
    @Published private(set) var isVerifyingRepo = false
    @Published private(set) var syncStatusMessage: String?
    @Published private(set) var ghDetectedLogin: String?
    @Published private(set) var hasStoredPAT = false
    @Published private(set) var repoVerificationMessage: String?
    @Published private(set) var repoVerificationIsError = false
    @Published private(set) var pendingPublicRepoConfirmation: String?

    private let ledgerStore: DailyUsageLedgerStore
    private let syncClient = GitHubUsageSyncClient()
    private var scanner: ModelTokenUsageScanner
    private var hookEventLedger = HookEventLedgerState()
    private var lastLocalActivityFingerprint = ""
    private var lastBuiltDayKey = ""
    private var refreshTimer: Timer?
    private var terminateObserver: NSObjectProtocol?
    private var refreshGeneration: UInt64 = 0
    private var syncGeneration: UInt64 = 0
    private var verifyGeneration: UInt64 = 0
    private var diagnosisGeneration: UInt64 = 0
    private var lastAutoSyncAttempt = Date.distantPast
    private var hasCompletedBackfill = false
    private let isQAEmpty: Bool
    private let isQADemo: Bool
    private let isSelfTest: Bool

    private init() {
        let args = ProcessInfo.processInfo.arguments
        isQAEmpty = args.contains("--qa-empty")
        isQADemo = args.contains("--qa-demo")
        isSelfTest = args.contains("--self-test")
        ledgerStore = DailyUsageLedgerStore(baseDirectory: LinglongtaiPaths.usageDirectory)
        scanner = ModelTokenUsageScanner(
            roots: .default,
            lookbackDays: 35,
            stateURL: LinglongtaiPaths.usageScannerState
        )
        syncConfig = isQAEmpty || isQADemo ? .default : GitHubSyncConfig.load(from: LinglongtaiPaths.usageSyncConfig)

        guard !isSelfTest else { return }

        if isQAEmpty {
            dailyRecords = []
            return
        }
        if isQADemo {
            dailyRecords = Self.makeDemoRecords()
            liveTelemetryByAttribution = Self.makeDemoLiveTelemetry(from: dailyRecords)
            quotasByAttribution = Self.makeDemoQuotas()
            lastScannedAt = Date()
            return
        }

        // Hydrate immediately from persisted local daily JSONs for instant startup.
        dailyRecords = ledgerStore.loadAllDailyRecords()
        liveTelemetryByAttribution = AgentLiveTelemetry.buildByAttribution(
            todayRecords: [],
            todayDailyRecord: todayRecord,
            yesterdayDailyRecord: yesterdayRecord
        )
        hasStoredPAT = GitHubKeychainStore.readToken() != nil
        detectGHLoginAsync()
        // Fast Phase 1 (recent 7 days) gives sub-second startup; Phase 2 fills 35d history gently.
        refreshNow(windowDays: 7, scheduleBackfill: true)

        refreshTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshNow(windowDays: 7) }
        }
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.scanner.persistCacheIfNeeded(force: true)
            }
        }
    }

    deinit {
        refreshTimer?.invalidate()
        if let terminateObserver { NotificationCenter.default.removeObserver(terminateObserver) }
    }

    // MARK: - Computed Today Convenience

    var todayKey: String {
        DailyUsageAggregator.dayKey(for: Date())
    }

    var yesterdayKey: String {
        let cal = Calendar.autoupdatingCurrent
        let yday = cal.date(byAdding: .day, value: -1, to: Date()) ?? Date().addingTimeInterval(-86_400)
        return DailyUsageAggregator.dayKey(for: yday, calendar: cal)
    }

    var todayRecord: DailyUsageRecord? {
        dailyRecords.first { $0.date == todayKey }
    }

    var yesterdayRecord: DailyUsageRecord? {
        dailyRecords.first { $0.date == yesterdayKey }
    }

    var todayTokens: TokenCounts {
        todayRecord?.tokens.counts ?? .zero
    }

    var todayTokenDeltaPercent: Double? {
        guard let prev = yesterdayRecord?.tokens.total, prev > 0, todayTokens.total > 0 else { return nil }
        return (Double(todayTokens.total - prev) / Double(prev)) * 100.0
    }

    func liveTelemetry(for kind: AgentKind) -> AgentLiveTelemetry {
        let attr = UsageAttribution.from(kind)
        return liveTelemetryByAttribution[attr] ?? AgentLiveTelemetry(
            attribution: attr,
            workSecondsToday: todayRecord?.workDuration.byAgent[kind.rawValue] ?? 0,
            turnsToday: todayRecord?.turns.byAgent[kind.rawValue] ?? 0
        )
    }

    func quota(for kind: AgentKind, now: Date = Date()) -> AgentQuotaSnapshot? {
        let attr = UsageAttribution.from(kind)
        guard let snap = quotasByAttribution[attr], snap.hasUsableWindow(at: now) else { return nil }
        return snap
    }

    func generateDiagnosis(records: [DailyUsageRecord], rangeLabel: String, byAgent: Bool) {
        diagnosisGeneration &+= 1
        let token = diagnosisGeneration
        isDiagnosing = true
        Task {
            let report = await OnDeviceDiagnosisService.diagnose(
                records: records,
                rangeLabel: rangeLabel,
                byAgent: byAgent
            )
            guard self.diagnosisGeneration == token else { return }
            self.diagnosisReport = report
            self.isDiagnosing = false
        }
    }

    func clearDiagnosis() {
        diagnosisGeneration &+= 1
        isDiagnosing = false
        diagnosisReport = nil
    }

    func setPreviewDiagnosisReport(_ report: UsageDiagnosisReport) {
        diagnosisReport = report
        isDiagnosing = false
    }

    struct AttributionTokenShare: Identifiable, Equatable {
        let attribution: UsageAttribution
        let total: Int64
        var id: UsageAttribution { attribution }
    }

    var todayAttributionTokens: [AttributionTokenShare] {
        guard let record = todayRecord else { return [] }
        var map: [UsageAttribution: Int64] = [:]
        for model in record.tokens.byModel {
            let attr = UsageAttribution(rawValue: model.attribution) ?? .custom
            map[attr, default: 0] += model.total
        }
        return map.compactMap { key, val in
            val > 0 ? AttributionTokenShare(attribution: key, total: val) : nil
        }.sorted { $0.total == $1.total ? $0.attribution.displayName < $1.attribution.displayName : $0.total > $1.total }
    }

    var todayWorkSeconds: Int {
        todayRecord?.workDuration.totalSeconds ?? 0
    }

    var todayHookSeconds: Int {
        todayRecord?.workDuration.hookConfirmedSeconds ?? 0
    }

    var todayLocalSeconds: Int {
        todayRecord?.workDuration.localObservedSeconds ?? 0
    }

    var todayWorkIncomplete: Bool {
        todayRecord?.workDuration.incomplete ?? false
    }

    var isDemoMode: Bool { isQADemo }

    var localDirectoryURL: URL { ledgerStore.baseDirectory }

    // MARK: - Live Polled Activity Capture

    func recordLocalPolledEvent(_ event: AgentEvent) {
        guard !isQAEmpty, !isQADemo, !isSelfTest,
              let id = event.id, let status = event.status,
              let rawAgent = event.agent, let date = event.createdAt else { return }
        if let source = event.sourceEvent,
           ["DoubaoSilent", "DoubaoAbandoned", "GrokBotSilent", "AntigravitySilent", "GeminiDesktopSilent", "GeminiDesktopAbandoned"].contains(source) {
            return
        }
        let kind = AgentKind.resolve(rawAgent)
        guard kind.isPolledLocally || (event.sourceEvent?.hasPrefix("GeminiDesktop") == true) else { return }
        let entry = LocalActivityEvent(agent: kind, taskID: id, status: status, timestamp: date)
        let store = ledgerStore
        Task.detached(priority: .utility) {
            store.appendLocalActivity(entry)
        }
    }

    // MARK: - Incremental Local Scan & Persistence

    func refreshNow(forceSyncCheck: Bool = false, windowDays: Int? = nil, scheduleBackfill: Bool = false) {
        guard !isQAEmpty, !isQADemo, !isSelfTest, !isScanning else { return }
        isScanning = true
        refreshGeneration &+= 1
        let generation = refreshGeneration
        let currentScanner = scanner
        let currentHookLedger = hookEventLedger
        let prevLocalFingerprint = lastLocalActivityFingerprint
        let prevBuiltDay = lastBuiltDayKey
        let hasExistingRecords = !dailyRecords.isEmpty
        let store = ledgerStore
        let eventsURL = LinglongtaiPaths.events
        let now = Date()
        let currentDayKey = DailyUsageAggregator.dayKey(for: now)

        Task {
            let outcome = await Task.detached(priority: .utility) {
                () -> (ModelTokenUsageScanner, HookEventLedgerState, String, String, [DailyUsageRecord]?, [String], Int, Int, [UsageAttribution: AgentLiveTelemetry]?, [UsageAttribution: AgentQuotaSnapshot]?) in
                var sc = currentScanner
                var hookLedger = currentHookLedger
                let hookChanged = hookLedger.ingest(eventsURL: eventsURL)
                let localFingerprint = Self.fileFingerprint(at: store.localActivityURL)
                let localChanged = localFingerprint != prevLocalFingerprint
                let canSkipBuild = hasExistingRecords && !hookChanged && !localChanged && currentDayKey == prevBuiltDay

                let scanResult = sc.scan(
                    now: now,
                    windowDays: windowDays,
                    skipBuildIfUnchanged: canSkipBuild,
                    persistImmediately: windowDays == nil
                )
                if scanResult.unchangedSinceLastScan {
                    return (sc, hookLedger, localFingerprint, currentDayKey, nil, [], scanResult.scannedFileCount, scanResult.deduplicatedCount, nil, nil)
                }

                let cutoff = Calendar.autoupdatingCurrent.date(byAdding: .day, value: -90, to: now)
                    ?? now.addingTimeInterval(-90 * 86_400)
                let localEvents = store.readLocalActivities(since: cutoff)
                let deviceId = store.anonymousDeviceID()

                let freshByDay = DailyUsageAggregator.buildDailyRecords(
                    tokenRecords: scanResult.records,
                    hookIntervals: hookLedger.intervals,
                    hookTurns: hookLedger.turns,
                    hookUnknownDays: hookLedger.unknownDays,
                    localSpans: scanResult.localSpans,
                    localTurnDates: scanResult.localTurnDates,
                    localActivityEvents: localEvents,
                    deviceId: deviceId,
                    now: now
                )
                let changedDates = (try? store.saveMerged(freshByDay, now: now)) ?? []
                let allRecords = store.loadAllDailyRecords()

                let cal = Calendar.autoupdatingCurrent
                let todayStart = cal.startOfDay(for: now)
                let todayRaw = scanResult.records.filter { $0.timestamp >= todayStart && $0.timestamp <= now.addingTimeInterval(300) }
                let yesterdayKey = DailyUsageAggregator.dayKey(
                    for: cal.date(byAdding: .day, value: -1, to: now) ?? now.addingTimeInterval(-86_400),
                    calendar: cal
                )
                let todayRec = allRecords.first { $0.date == currentDayKey }
                let yesterdayRec = allRecords.first { $0.date == yesterdayKey }
                let liveMap = AgentLiveTelemetry.buildByAttribution(
                    todayRecords: todayRaw,
                    todayDailyRecord: todayRec,
                    yesterdayDailyRecord: yesterdayRec,
                    calendar: cal
                )
                var quotaMap: [UsageAttribution: AgentQuotaSnapshot] = [:]
                for q in scanResult.quotas where q.hasUsableWindow(at: now) {
                    quotaMap[q.attribution] = q
                }
                return (sc, hookLedger, localFingerprint, currentDayKey, allRecords, changedDates, scanResult.scannedFileCount, scanResult.deduplicatedCount, liveMap, quotaMap)
            }.value

            guard self.refreshGeneration == generation else { return }
            self.scanner = outcome.0
            self.hookEventLedger = outcome.1
            self.lastLocalActivityFingerprint = outcome.2
            self.lastBuiltDayKey = outcome.3
            if let refreshedRecords = outcome.4 {
                self.dailyRecords = refreshedRecords
            }
            if let liveMap = outcome.8 {
                self.liveTelemetryByAttribution = liveMap
            }
            if let quotaMap = outcome.9 {
                self.quotasByAttribution = quotaMap
            }
            self.scannedFileCount = outcome.6
            self.deduplicatedCount = outcome.7
            self.lastScannedAt = Date()
            self.isScanning = false

            if windowDays == nil { self.hasCompletedBackfill = true }

            if !outcome.5.isEmpty && self.syncConfig.enabled {
                let mergedPending = Set(self.syncConfig.pendingDates).union(outcome.5).sorted()
                if mergedPending != self.syncConfig.pendingDates {
                    self.syncConfig.pendingDates = mergedPending
                    try? self.syncConfig.save(to: LinglongtaiPaths.usageSyncConfig)
                }
            }
            if forceSyncCheck || self.shouldAutoSync(now: Date()) {
                self.syncToGitHubNow()
            }
            if scheduleBackfill && !self.hasCompletedBackfill {
                self.refreshNow(windowDays: nil, scheduleBackfill: false)
            }
        }
    }

    private func shouldAutoSync(now: Date) -> Bool {
        guard syncConfig.enabled, syncConfig.autoSyncEnabled, !isSyncing,
              GitHubSyncConfig.isValidRepository(syncConfig.repository) else { return false }
        let interval = TimeInterval(syncConfig.autoSyncIntervalMinutes * 60)
        if let last = syncConfig.lastSyncedAt, now.timeIntervalSince(last) < interval {
            return false
        }
        guard now.timeIntervalSince(lastAutoSyncAttempt) >= 120 else { return false }
        return !dailyRecords.isEmpty
    }

    // MARK: - GitHub Sync Configuration & Execution

    func updateSyncConfig(_ mutate: (inout GitHubSyncConfig) -> Void) {
        mutate(&syncConfig)
        if !syncConfig.enabled {
            // Cancel any in-flight sync display immediately when switched off.
            syncGeneration &+= 1
            isSyncing = false
        }
        guard !isQAEmpty, !isQADemo else { return }
        try? syncConfig.save(to: LinglongtaiPaths.usageSyncConfig)
    }

    func savePAT(_ rawToken: String) {
        let ok = GitHubKeychainStore.saveToken(rawToken)
        hasStoredPAT = ok && GitHubKeychainStore.readToken() != nil
        if ok {
            syncStatusMessage = hasStoredPAT ? L("令牌已安全存入系统钥匙串") : L("已从钥匙串清除令牌")
        } else {
            syncStatusMessage = L("写入系统钥匙串失败")
        }
    }

    func clearPAT() {
        _ = GitHubKeychainStore.deleteToken()
        hasStoredPAT = false
        syncStatusMessage = L("已从钥匙串清除令牌")
    }

    func detectGHLoginAsync() {
        Task.detached(priority: .utility) {
            let login = GitHubCLIDetector.authenticatedLogin()
            await MainActor.run {
                self.ghDetectedLogin = login
            }
        }
    }

    func verifyRepository() {
        let repo = syncConfig.repository.trimmingCharacters(in: .whitespacesAndNewlines)
        guard GitHubSyncConfig.isValidRepository(repo) else {
            repoVerificationIsError = true
            repoVerificationMessage = L("仓库格式无效，请填写 用户名/仓库名")
            return
        }
        isVerifyingRepo = true
        repoVerificationMessage = nil
        pendingPublicRepoConfirmation = nil
        verifyGeneration &+= 1
        let gen = verifyGeneration
        let mode = syncConfig.authMode
        let client = syncClient

        Task {
            let result: Result<GitHubRepoMetadata, Error> = await Task.detached(priority: .userInitiated) {
                guard let token = client.resolveToken(for: mode), !token.isEmpty else {
                    return .failure(GitHubSyncError.missingCredentials)
                }
                do {
                    return .success(try await client.verifyRepository(repo, token: token))
                } catch {
                    return .failure(error)
                }
            }.value

            guard self.verifyGeneration == gen else { return }
            self.isVerifyingRepo = false
            switch result {
            case .success(let meta):
                self.updateSyncConfig { cfg in
                    cfg.repository = meta.fullName
                    if cfg.branch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        cfg.branch = meta.defaultBranch
                    }
                }
                if !meta.isPrivate {
                    self.pendingPublicRepoConfirmation = meta.fullName
                    self.repoVerificationIsError = true
                    self.repoVerificationMessage = LF("注意：%@ 是公开仓库；若确认使用请在下方勾选允许公开仓。", meta.fullName)
                } else if !meta.canPush {
                    self.repoVerificationIsError = true
                    self.repoVerificationMessage = L("当前凭据没有该仓库的写入权限")
                } else {
                    self.repoVerificationIsError = false
                    self.repoVerificationMessage = LF("验证通过：私有仓库 %@（分支 %@）可正常写入", meta.fullName, meta.defaultBranch)
                }
            case .failure(let error):
                self.repoVerificationIsError = true
                self.repoVerificationMessage = L(error.localizedDescription)
            }
        }
    }

    func createPrivateRepository(named rawName: String) {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            repoVerificationIsError = true
            repoVerificationMessage = L("请填写要创建的私有仓库名称")
            return
        }
        isVerifyingRepo = true
        repoVerificationMessage = nil
        verifyGeneration &+= 1
        let gen = verifyGeneration
        let mode = syncConfig.authMode
        let client = syncClient

        Task {
            let result: Result<GitHubRepoMetadata, Error> = await Task.detached(priority: .userInitiated) {
                guard let token = client.resolveToken(for: mode), !token.isEmpty else {
                    return .failure(GitHubSyncError.missingCredentials)
                }
                do {
                    return .success(try await client.createPrivateRepository(name: name, token: token))
                } catch {
                    return .failure(error)
                }
            }.value

            guard self.verifyGeneration == gen else { return }
            self.isVerifyingRepo = false
            switch result {
            case .success(let meta):
                self.pendingPublicRepoConfirmation = nil
                self.updateSyncConfig { cfg in
                    cfg.enabled = true
                    cfg.repository = meta.fullName
                    cfg.branch = meta.defaultBranch
                    cfg.allowPublicRepository = false
                }
                self.repoVerificationIsError = false
                self.repoVerificationMessage = LF("已创建私有仓库 %@ 并自动绑定", meta.fullName)
            case .failure(let error):
                self.repoVerificationIsError = true
                self.repoVerificationMessage = L(error.localizedDescription)
            }
        }
    }

    func syncToGitHubNow() {
        guard !isSyncing else { return }
        guard !isQAEmpty, !isQADemo else {
            syncStatusMessage = L("演示/空白预览模式下不会连接 GitHub")
            return
        }
        guard syncConfig.enabled else {
            syncStatusMessage = L("请先开启 GitHub 同步")
            return
        }
        isSyncing = true
        syncStatusMessage = L("正在同步脱敏统计…")
        lastAutoSyncAttempt = Date()
        syncGeneration &+= 1
        let gen = syncGeneration
        let snapshotConfig = syncConfig
        let records = Array(dailyRecords.prefix(90))
        let client = syncClient

        Task {
            let outcome: Result<(GitHubSyncConfig, GitHubSyncReport), Error> = await Task.detached(priority: .userInitiated) {
                guard let token = client.resolveToken(for: snapshotConfig.authMode), !token.isEmpty else {
                    return .failure(GitHubSyncError.missingCredentials)
                }
                do {
                    return .success(try await client.syncRecords(records, config: snapshotConfig, token: token, now: Date()))
                } catch {
                    return .failure(error)
                }
            }.value

            guard self.syncGeneration == gen else { return }
            self.isSyncing = false
            switch outcome {
            case .success(let (updated, report)):
                self.syncConfig = updated
                try? updated.save(to: LinglongtaiPaths.usageSyncConfig)
                if !report.failedDates.isEmpty {
                    self.syncStatusMessage = L(report.errorMessage ?? "部分记录同步失败，已保留本地待重试")
                } else if !report.uploadedDates.isEmpty {
                    self.syncStatusMessage = LF("已同步 %lld 天记录到私有仓库", report.uploadedDates.count)
                } else {
                    self.syncStatusMessage = L("远端已是最新，无需重复上传")
                }
            case .failure(let error):
                if case GitHubSyncError.publicRepositoryBlocked(let repo) = error {
                    self.pendingPublicRepoConfirmation = repo
                }
                self.syncConfig.lastError = error.localizedDescription
                try? self.syncConfig.save(to: LinglongtaiPaths.usageSyncConfig)
                self.syncStatusMessage = L(error.localizedDescription)
            }
        }
    }

    func previewSanitizedJSON(for dateKey: String? = nil) -> String {
        let target: DailyUsageRecord
        if let dateKey, let match = dailyRecords.first(where: { $0.date == dateKey }) {
            target = match
        } else if let latest = dailyRecords.first {
            target = latest
        } else {
            target = DailyUsageRecord(
                date: todayKey,
                timezone: Calendar.autoupdatingCurrent.timeZone.identifier,
                deviceId: isQAEmpty || isQADemo ? "mac-demo01" : ledgerStore.anonymousDeviceID()
            )
        }
        guard let data = try? DailyUsageLedgerStore.encodeSanitized(target),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    func openLocalUsageFolder() {
        try? ledgerStore.prepare()
        NSWorkspace.shared.open(ledgerStore.baseDirectory)
    }

    // MARK: - Helpers

    nonisolated private static func fileFingerprint(at url: URL) -> String {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return "" }
        return "\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec)"
    }

    private static func makeDemoRecords() -> [DailyUsageRecord] {
        let cal = Calendar.autoupdatingCurrent
        let today = Date()
        let tz = cal.timeZone.identifier
        var result: [DailyUsageRecord] = []
        let specs: [(Int, Int, Int, Int64, Int64, Int64)] = [
            // (daysAgo, hookSec, localSec, claudeTokens, gptTokens, geminiTokens)
            (0, 5400, 3100, 7_420_000, 3_680_000, 2_540_000),
            (1, 7800, 2600, 9_800_000, 4_120_000, 3_150_000),
            (2, 4200, 1900, 5_100_000, 2_890_000, 1_420_000),
            (3, 6300, 3400, 6_450_000, 5_210_000, 2_980_000),
            (4, 3100, 1400, 3_200_000, 1_650_000, 980_000),
            (5, 8400, 4100, 11_200_000, 4_850_000, 3_640_000),
            (6, 4800, 2100, 4_950_000, 2_140_000, 1_860_000)
        ]
        for (offset, hookSec, localSec, cTok, gTok, gemTok) in specs {
            guard let day = cal.date(byAdding: .day, value: -offset, to: today) else { continue }
            let key = DailyUsageAggregator.dayKey(for: day, calendar: cal)
            let models: [DailyModelTokenUsage] = [
                DailyModelTokenUsage(
                    model: "claude-opus-5-6",
                    displayName: "Claude Opus 5.6",
                    family: ModelFamily.claude.rawValue,
                    attribution: UsageAttribution.claude.rawValue,
                    input: cTok / 14,
                    output: cTok / 28,
                    cacheRead: cTok * 11 / 14,
                    cacheWrite: cTok / 14,
                    requests: max(12, Int(cTok / 120_000))
                ),
                DailyModelTokenUsage(
                    model: "gpt-6.3-astra",
                    displayName: "GPT-6.3 Astra",
                    family: ModelFamily.gpt.rawValue,
                    attribution: UsageAttribution.codex.rawValue,
                    input: gTok / 8,
                    output: gTok / 16,
                    cacheRead: gTok * 13 / 16,
                    cacheWrite: 0,
                    requests: max(8, Int(gTok / 110_000))
                ),
                DailyModelTokenUsage(
                    model: "gemini-4-neon-xhigh",
                    displayName: "Gemini 4 Neon (XHigh)",
                    family: ModelFamily.gemini.rawValue,
                    attribution: UsageAttribution.antigravity.rawValue,
                    input: gemTok / 6,
                    output: gemTok / 18,
                    cacheRead: gemTok * 7 / 9,
                    cacheWrite: 0,
                    requests: max(6, Int(gemTok / 140_000))
                ),
                DailyModelTokenUsage(
                    model: "deepseek-flash",
                    displayName: "DeepSeek Flash",
                    family: ModelFamily.deepseek.rawValue,
                    attribution: UsageAttribution.magpieRouter.rawValue,
                    input: 180_000,
                    output: 64_000,
                    cacheRead: 210_000,
                    cacheWrite: 0,
                    requests: 19
                )
            ]
            let totalIn = models.reduce(Int64(0)) { $0 + $1.input }
            let totalOut = models.reduce(Int64(0)) { $0 + $1.output }
            let totalCR = models.reduce(Int64(0)) { $0 + $1.cacheRead }
            let totalCW = models.reduce(Int64(0)) { $0 + $1.cacheWrite }
            let hourly: [DailyHourlyUsage] = [9, 10, 11, 14, 15, 16, 17, 20, 21].enumerated().map { idx, h in
                let weight = [0.09, 0.16, 0.14, 0.12, 0.18, 0.11, 0.08, 0.07, 0.05][idx]
                let dayTotal = totalIn + totalOut + totalCR + totalCW
                return DailyHourlyUsage(
                    hour: h,
                    tokens: Int64(Double(dayTotal) * weight),
                    workSeconds: Int(Double(hookSec + localSec / 2) * weight),
                    requests: max(2, Int(Double(models.reduce(0) { $0 + $1.requests }) * weight))
                )
            }
            let totalSec = max(hookSec, Int(Double(hookSec + localSec) * 0.82))
            result.append(DailyUsageRecord(
                date: key,
                timezone: tz,
                deviceId: "mac-demo01",
                updatedAt: day,
                workDuration: DailyWorkDurationSummary(
                    totalSeconds: totalSec,
                    hookConfirmedSeconds: hookSec,
                    localObservedSeconds: localSec,
                    incomplete: false,
                    byAgent: [
                        AgentKind.claude.rawValue: hookSec * 6 / 10,
                        AgentKind.codex.rawValue: hookSec * 4 / 10,
                        AgentKind.antigravity.rawValue: localSec * 7 / 10,
                        AgentKind.doubao.rawValue: localSec * 3 / 10
                    ]
                ),
                turns: DailyTurnSummary(
                    total: 38 - offset * 2,
                    byAgent: [
                        AgentKind.claude.rawValue: 15,
                        AgentKind.codex.rawValue: 10,
                        AgentKind.antigravity.rawValue: 9,
                        AgentKind.doubao.rawValue: 4
                    ]
                ),
                tokens: DailyTokenSummary(
                    input: totalIn,
                    output: totalOut,
                    cacheRead: totalCR,
                    cacheWrite: totalCW,
                    byModel: models,
                    byHour: hourly,
                    agentsWithoutTokenTelemetry: [AgentKind.doubao.rawValue, AgentKind.grokBot.rawValue]
                )
            ))
        }
        return result
    }

    private static func makeDemoLiveTelemetry(from records: [DailyUsageRecord]) -> [UsageAttribution: AgentLiveTelemetry] {
        let today = records.first
        let yesterday = records.count > 1 ? records[1] : nil
        var base = AgentLiveTelemetry.buildByAttribution(
            todayRecords: [],
            todayDailyRecord: today,
            yesterdayDailyRecord: yesterday
        )
        // Enrich demo preview with realistic hourly breakdowns, thinking share, and speed.
        let agyHours: [AgentLiveTelemetry.HourlyPoint] = [
            .init(hour: 8, cacheTokens: 320_000, freshTokens: 90_000, requests: 6, cacheHitRate: 0.78, workSeconds: 320),
            .init(hour: 9, cacheTokens: 780_000, freshTokens: 130_000, requests: 12, cacheHitRate: 0.86, workSeconds: 540),
            .init(hour: 10, cacheTokens: 1_120_000, freshTokens: 100_000, requests: 18, cacheHitRate: 0.92, workSeconds: 680)
        ]
        base[.antigravity] = AgentLiveTelemetry(
            attribution: .antigravity,
            todayCounts: TokenCounts(input: 210_000, output: 110_000, cacheRead: 2_220_000, cacheWrite: 0),
            yesterdayTotal: 1_920_000,
            cacheHitRate: 0.914,
            yesterdayCacheHitRate: 0.805,
            reasoningOutput: 52_000,
            tokensPerSecond: 148,
            avgTTFTSeconds: 18.4,
            requestsToday: 36,
            workSecondsToday: 2170,
            turnsToday: 9,
            hourly: agyHours,
            tokensByConversationID: ["demo-agy-1": 965_000]
        )
        let claudeHours: [AgentLiveTelemetry.HourlyPoint] = [
            .init(hour: 9, cacheTokens: 1_950_000, freshTokens: 480_000, requests: 16, cacheHitRate: 0.80, workSeconds: 900),
            .init(hour: 10, cacheTokens: 2_820_000, freshTokens: 610_000, requests: 24, cacheHitRate: 0.82, workSeconds: 1260),
            .init(hour: 11, cacheTokens: 1_240_000, freshTokens: 320_000, requests: 11, cacheHitRate: 0.79, workSeconds: 780)
        ]
        base[.claude] = AgentLiveTelemetry(
            attribution: .claude,
            todayCounts: TokenCounts(input: 530_000, output: 265_000, cacheRead: 6_010_000, cacheWrite: 615_000),
            yesterdayTotal: 8_420_000,
            cacheHitRate: 0.84,
            yesterdayCacheHitRate: 0.79,
            reasoningOutput: 68_000,
            tokensPerSecond: 96,
            avgTTFTSeconds: 2.3,
            requestsToday: 51,
            workSecondsToday: 3240,
            turnsToday: 15,
            hourly: claudeHours
        )
        let codexHours: [AgentLiveTelemetry.HourlyPoint] = [
            .init(hour: 9, cacheTokens: 1_180_000, freshTokens: 290_000, requests: 12, cacheHitRate: 0.80, workSeconds: 720),
            .init(hour: 10, cacheTokens: 1_840_000, freshTokens: 370_000, requests: 19, cacheHitRate: 0.83, workSeconds: 1080)
        ]
        base[.codex] = AgentLiveTelemetry(
            attribution: .codex,
            todayCounts: TokenCounts(input: 460_000, output: 230_000, cacheRead: 2_990_000, cacheWrite: 0),
            yesterdayTotal: 3_120_000,
            cacheHitRate: 0.866,
            yesterdayCacheHitRate: 0.81,
            reasoningOutput: 84_000,
            tokensPerSecond: 132,
            avgTTFTSeconds: 4.1,
            requestsToday: 31,
            workSecondsToday: 2160,
            turnsToday: 10,
            hourly: codexHours
        )
        return base
    }

    private static func makeDemoQuotas() -> [UsageAttribution: AgentQuotaSnapshot] {
        let now = Date()
        return [
            .antigravity: AgentQuotaSnapshot(
                attribution: .antigravity,
                primary: AgentQuotaWindow(label: "5h", windowMinutes: 300, remainingPercent: 85, resetsAt: now.addingTimeInterval(4 * 3600 + 14 * 60)),
                secondary: AgentQuotaWindow(label: "7 天", windowMinutes: 10080, remainingPercent: 96, resetsAt: now.addingTimeInterval(3 * 86400)),
                observedAt: now
            ),
            .codex: AgentQuotaSnapshot(
                attribution: .codex,
                primary: AgentQuotaWindow(label: "5h", windowMinutes: 300, remainingPercent: 92, resetsAt: now.addingTimeInterval(3 * 3600 + 40 * 60)),
                secondary: AgentQuotaWindow(label: "7 天", windowMinutes: 10080, remainingPercent: 88, resetsAt: now.addingTimeInterval(4 * 86400)),
                observedAt: now
            )
        ]
    }
}
