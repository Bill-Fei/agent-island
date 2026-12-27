import Foundation
import LinglongtaiShared

/// Grok Bot is observed through its local conversation replica instead of a
/// hook. These checks pin the lifecycle derivation and the privacy boundary.
func runGrokBotRevisionChecks(check: (String, Bool) -> Void) {
    let now = Date()
    func ms(_ age: TimeInterval) -> Double { (now.timeIntervalSince1970 - age) * 1000 }
    func replica(_ entries: [[String: Any]]) -> Data {
        try! JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "value": ["entries": entries]])
    }
    func user(_ id: String, age: TimeInterval) -> [String: Any] {
        ["kind": "message", "role": "user", "id": id, "timestampMs": ms(age), "isStreaming": false, "richText": "私密内容"]
    }
    func reply(age: TimeInterval, type: String = "text", extra: [String: Any] = [:]) -> [String: Any] {
        var row: [String: Any] = ["kind": "send-message", "id": UUID().uuidString, "timestampMs": ms(age),
                                  "message": ["type": type, "content": "私密回复"]]
        row.merge(extra) { $1 }
        return row
    }
    func phase(_ entries: [[String: Any]]) -> GrokBotActivity.Phase? {
        GrokBotActivity.observation(sessionKey: "agent", data: replica(entries)).map { GrokBotActivity.phase(of: $0, now: now) }
    }

    check("grok: fresh prompt without reply is running", phase([user("u1", age: 5)]) == .running(replying: false))
    check("grok: reply still settling is running", phase([user("u1", age: 20), reply(age: 10)]) == .running(replying: true))
    check("grok: settled reply finishes the turn", phase([user("u1", age: 120), reply(age: 100)]) == .finished(awaitingUser: false))
    check("grok: unanswered widget waits for the user",
          phase([user("u1", age: 20), reply(age: 10, type: "widget")]) == .finished(awaitingUser: true))
    check("grok: answered widget does not wait",
          phase([user("u1", age: 120), reply(age: 100, type: "widget", extra: ["respondedValue": "ok"])]) == .finished(awaitingUser: false))
    if case .unknown = phase([user("u1", age: 600)]) { check("grok: silence without reply is unknown, never completed", true) }
    else { check("grok: silence without reply is unknown, never completed", false) }
    var reacted = user("u1", age: 3)
    reacted["reactions"] = [["emoji": "👍"]]
    check("grok: an emoji reaction to the user's message ends the turn", phase([reacted]) == .finished(awaitingUser: false))
    check("grok: no user message is not a turn", phase([reply(age: 5)]) == nil)
    check("grok: older reply belongs to the previous turn",
          phase([user("u0", age: 300), reply(age: 290), user("u1", age: 5)]) == .running(replying: false))

    let observation = GrokBotActivity.observation(sessionKey: "agent", data: replica([user("u1", age: 120), reply(age: 100)]))!
    let event = GrokBotActivity.event(for: observation, now: now)
    let encoded = String(data: (try? JSONEncoder().encode(event)) ?? Data(), encoding: .utf8) ?? ""
    check("grok: events never carry message content", !encoded.contains("私密"))
    check("grok: events are read-only", event.requiresApproval == false && AgentKind.resolve(event.agent ?? "") == .grokBot)
    check("grok: hook channel still refuses Grok Bot",
          HookEventMapper.map(provider: .grokBot, payload: Data(#"{"hook_event_name":"Stop","session_id":"abc"}"#.utf8)) == nil)

    // Persistence file names are base32 of the storage key.
    let agentID = "d3a7fa7d-1053-49f1-b41c-08650687c69b"
    let key = "sand.client.slice.account.me.transcript.replicas.\(agentID)"
    let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567")
    var bits = "", name = ""
    for byte in Array(key.utf8) { bits += String(byte, radix: 2).leftPadded(to: 8) }
    while bits.count % 5 != 0 { bits += "0" }
    var index = bits.startIndex
    while index < bits.endIndex {
        let next = bits.index(index, offsetBy: 5)
        name.append(alphabet[Int(bits[index..<next], radix: 2)!])
        index = next
    }
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("linglongtai-grok-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: base) }
    try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    try? replica([user("u1", age: 5)]).write(to: base.appendingPathComponent(name + ".blob"))
    try? Data("{}".utf8).write(to: base.appendingPathComponent("unrelated.blob"))
    check("grok: replica files are found by decoded key", GrokBotActivity.transcriptFiles(root: base).map(\.key) == [agentID])
    var tracker = GrokBotTracker()
    let first = tracker.poll(root: base, now: now)
    check("grok: tracker reports a live turn once", first.count == 1 && first.first?.status == .running && tracker.poll(root: base, now: now).isEmpty)

    // Grok Bot 1.15+ `.kblob` persistence format: JSON-quoted key on line 1 + `\n` + replica JSON.
    let kblobDir = FileManager.default.temporaryDirectory.appendingPathComponent("linglongtai-grok-kblob-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: kblobDir) }
    try? FileManager.default.createDirectory(at: kblobDir, withIntermediateDirectories: true)

    func makeKblob(key: String, body: Data) -> Data {
        let header = try! JSONSerialization.data(withJSONObject: key, options: [.fragmentsAllowed])
        var out = Data()
        out.append(header)
        out.append(0x0A)
        out.append(body)
        return out
    }

    let kAgentID = "b21cbdf5-c899-4516-91c6-78ae6c4576b6"
    let kKey = "sand.client.slice.account.google_oauth2_12345.transcript.replicas.\(kAgentID)"
    let kURL = kblobDir.appendingPathComponent("vcxt2jkrcw2yo6ja75purgepwtlpeuj3j32asmo62nbsxr2zz2oa.kblob")
    try? makeKblob(key: kKey, body: replica([user("ku1", age: 6)])).write(to: kURL)
    try? makeKblob(key: "sand.client.slice.account.google_oauth2_12345.roster.last-roster", body: Data("{\"schemaVersion\":1,\"value\":{}}".utf8))
        .write(to: kblobDir.appendingPathComponent("efq4onb2rabiwwn74cnoqfmhxaxxj6cupqqt5aka5uvg3e5meiya.kblob"))
    // Half-written `.kblob` with no newline must be ignored safely.
    try? Data("\"\(kKey)\"".utf8).write(to: kblobDir.appendingPathComponent("truncated.kblob"))

    let kFiles = GrokBotActivity.transcriptFiles(root: kblobDir)
    check("grok 1.15+: .kblob transcript discovered by header key and non-transcript ignored",
          kFiles.count == 1 && kFiles.first?.key == kAgentID)

    var kTracker = GrokBotTracker()
    let kStart = kTracker.poll(root: kblobDir, now: now)
    let kStartEncoded = String(data: (try? JSONEncoder().encode(kStart.first)) ?? Data(), encoding: .utf8) ?? ""
    check("grok 1.15+: .kblob live turn enters running cleanly",
          kStart.count == 1 && kStart.first?.status == .running && kStart.first?.sourceEvent == "GrokBotTurn")
    check("grok 1.15+: .kblob account id and message text never leak",
          !kStartEncoded.contains("google_oauth2") && !kStartEncoded.contains("私密"))

    // Reply settles into completed for the exact same task ID.
    try? makeKblob(key: kKey, body: replica([user("ku1", age: 90), reply(age: 60)])).write(to: kURL)
    try? FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(2)], ofItemAtPath: kURL.path)
    let kDone = kTracker.poll(root: kblobDir, now: now.addingTimeInterval(2))
    check("grok 1.15+: .kblob settled reply completes the same turn",
          kDone.count == 1 && kDone.first?.id == kStart.first?.id && kDone.first?.status == .completed && kDone.first?.sourceEvent == "GrokBotStop")

    // Deduplication: if both legacy `.blob` and newer `.kblob` exist for the same agent UUID, `.kblob` wins once.
    let dedupDir = FileManager.default.temporaryDirectory.appendingPathComponent("linglongtai-grok-dedup-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dedupDir) }
    try? FileManager.default.createDirectory(at: dedupDir, withIntermediateDirectories: true)
    let oldBlob = dedupDir.appendingPathComponent(name + ".blob")
    let newKblob = dedupDir.appendingPathComponent("jjon5s7vwxjz5uf3sllvfdq6x2l2osc7dall6wrme3n6zucxl33q.kblob")
    try? replica([user("u-old", age: 300)]).write(to: oldBlob)
    try? FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-300)], ofItemAtPath: oldBlob.path)
    try? makeKblob(key: key, body: replica([user("u-new", age: 5)])).write(to: newKblob)
    try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: newKblob.path)
    let dedupFiles = GrokBotActivity.transcriptFiles(root: dedupDir)
    check("grok 1.15+: duplicate agent UUID prefers newer .kblob over legacy .blob",
          dedupFiles.count == 1 && dedupFiles.first?.url.lastPathComponent.hasSuffix(".kblob") == true)
}

private extension String {
    func leftPadded(to length: Int) -> String { String(repeating: "0", count: max(0, length - count)) + self }
}
