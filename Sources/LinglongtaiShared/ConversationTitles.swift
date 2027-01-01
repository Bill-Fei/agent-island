import Foundation
import SQLite3

/// Reads title metadata only. Never reads prompts, rollouts or tool arguments.
public enum ConversationTitles {
    public static func sessionKey(provider: AgentKind, rawID: String) -> String {
        "s_" + IdentityDigest.digest(namespace: "session-v2", components: [provider.rawValue, rawID])
    }

    public static func clean(_ value: String?) -> String? {
        guard let value else { return nil }
        let title = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.utf8.count <= 4096,
              !title.contains("\n"), !title.contains("\r") else { return nil }
        return title
    }

    public static func codex(database: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".codex/state_5.sqlite")) -> [String: String] {
        codexSnapshot(database: database) ?? [:]
    }

    public static func codexSnapshot(database: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".codex/state_5.sqlite")) -> [String: String]? {
        guard FileManager.default.fileExists(atPath: database.path),
              (try? database.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink != true else { return nil }
        // name is the desktop display title; title can instead hold a raw prompt.
        let sql = "SELECT id, name FROM threads ORDER BY updated_at DESC LIMIT 4096"
        guard case .opened(let connection, let query) = AntigravityActivity.openReadOnlyDatabaseResult(at: database, probeSQL: sql) else {
            return nil
        }
        defer {
            sqlite3_finalize(query)
            sqlite3_close(connection)
        }
        var titles: [String: String] = [:]
        var step = sqlite3_step(query)
        while step == SQLITE_ROW {
            defer { step = sqlite3_step(query) }
            guard let id = sqlite3_column_text(query, 0), let name = sqlite3_column_text(query, 1),
                  let title = clean(String(cString: name)) else { continue }
            titles[sessionKey(provider: .codex, rawID: String(cString: id))] = title
        }
        return step == SQLITE_DONE ? titles : nil
    }

    /// WorkBuddy stores its display title separately from conversation content.
    /// Use the same raw session ID as its Hook, scoped to the provider. A nil
    /// snapshot means unavailable; an empty snapshot is a successful refresh.
    public static func workBuddySnapshot(database: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".workbuddy/workbuddy.db")) -> [String: String]? {
        guard FileManager.default.fileExists(atPath: database.path),
              (try? database.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink != true else { return nil }
        let sql = "SELECT id, custom_title, title FROM sessions WHERE deleted_at IS NULL ORDER BY updated_at DESC LIMIT 4096"
        guard case .opened(let connection, let query) = AntigravityActivity.openReadOnlyDatabaseResult(at: database, probeSQL: sql) else {
            return nil
        }
        defer {
            sqlite3_finalize(query)
            sqlite3_close(connection)
        }
        var titles: [String: String] = [:]
        var step = sqlite3_step(query)
        while step == SQLITE_ROW {
            defer { step = sqlite3_step(query) }
            guard let rawID = sqlite3_column_text(query, 0) else { continue }
            let id = String(cString: rawID)
            guard clean(id) != nil, id.utf8.count <= 256,
                  !id.contains("\n"), !id.contains("\r") else { continue }
            let customTitle = sqlite3_column_text(query, 1).map { String(cString: $0) }
            let title = sqlite3_column_text(query, 2).map { String(cString: $0) }
            guard let displayTitle = clean(customTitle) ?? clean(title) else { continue }
            titles[sessionKey(provider: .workBuddy, rawID: id)] = displayTitle
        }
        return step == SQLITE_DONE ? titles : nil
    }

    public static func antigravityDatabases(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        let gemini = home.appendingPathComponent(".gemini", isDirectory: true)
        let standard = ["antigravity", "antigravity-ide", "antigravity-cli"].map {
            gemini.appendingPathComponent($0, isDirectory: true).appendingPathComponent("conversation_summaries.db")
        }
        let hosted = AntigravityActivity.discoverSessionRoots(
            in: AntigravityActivity.defaultSessionContainers(home: home),
            limit: 32
        ).map { $0.appendingPathComponent("conversation_summaries.db") }
        return standard + hosted
    }

    /// Antigravity stores conversation display titles in `conversation_summaries.db`.
    /// Only top-level conversations (`parent_conversation_id = '' AND nesting_depth = 0`)
    /// are read; previews, workspace URIs and raw blobs are never queried.
    public static func antigravitySnapshot(databases: [URL] = antigravityDatabases()) -> [String: String]? {
        var titles: [String: String] = [:]
        var openedAny = false
        var hadTransientFailure = false
        let sql = "SELECT conversation_id, title FROM conversation_summaries WHERE parent_conversation_id = '' AND nesting_depth = 0 ORDER BY last_modified_time DESC LIMIT 4096"
        for database in databases {
            guard FileManager.default.fileExists(atPath: database.path),
                  (try? database.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink != true else { continue }
            switch AntigravityActivity.openReadOnlyDatabaseResult(at: database, probeSQL: sql) {
            case .transientFailure:
                hadTransientFailure = true
                continue
            case .unavailable:
                continue
            case .opened(let connection, let query):
                defer {
                    sqlite3_finalize(query)
                    sqlite3_close(connection)
                }
                var step = sqlite3_step(query)
                while step == SQLITE_ROW {
                    defer { step = sqlite3_step(query) }
                    guard let rawIDPtr = sqlite3_column_text(query, 0),
                          let titlePtr = sqlite3_column_text(query, 1) else { continue }
                    let id = String(cString: rawIDPtr)
                    guard clean(id) != nil, id.utf8.count <= 256,
                          !id.contains("\n"), !id.contains("\r"),
                          let displayTitle = clean(String(cString: titlePtr)) else { continue }
                    let key = sessionKey(provider: .antigravity, rawID: id)
                    if titles[key] == nil { titles[key] = displayTitle }
                }
                if step == SQLITE_DONE {
                    openedAny = true
                } else if step == SQLITE_BUSY || step == SQLITE_LOCKED {
                    hadTransientFailure = true
                }
            }
        }
        // If any existing Antigravity summary DB failed transiently (e.g. SQLITE_BUSY),
        // return nil so ConversationTitleStore keeps its last good snapshot instead of
        // wiping titles with an empty result from a secondary CLI/IDE DB.
        if hadTransientFailure { return nil }
        return openedAny ? titles : nil
    }

    public static func display(task: AgentTask, titles: [String: String]) -> String {
        let generic = ["Codex 会话", "Claude Code 会话", "Claude 会话", "WorkBuddy 会话", "豆包 Agent 会话", "豆包 会话", "Antigravity 会话", "Gemini 会话"]
        if task.profile.kind == .codex || ([AgentKind.workBuddy, .claude, .antigravity].contains(task.profile.kind) && generic.contains(task.title)),
           let session = task.sessionID, let title = titles[session] { return title }
        if generic.contains(task.title) {
            let identity = task.sessionID.map { String($0.suffix(6)) } ?? String(task.id.uuidString.prefix(6))
            return "未提供会话标题 · " + identity
        }
        return task.title
    }
}
