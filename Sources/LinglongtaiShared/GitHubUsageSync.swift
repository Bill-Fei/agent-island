import CryptoKit
import Foundation
import Security

public enum GitHubAuthMode: String, Codable, CaseIterable, Equatable, Sendable {
    case ghCLI = "gh-cli"
    case personalAccessToken = "pat"

    public var displayName: String {
        switch self {
        case .ghCLI: return "本机 GitHub CLI (gh)"
        case .personalAccessToken: return "个人访问令牌 (PAT)"
        }
    }
}

public struct GitHubSyncConfig: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var repository: String
    public var branch: String
    public var authMode: GitHubAuthMode
    public var autoSyncEnabled: Bool
    public var autoSyncIntervalMinutes: Int
    public var allowPublicRepository: Bool
    public var pendingDates: [String]
    public var lastSyncedAt: Date?
    public var lastSyncedHashes: [String: String]
    public var lastError: String?

    public static let `default` = GitHubSyncConfig(
        enabled: false,
        repository: "",
        branch: "main",
        authMode: .ghCLI,
        autoSyncEnabled: true,
        autoSyncIntervalMinutes: 60,
        allowPublicRepository: false,
        pendingDates: [],
        lastSyncedAt: nil,
        lastSyncedHashes: [:],
        lastError: nil
    )

    public init(
        enabled: Bool = false,
        repository: String = "",
        branch: String = "main",
        authMode: GitHubAuthMode = .ghCLI,
        autoSyncEnabled: Bool = true,
        autoSyncIntervalMinutes: Int = 60,
        allowPublicRepository: Bool = false,
        pendingDates: [String] = [],
        lastSyncedAt: Date? = nil,
        lastSyncedHashes: [String: String] = [:],
        lastError: String? = nil
    ) {
        self.enabled = enabled
        self.repository = repository
        self.branch = branch
        self.authMode = authMode
        self.autoSyncEnabled = autoSyncEnabled
        self.autoSyncIntervalMinutes = max(15, min(1_440, autoSyncIntervalMinutes))
        self.allowPublicRepository = allowPublicRepository
        self.pendingDates = pendingDates
        self.lastSyncedAt = lastSyncedAt
        self.lastSyncedHashes = lastSyncedHashes
        self.lastError = lastError
    }

    public static func isValidRepository(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.range(of: #"^[A-Za-z0-9_.-]{1,100}/[A-Za-z0-9_.-]{1,100}$"#, options: .regularExpression) != nil
    }

    public static func isValidBranch(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.count <= 128 &&
            trimmed.range(of: #"^[A-Za-z0-9._/-]+$"#, options: .regularExpression) != nil &&
            !trimmed.contains("..")
    }

    public static func load(from url: URL = LinglongtaiPaths.usageSyncConfig) -> GitHubSyncConfig {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? DailyUsageLedgerStore.makeDecoder().decode(GitHubSyncConfig.self, from: data) else {
            return .default
        }
        return decoded
    }

    public func save(to url: URL = LinglongtaiPaths.usageSyncConfig) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try DailyUsageLedgerStore.makeEncoder().encode(self)
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

public enum GitHubSyncError: LocalizedError, Equatable, Sendable {
    case disabled
    case invalidRepository
    case invalidBranch
    case missingCredentials
    case publicRepositoryBlocked(String)
    case unauthorized
    case forbidden
    case notFound(String)
    case conflict
    case privacyGuardRejected
    case networkOffline
    case serverError(Int)

    public var errorDescription: String? {
        switch self {
        case .disabled: return "GitHub 同步尚未开启"
        case .invalidRepository: return "仓库格式无效，请填写 用户名/仓库名"
        case .invalidBranch: return "分支名称格式无效"
        case .missingCredentials: return "未检测到 GitHub 凭据，请登录 gh CLI 或填写个人访问令牌"
        case .publicRepositoryBlocked(let repo): return "检测到 \(repo) 是公开仓库，已阻止上传以保护个人用量隐私"
        case .unauthorized: return "GitHub 授权已失效，请重新登录 gh 或更新令牌"
        case .forbidden: return "当前凭据没有该仓库的写入权限"
        case .notFound(let repo): return "未找到仓库 \(repo) 或指定分支"
        case .conflict: return "远端文件存在并发冲突，请稍后重试"
        case .privacyGuardRejected: return "隐私校验拦截：检测到非白名单字段，已中止上传"
        case .networkOffline: return "网络离线，记录已保存在本地并进入待同步队列"
        case .serverError(let code): return "GitHub 接口返回异常（HTTP \(code)）"
        }
    }
}

public struct GitHubRepoMetadata: Equatable, Sendable {
    public let fullName: String
    public let isPrivate: Bool
    public let defaultBranch: String
    public let canPush: Bool

    public init(fullName: String, isPrivate: Bool, defaultBranch: String, canPush: Bool) {
        self.fullName = fullName
        self.isPrivate = isPrivate
        self.defaultBranch = defaultBranch
        self.canPush = canPush
    }
}

public struct GitHubSyncReport: Equatable, Sendable {
    public var uploadedDates: [String]
    public var skippedUnchangedDates: [String]
    public var failedDates: [String]
    public var errorMessage: String?

    public init(
        uploadedDates: [String] = [],
        skippedUnchangedDates: [String] = [],
        failedDates: [String] = [],
        errorMessage: String? = nil
    ) {
        self.uploadedDates = uploadedDates
        self.skippedUnchangedDates = skippedUnchangedDates
        self.failedDates = failedDates
        self.errorMessage = errorMessage
    }
}

// MARK: - Keychain & gh CLI Credential Helpers

public enum GitHubKeychainStore {
    private static let service = "com.billfei.linglongtai.hud.github-usage-sync"
    private static let account = "pat"

    public static func readToken() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        let value = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (value?.isEmpty == false) ? value : nil
    }

    @discardableResult
    public static func saveToken(_ token: String) -> Bool {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return deleteToken() }
        let encoded = Data(trimmed.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: encoded,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return true }
        var insert = query
        insert[kSecValueData as String] = encoded
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(insert as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult
    public static func deleteToken() -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

public enum GitHubCLIDetector {
    private static let candidatePaths = [
        "/opt/homebrew/bin/gh",
        "/usr/local/bin/gh",
        "/usr/bin/gh"
    ]

    public static func executableURL() -> URL? {
        for path in candidatePaths where FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    /// Reads the active `gh` auth token without touching shell profiles.
    public static func readToken() -> String? {
        guard let output = runGH(["auth", "token"]) else { return nil }
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Reads the authenticated GitHub login name via `gh api user --jq .login`.
    public static func authenticatedLogin() -> String? {
        guard let output = runGH(["api", "user", "--jq", ".login"]) else { return nil }
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.range(of: #"^[A-Za-z0-9-]+$"#, options: .regularExpression) != nil else {
            return nil
        }
        return trimmed
    }

    private static func runGH(_ arguments: [String]) -> String? {
        guard let bin = executableURL() else { return nil }
        let process = Process()
        process.executableURL = bin
        process.arguments = arguments
        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - HTTP Transport & Sync Client

public protocol GitHubHTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionGitHubTransport: GitHubHTTPTransport {
    public init() {}

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw GitHubSyncError.networkOffline
            }
            return (data, http)
        } catch let error as GitHubSyncError {
            throw error
        } catch {
            throw GitHubSyncError.networkOffline
        }
    }
}

public struct GitHubUsageSyncClient: Sendable {
    private let transport: any GitHubHTTPTransport
    private let apiBase = URL(string: "https://api.github.com")!

    public init(transport: any GitHubHTTPTransport = URLSessionGitHubTransport()) {
        self.transport = transport
    }

    /// Per-device remote path preventing multi-Mac write conflicts:
    /// `records/YYYY/MM/YYYY-MM-DD.<deviceId>.json`
    public static func remotePath(for record: DailyUsageRecord) -> String {
        let parts = record.date.split(separator: "-")
        let year = parts.indices.contains(0) ? String(parts[0]) : "unknown"
        let month = parts.indices.contains(1) ? String(parts[1]) : "00"
        let safeDevice = record.deviceId.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        return "records/\(year)/\(month)/\(record.date).\(safeDevice.isEmpty ? "mac" : safeDevice).json"
    }

    public static func contentSHA256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public func resolveToken(for mode: GitHubAuthMode) -> String? {
        switch mode {
        case .ghCLI:
            return GitHubCLIDetector.readToken()
        case .personalAccessToken:
            return GitHubKeychainStore.readToken()
        }
    }

    public func authenticatedUser(token: String) async throws -> String {
        let req = makeRequest(path: "user", method: "GET", token: token)
        let (data, http) = try await transport.send(req)
        try checkStatus(http.statusCode, repo: "")
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let login = obj["login"] as? String, !login.isEmpty else {
            throw GitHubSyncError.serverError(http.statusCode)
        }
        return login
    }

    public func verifyRepository(_ repository: String, token: String) async throws -> GitHubRepoMetadata {
        let repo = repository.trimmingCharacters(in: .whitespacesAndNewlines)
        guard GitHubSyncConfig.isValidRepository(repo) else { throw GitHubSyncError.invalidRepository }
        let req = makeRequest(path: "repos/\(repo)", method: "GET", token: token)
        let (data, http) = try await transport.send(req)
        try checkStatus(http.statusCode, repo: repo)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw GitHubSyncError.serverError(http.statusCode)
        }
        let fullName = obj["full_name"] as? String ?? repo
        let isPrivate = obj["private"] as? Bool ?? false
        let defaultBranch = obj["default_branch"] as? String ?? "main"
        let permissions = obj["permissions"] as? [String: Any]
        // Fine-grained PATs may omit `permissions`; assume push allowed unless explicitly false.
        let canPush = (permissions?["push"] as? Bool) ?? true
        return GitHubRepoMetadata(
            fullName: fullName,
            isPrivate: isPrivate,
            defaultBranch: defaultBranch,
            canPush: canPush
        )
    }

    public func createPrivateRepository(name: String, token: String) async throws -> GitHubRepoMetadata {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.range(of: #"^[A-Za-z0-9_.-]{1,100}$"#, options: .regularExpression) != nil else {
            throw GitHubSyncError.invalidRepository
        }
        let body: [String: Any] = [
            "name": trimmed,
            "private": true,
            "auto_init": true,
            "description": "Agent Island daily AI usage records (sanitized numeric summaries only)"
        ]
        let payload = try JSONSerialization.data(withJSONObject: body)
        let req = makeRequest(path: "user/repos", method: "POST", token: token, body: payload)
        let (data, http) = try await transport.send(req)
        try checkStatus(http.statusCode, repo: trimmed)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let fullName = obj["full_name"] as? String else {
            throw GitHubSyncError.serverError(http.statusCode)
        }
        return GitHubRepoMetadata(
            fullName: fullName,
            isPrivate: obj["private"] as? Bool ?? true,
            defaultBranch: obj["default_branch"] as? String ?? "main",
            canPush: true
        )
    }

    /// Uploads a batch of daily records using optimistic `sha` locking (retries once on 409).
    /// Returns updated `GitHubSyncConfig` (hashes + pending queue + last sync time) and report.
    public func syncRecords(
        _ records: [DailyUsageRecord],
        config: GitHubSyncConfig,
        token: String,
        now: Date = Date()
    ) async throws -> (updatedConfig: GitHubSyncConfig, report: GitHubSyncReport) {
        var nextConfig = config
        guard config.enabled else { throw GitHubSyncError.disabled }
        let repo = config.repository.trimmingCharacters(in: .whitespacesAndNewlines)
        guard GitHubSyncConfig.isValidRepository(repo) else { throw GitHubSyncError.invalidRepository }
        let branch = config.branch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard GitHubSyncConfig.isValidBranch(branch) else { throw GitHubSyncError.invalidBranch }
        guard !token.isEmpty else { throw GitHubSyncError.missingCredentials }

        let meta = try await verifyRepository(repo, token: token)
        if !meta.isPrivate && !config.allowPublicRepository {
            throw GitHubSyncError.publicRepositoryBlocked(meta.fullName)
        }
        if !meta.canPush {
            throw GitHubSyncError.forbidden
        }

        var report = GitHubSyncReport()
        var remainingPending = Set(config.pendingDates)

        for record in records.sorted(by: { $0.date < $1.date }) where record.hasActivity {
            let jsonData = try DailyUsageLedgerStore.encodeSanitized(record)
            guard DailyUsagePrivacyGuard.validate(jsonData: jsonData) else {
                throw GitHubSyncError.privacyGuardRejected
            }
            let hash = Self.contentSHA256(jsonData)
            if nextConfig.lastSyncedHashes[record.date] == hash && !remainingPending.contains(record.date) {
                report.skippedUnchangedDates.append(record.date)
                continue
            }

            let path = Self.remotePath(for: record)
            do {
                try await upsertFile(
                    repo: repo,
                    branch: branch,
                    path: path,
                    content: jsonData,
                    message: "usage: sync \(record.date) (\(record.deviceId))",
                    token: token
                )
                nextConfig.lastSyncedHashes[record.date] = hash
                remainingPending.remove(record.date)
                report.uploadedDates.append(record.date)
            } catch let error as GitHubSyncError {
                remainingPending.insert(record.date)
                report.failedDates.append(record.date)
                report.errorMessage = error.localizedDescription
                // Stop immediately on auth/offline failures instead of hammering API.
                if [.unauthorized, .forbidden, .networkOffline].contains(error) {
                    break
                }
            }
        }

        nextConfig.pendingDates = remainingPending.sorted()
        if report.failedDates.isEmpty {
            nextConfig.lastSyncedAt = now
            nextConfig.lastError = nil
        } else {
            nextConfig.lastError = report.errorMessage
        }
        return (nextConfig, report)
    }

    private func upsertFile(
        repo: String,
        branch: String,
        path: String,
        content: Data,
        message: String,
        token: String
    ) async throws {
        for attempt in 0..<2 {
            let existingSHA = try await fetchFileSHA(repo: repo, branch: branch, path: path, token: token)
            var body: [String: Any] = [
                "message": message,
                "content": content.base64EncodedString(),
                "branch": branch
            ]
            if let existingSHA { body["sha"] = existingSHA }
            let payload = try JSONSerialization.data(withJSONObject: body)
            let req = makeRequest(path: "repos/\(repo)/contents/\(path)", method: "PUT", token: token, body: payload)
            let (_, http) = try await transport.send(req)
            if http.statusCode == 200 || http.statusCode == 201 { return }
            if http.statusCode == 409 && attempt == 0 { continue }
            try checkStatus(http.statusCode, repo: repo)
        }
        throw GitHubSyncError.conflict
    }

    private func fetchFileSHA(repo: String, branch: String, path: String, token: String) async throws -> String? {
        let escapedBranch = branch.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? branch
        let req = makeRequest(path: "repos/\(repo)/contents/\(path)?ref=\(escapedBranch)", method: "GET", token: token)
        let (data, http) = try await transport.send(req)
        if http.statusCode == 404 { return nil }
        try checkStatus(http.statusCode, repo: repo)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj["sha"] as? String
    }

    private func makeRequest(path: String, method: String, token: String, body: Data? = nil) -> URLRequest {
        let url = URL(string: path, relativeTo: apiBase) ?? apiBase.appendingPathComponent(path)
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 20
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("Agent-Island-UsageSync/1.0", forHTTPHeaderField: "User-Agent")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        return req
    }

    private func checkStatus(_ code: Int, repo: String) throws {
        switch code {
        case 200...299: return
        case 401: throw GitHubSyncError.unauthorized
        case 403: throw GitHubSyncError.forbidden
        case 404: throw GitHubSyncError.notFound(repo)
        case 409: throw GitHubSyncError.conflict
        default: throw GitHubSyncError.serverError(code)
        }
    }
}
