import LinglongtaiShared
import SwiftUI

private final class GitHubSyncFormState: ObservableObject {
    @Published var patDraft = ""
    @Published var newRepoName = "agent-island-usage"
    @Published var showingJSONPreview = false
    @Published var showingCreateRepo = false
}

/// Reusable GitHub private-repository sync panel used in both Settings and the
/// AI Usage Dashboard sheet. Default OFF; preserves the "no background network
/// by default" promise.
struct GitHubSyncSettingsView: View {
    @ObservedObject var store: UsageDashboardStore
    @StateObject private var ui = GitHubSyncFormState()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle(isOn: Binding(
                get: { store.syncConfig.enabled },
                set: { enabled in store.updateSyncConfig { $0.enabled = enabled } }
            )) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("同步每日统计到 GitHub 私有仓库")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                    Text("默认关闭，不主动联网。开启后仅上传脱敏后的每日聚合数字（时长、轮次、各模型 Token），不含任何对话内容、标题或路径。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if store.syncConfig.enabled {
                Divider()

                // Authentication method
                VStack(alignment: .leading, spacing: 8) {
                    Text("授权方式")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Picker("", selection: Binding(
                        get: { store.syncConfig.authMode },
                        set: { mode in store.updateSyncConfig { $0.authMode = mode } }
                    )) {
                        ForEach(GitHubAuthMode.allCases, id: \.self) { mode in
                            Text(L(mode.displayName)).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    if store.syncConfig.authMode == .ghCLI {
                        HStack(spacing: 8) {
                            Circle()
                                .fill(store.ghDetectedLogin != nil ? HUDColorTokens.success : HUDColorTokens.attention)
                                .frame(width: 7, height: 7)
                            if let login = store.ghDetectedLogin {
                                Text(LF("已检测到本机 gh 登录账号：%@", login))
                                    .font(.system(size: 11))
                                    .foregroundStyle(.white.opacity(0.78))
                            } else {
                                Text("未检测到已登录的 gh CLI，请在终端运行 gh auth login 或切换为令牌方式。")
                                    .font(.system(size: 11))
                                    .foregroundStyle(HUDColorTokens.attention)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                            Button("重新检测") { store.detectGHLoginAsync() }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .fixedSize()
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                SecureField("粘贴 Fine-grained PAT（仅需单仓库 Contents 读写权限）", text: $ui.patDraft)
                                    .textFieldStyle(.roundedBorder)
                                Button("存入钥匙串") {
                                    store.savePAT(ui.patDraft)
                                    ui.patDraft = ""
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(ui.patDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                .fixedSize()
                            }
                            HStack(spacing: 8) {
                                Text(L(store.hasStoredPAT ? "状态：令牌已保存在系统钥匙串（不落明文文件）" : "状态：尚未配置令牌"))
                                    .font(.system(size: 11))
                                    .foregroundStyle(store.hasStoredPAT ? HUDColorTokens.success : .secondary)
                                Spacer()
                                if store.hasStoredPAT {
                                    Button("清除令牌") { store.clearPAT() }
                                        .buttonStyle(.plain)
                                        .font(.system(size: 11))
                                        .foregroundStyle(HUDColorTokens.danger)
                                        .fixedSize()
                                }
                            }
                        }
                    }
                }

                Divider()

                // Target repository
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("目标仓库（owner/repo）")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                            TextField(
                                store.ghDetectedLogin.map { "\($0)/agent-island-usage" } ?? "用户名/agent-island-usage",
                                text: Binding(
                                    get: { store.syncConfig.repository },
                                    set: { val in store.updateSyncConfig { $0.repository = val } }
                                )
                            )
                            .textFieldStyle(.roundedBorder)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text("分支")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                            TextField(
                                "main",
                                text: Binding(
                                    get: { store.syncConfig.branch },
                                    set: { val in store.updateSyncConfig { $0.branch = val } }
                                )
                            )
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 96)
                        }
                    }

                    HStack(spacing: 8) {
                        Button {
                            store.verifyRepository()
                        } label: {
                            HStack(spacing: 5) {
                                if store.isVerifyingRepo {
                                    ProgressView().controlSize(.small)
                                }
                                Text("检测仓库权限")
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(store.isVerifyingRepo || store.syncConfig.repository.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .fixedSize()

                        Button("一键创建私有仓…") { ui.showingCreateRepo.toggle() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(store.isVerifyingRepo)
                            .fixedSize()

                        Spacer()
                    }

                    if ui.showingCreateRepo {
                        HStack(spacing: 8) {
                            TextField("新私有仓库名", text: $ui.newRepoName)
                                .textFieldStyle(.roundedBorder)
                            Button("创建私有仓") {
                                store.createPrivateRepository(named: ui.newRepoName)
                                ui.showingCreateRepo = false
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(store.isVerifyingRepo || ui.newRepoName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .fixedSize()
                        }
                        .padding(10)
                        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }

                    if let msg = store.repoVerificationMessage {
                        Text(msg)
                            .font(.system(size: 11))
                            .foregroundStyle(store.repoVerificationIsError ? HUDColorTokens.attention : HUDColorTokens.success)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let publicRepo = store.pendingPublicRepoConfirmation {
                        Toggle(isOn: Binding(
                            get: { store.syncConfig.allowPublicRepository },
                            set: { allow in store.updateSyncConfig { $0.allowPublicRepository = allow } }
                        )) {
                            Text(LF("我已知晓 %@ 是公开仓库，仍允许上传脱敏数字统计", publicRepo))
                                .font(.system(size: 11))
                                .foregroundStyle(HUDColorTokens.attention)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                Divider()

                // Schedule + Actions
                Toggle(isOn: Binding(
                    get: { store.syncConfig.autoSyncEnabled },
                    set: { auto in store.updateSyncConfig { $0.autoSyncEnabled = auto } }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("自动增量同步")
                            .font(.system(size: 12, weight: .semibold))
                        Text("每小时与跨日自动推送发生变化的记录；离线时保留本地队列，联网后自动补传。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                HStack(spacing: 10) {
                    Button {
                        ui.showingJSONPreview = true
                    } label: {
                        Label("预览上传 JSON", systemImage: "doc.text.magnifyingglass")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()

                    Button {
                        store.syncToGitHubNow()
                    } label: {
                        HStack(spacing: 5) {
                            if store.isSyncing {
                                ProgressView().controlSize(.small)
                            }
                            Text(L(store.isSyncing ? "同步中…" : "立即同步"))
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(store.isSyncing || !GitHubSyncConfig.isValidRepository(store.syncConfig.repository))
                    .fixedSize()

                    Spacer()

                    if let lastSynced = store.syncConfig.lastSyncedAt {
                        Text(LF("上次同步：%@", Self.relativeFormatter.localizedString(for: lastSynced, relativeTo: Date())))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                if !store.syncConfig.pendingDates.isEmpty {
                    Text(LF("待同步队列：%lld 天（联网后自动补传）", store.syncConfig.pendingDates.count))
                        .font(.system(size: 11))
                        .foregroundStyle(HUDColorTokens.attention)
                }
                if let status = store.syncStatusMessage {
                    Text(status)
                        .font(.system(size: 11))
                        .foregroundStyle(store.syncConfig.lastError == nil ? HUDColorTokens.info : HUDColorTokens.attention)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                HStack(spacing: 10) {
                    Button {
                        ui.showingJSONPreview = true
                    } label: {
                        Label("预览本地脱敏 JSON", systemImage: "doc.text.magnifyingglass")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()

                    Button("在 Finder 中打开本地记录") {
                        store.openLocalUsageFolder()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                }
            }
        }
        .sheet(isPresented: $ui.showingJSONPreview) {
            SanitizedJSONPreviewSheet(jsonText: store.previewSanitizedJSON())
        }
    }

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        return f
    }()
}

struct SanitizedJSONPreviewSheet: View {
    let jsonText: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("上传内容预览（脱敏纯数值）")
                        .font(.system(size: 15, weight: .semibold, design: .rounded))
                    Text("只包含日期、匿名设备短号、工作时长、轮次与各模型 Token；不含对话正文、标题或路径。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("完成") { dismiss() }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
            }
            ScrollView {
                Text(jsonText)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.86))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            }
            .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.white.opacity(0.1), lineWidth: 1))
        }
        .padding(22)
        .frame(width: 560, height: 460)
        .background(Color(red: 0.075, green: 0.08, blue: 0.09))
        .preferredColorScheme(.dark)
    }
}
