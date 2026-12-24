import Darwin
import Foundation

/// Claude Code stores explicit conversation names as separate `custom-title`
/// rows in its JSONL files. Only those rows are decoded; message/tool rows are
/// skipped as bytes and never used to invent a title. This is not Claude Chat.
public struct ClaudeConversationTitles: Sendable {
    public static let defaultRoot = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".claude/projects", isDirectory: true)

    private struct Entry: Codable, Equatable, Sendable {
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int
        let inode: UInt64
        let offset: UInt64
        let title: String?
    }

    private struct PersistedCache: Codable, Sendable {
        let version: Int
        let entries: [String: Entry]
    }

    private var entries: [String: Entry] = [:]
    private var cacheDirty = false
    private let stateURL: URL?
    private let maxFileAge: TimeInterval?

    public init(stateURL: URL? = nil, maxFileAge: TimeInterval? = nil) {
        self.stateURL = stateURL
        self.maxFileAge = maxFileAge
        if let stateURL,
           let data = try? Data(contentsOf: stateURL),
           let loaded = try? JSONDecoder().decode(PersistedCache.self, from: data),
           loaded.version == 1 {
            self.entries = loaded.entries
        }
    }

    /// Initial reads stream in 256 KiB POSIX chunks via `memchr` with zero
    /// per-line ObjC/regex allocations. Subsequent reads inspect only appended
    /// bytes, retaining no transcript. Missing sources return nil.
    public mutating func snapshot(root: URL = defaultRoot, now: Date = Date()) -> [String: String]? {
        let fm = FileManager.default
        guard let projects = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return nil }
        let cutoff = maxFileAge.map { now.addingTimeInterval(-$0) }
        var files: [(URL, Date)] = []
        for project in projects {
            guard let flags = try? project.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  flags.isDirectory == true, flags.isSymbolicLink != true else { continue }
            guard let children = try? fm.contentsOfDirectory(at: project, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]) else { return nil }
            // Direct children only: nested sub-agent transcripts aren't chats.
            for file in children where file.pathExtension == "jsonl" {
                guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]),
                      values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                let modifiedAt = values.contentModificationDate ?? .distantPast
                if let cutoff, modifiedAt < cutoff { continue }
                files.append((file, modifiedAt))
            }
        }
        files.sort { $0.1 == $1.1 ? $0.0.path < $1.0.path : $0.1 > $1.1 }
        let selected = files.prefix(4096).map(\.0)
        let selectedKeys = Set(selected.map { Self.cacheKey(for: $0) })
        let beforeCount = entries.count
        entries = entries.filter { selectedKeys.contains($0.key) }
        if entries.count != beforeCount { cacheDirty = true }

        var titles: [String: String] = [:]
        for file in selected {
            let rawID = file.deletingPathExtension().lastPathComponent
            guard ConversationTitles.clean(rawID) != nil, rawID.utf8.count <= 256 else { continue }
            let cacheKey = Self.cacheKey(for: file)
            if let statInfo = Self.safeStat(file) {
                let previous = entries[cacheKey]
                if previous?.size != statInfo.size ||
                    previous?.mtimeSec != statInfo.mtimeSec ||
                    previous?.mtimeNsec != statInfo.mtimeNsec ||
                    previous?.inode != statInfo.inode {
                    let appending = previous?.inode == statInfo.inode && statInfo.size > (previous?.size ?? Int64.max)
                    let start = appending ? (previous?.offset ?? 0) : 0
                    if let read = Self.read(file, rawID: rawID, from: start, size: UInt64(statInfo.size), title: appending ? previous?.title : nil) {
                        entries[cacheKey] = Entry(
                            size: statInfo.size,
                            mtimeSec: statInfo.mtimeSec,
                            mtimeNsec: statInfo.mtimeNsec,
                            inode: statInfo.inode,
                            offset: read.offset,
                            title: read.title
                        )
                        cacheDirty = true
                    }
                }
            }
            if let title = entries[cacheKey]?.title {
                let key = ConversationTitles.sessionKey(provider: .claude, rawID: rawID)
                // Newest project copy wins for resumed/relocated sessions.
                if titles[key] == nil { titles[key] = title }
            }
        }
        persistCacheIfNeeded()
        return titles
    }

    private mutating func persistCacheIfNeeded() {
        guard cacheDirty, let stateURL else { return }
        autoreleasepool {
            do {
                try FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                let data = try JSONEncoder().encode(PersistedCache(version: 1, entries: entries))
                try data.write(to: stateURL, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateURL.path)
                cacheDirty = false
            } catch {
                // Non-fatal: in-memory cache stays valid.
            }
        }
    }

    private static func cacheKey(for file: URL) -> String {
        IdentityDigest.digest(namespace: "claude-title-path-v1", components: [file.path])
    }

    private static func safeStat(_ file: URL) -> (size: Int64, mtimeSec: Int, mtimeNsec: Int, inode: UInt64)? {
        var info = stat()
        guard lstat(file.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0 else { return nil }
        return (Int64(info.st_size), info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec, info.st_ino)
    }

    private static func read(_ file: URL, rawID: String, from start: UInt64, size: UInt64,
                             title initial: String?) -> (offset: UInt64, title: String?)? {
        let fd = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        let actualSize = min(size, UInt64(max(0, info.st_size)))
        guard start <= actualSize else { return nil }
        if start > 0, Darwin.lseek(fd, off_t(start), SEEK_SET) < 0 { return nil }

        let chunkSize = 256 * 1024
        let maxRowBytes = 8192
        var chunk = [UInt8](repeating: 0, count: chunkSize)
        var row = [UInt8]()
        row.reserveCapacity(512)
        var position = start
        var committed = start
        var overflow = false
        var title = initial

        while position < actualSize {
            let toRead = Int(min(UInt64(chunkSize), actualSize - position))
            let bytesRead = chunk.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                while true {
                    let n = Darwin.read(fd, base, toRead)
                    if n < 0 && errno == EINTR { continue }
                    return n
                }
            }
            if bytesRead <= 0 { break }

            chunk.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                var cursor = 0
                while cursor < bytesRead {
                    let remaining = bytesRead - cursor
                    if let nlPtr = memchr(base.advanced(by: cursor), 0x0A, remaining) {
                        let nlOffset = UnsafePointer<UInt8>(nlPtr.assumingMemoryBound(to: UInt8.self)) - base
                        let segLen = nlOffset - cursor
                        if !overflow {
                            if row.isEmpty {
                                // Fast zero-copy path: whole line lives inside `chunk`.
                                if segLen > 0 && segLen <= maxRowBytes {
                                    let linePtr = base.advanced(by: cursor)
                                    if hasCustomTitleHeader(linePtr, count: segLen) {
                                        parseCustomTitleRow(linePtr, count: segLen, rawID: rawID, title: &title)
                                    }
                                }
                            } else {
                                if row.count + segLen <= maxRowBytes {
                                    if segLen > 0 {
                                        row.append(contentsOf: UnsafeBufferPointer(start: base.advanced(by: cursor), count: segLen))
                                    }
                                    row.withUnsafeBufferPointer { rowBuf in
                                        if let rowBase = rowBuf.baseAddress, hasCustomTitleHeader(rowBase, count: rowBuf.count) {
                                            parseCustomTitleRow(rowBase, count: rowBuf.count, rawID: rawID, title: &title)
                                        }
                                    }
                                }
                                row.removeAll(keepingCapacity: true)
                            }
                        } else {
                            row.removeAll(keepingCapacity: true)
                        }
                        overflow = false
                        cursor = nlOffset + 1
                        committed = position + UInt64(cursor)
                    } else {
                        if !overflow {
                            if row.count + remaining <= maxRowBytes {
                                row.append(contentsOf: UnsafeBufferPointer(start: base.advanced(by: cursor), count: remaining))
                            } else {
                                overflow = true
                                row.removeAll(keepingCapacity: true)
                            }
                        }
                        break
                    }
                }
            }
            position += UInt64(bytesRead)
        }
        // Retry a partial last row from its start on the next size change.
        return (committed, title)
    }

    /// Zero-allocation equivalent of `^\s*\{\s*"type"\s*:\s*"custom-title"\s*[,}]`
    /// inspected strictly within the first 128 bytes of the row.
    private static func hasCustomTitleHeader(_ base: UnsafePointer<UInt8>, count: Int) -> Bool {
        let limit = min(count, 128)
        var i = 0
        func skipWS() {
            while i < limit {
                let b = base[i]
                if b == 0x20 || b == 0x09 || b == 0x0D { i += 1 } else { break }
            }
        }
        func match(_ literal: StaticString) -> Bool {
            let len = literal.utf8CodeUnitCount
            guard i + len <= limit else { return false }
            let ok = literal.withUTF8Buffer { lit in
                memcmp(base.advanced(by: i), lit.baseAddress!, len) == 0
            }
            if ok { i += len }
            return ok
        }
        skipWS()
        guard i < limit, base[i] == 0x7B else { return false } // '{'
        i += 1
        skipWS()
        guard match("\"type\"") else { return false }
        skipWS()
        guard i < limit, base[i] == 0x3A else { return false } // ':'
        i += 1
        skipWS()
        guard match("\"custom-title\"") else { return false }
        skipWS()
        guard i < limit, base[i] == 0x2C || base[i] == 0x7D else { return false } // ',' or '}'
        return true
    }

    private static func parseCustomTitleRow(_ base: UnsafePointer<UInt8>, count: Int, rawID: String, title: inout String?) {
        autoreleasepool {
            let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: count, deallocator: .none)
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["type"] as? String == "custom-title",
                  object["sessionId"] as? String == rawID else { return }
            // An explicitly cleared name removes the old name.
            title = ConversationTitles.clean(object["customTitle"] as? String)
        }
    }
}
