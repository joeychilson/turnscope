import Foundation
import Security
import SQLite3
import Testing
@testable import Turnscope

/// Each provider's reply, in the shapes seen live, read into limits. Every field the reader doesn't need is noise
/// it must tolerate.
@Suite struct ProviderTests {
  @Test func claudeLimitsArray() throws {
    let reply = object("""
      {"five_hour": null, "seven_day": {"utilization": 93, "utilization_precise": 92.5,
       "resets_at": "2026-12-13T04:59:59.525595+00:00"}, "seven_day_opus": null, "seven_day_oauth_apps": null,
       "extra_usage": {"is_enabled": false, "monthly_limit": null, "used_credits": null},
       "limits": [
         {"kind": "weekly_all", "group": "weekly", "percent": 93, "percent_precise": 92.5, "severity": "warning",
          "resets_at": "2026-12-13T04:59:59.525595+00:00", "scope": null, "is_active": true},
         {"kind": "weekly_scoped", "group": "weekly", "percent": 2, "severity": "normal",
          "resets_at": "2026-12-13T04:59:59.525595+00:00",
          "scope": {"model": {"id": null, "display_name": "Fable"}, "surface": null}, "is_active": false}]}
      """)
    let limits = Claude.limits(reply, now: now)
    #expect(limits.map(\.id) == ["weekly_all", "weekly_scoped:Fable"])
    #expect(limits.map(\.name) == ["Weekly", "Fable weekly"])
    #expect(limits.map(\.stops) == [true, false])
    #expect(abs(limits[0].left - 7.5) < 1e-9)
    #expect(limits[0].step == 0.1)
    #expect(limits[1].left == 98)
    #expect(limits[0].resetsAt == (try Date("2026-12-13T05:00:00Z", strategy: .iso8601)))
    #expect(limits[0].window == 7 * day)
  }

  @Test func claudeOlderShapeWithExtraUsage() {
    let reply = object("""
      {"five_hour": {"utilization": 40, "resets_at": "2026-11-30T03:00:00Z"},
       "seven_day": {"utilization": 12, "resets_at": "2026-12-04T00:00:00Z"}, "seven_day_opus": null,
       "extra_usage": {"is_enabled": true, "monthly_limit": 5000, "used_credits": 1180, "currency": "usd"}}
      """)
    let limits = Claude.limits(reply, now: now)
    #expect(limits.map(\.name) == ["5-hour", "Weekly", "Extra usage"])
    #expect(limits.map(\.left) == [60, 88, 38.2])
    #expect(limits[2].unit == .money("USD"))
    #expect(limits[2].total == 50)
    #expect(limits[2].addOn && !limits[2].stops)
  }

  @Test func claudeIdentity() {
    let profile = object("""
      {"account": {"uuid": "u1", "email": "alex@studio.dev", "full_name": "A"},
       "organization": {"uuid": "o1", "organization_type": "claude_team", "name": "Studio", "rate_limit_tier": "x"}}
      """)
    #expect(Claude.identity(profile) == Identity(accountID: "claude:o1/u1", email: "alex@studio.dev", plan: "Team",
                                                 team: "Studio"))
    let personal = object(#"{"account": {"uuid": "u", "email": "a@b.c"}, "organization": {"uuid": "o","#
      + #""organization_type": "claude_max", "name": "a@b.c's Organization"}}"#)
    #expect(Claude.identity(personal)?.plan == "Max")
    #expect(Claude.identity(personal)?.team == nil)
  }

  @Test func chatgptFreeMonthly() {
    let reply = object("""
      {"plan_type": "free", "rate_limit": {"allowed": true, "limit_reached": false,
        "primary_window": {"used_percent": 4, "limit_window_seconds": 2592000, "reset_after_seconds": 2000000,
                           "reset_at": \(Int(now.timeIntervalSince1970) + 2_000_000)},
        "secondary_window": null},
       "credits": {"has_credits": false, "unlimited": false, "balance": null}, "additional_rate_limits": null}
      """)
    let limits = ChatGPT.limits(reply, now: now)
    #expect(limits.map(\.name) == ["Monthly"])
    #expect(limits.first?.left == 96)
    #expect(limits.first?.resetsAt == now + 2_000_000)
    #expect(ChatGPT.plan("free") == "Free")
    #expect(ChatGPT.plan("team") == "Business")
  }

  @Test func chatgptPlusWithExtrasAndCredits() {
    let reply = object("""
      {"plan_type": "plus", "rate_limit": {
        "primary_window": {"used_percent": 100, "limit_window_seconds": 18000, "reset_at": \(Int(now.timeIntervalSince1970) + 4800)},
        "secondary_window": {"used_percent": 28, "limit_window_seconds": 604800, "reset_at": \(Int(now.timeIntervalSince1970) + 400000)}},
       "additional_rate_limits": [{"limit_name": "codex_other", "metered_feature": "x", "rate_limit": {
        "primary_window": {"used_percent": 10, "limit_window_seconds": 604800, "reset_at": \(Int(now.timeIntervalSince1970) + 400000)}}}],
       "credits": {"has_credits": true, "unlimited": false, "balance": "250"}}
      """)
    let limits = ChatGPT.limits(reply, now: now)
    #expect(limits.map(\.name) == ["5-hour", "Weekly", "Codex other weekly", "Credits"])
    #expect(limits.map(\.stops) == [true, true, false, false])
    #expect(limits[3].unit == .credits && limits[3].left == 250 && limits[3].addOn)
  }

  @Test func opencodeGo() {
    let reply = object("""
      {"usage": {"rolling": {"status": "ok", "percent": 0, "resetsAt": "2026-11-30T03:17:44.983Z"},
                 "weekly": {"status": "ok", "percent": 16, "resetsAt": "2026-12-03T00:00:00Z"},
                 "monthly": {"status": "rate-limited", "percent": 97, "resetsAt": "2026-12-10T03:17:44.983Z"}}}
      """)
    let limits = OpenCodeGo.limits(reply, now: now)
    #expect(limits.map(\.name) == ["5-hour", "Weekly", "Monthly"])
    #expect(limits.map(\.left) == [100, 84, 0])
    #expect(limits[0].rolling)
    #expect(limits[2].window == 30 * day)
    #expect(limits[2].resetsAt == (try? Date("2026-12-10T03:17:44.983Z", strategy: .iso8601)))
  }

  @Test func antigravityPools() {
    let reply = object("""
      {"groups": [
        {"displayName": "Gemini Models", "buckets": [
          {"bucketId": "gemini-weekly", "window": "weekly", "remainingFraction": 0.7, "resetTime": "2026-12-04T00:00:00Z"},
          {"bucketId": "gemini-5h", "window": "5h", "resetTime": "2026-11-30T03:00:00Z"}]},
        {"displayName": "Claude and GPT models", "buckets": [
          {"bucketId": "3p-weekly", "window": "weekly", "remainingFraction": 1},
          {"bucketId": "3p-5h", "window": "5h", "remainingFraction": 1}]}]}
      """)
    let limits = Google.limits(reply, now: now)
    #expect(limits.map(\.name) == ["Gemini weekly", "Gemini 5-hour", "Claude/GPT weekly", "Claude/GPT 5-hour"])
    #expect(limits.map(\.left) == [70, 0, 100, 100])
    #expect(limits.map(\.pool) == ["Gemini", "Gemini", "Claude/GPT", "Claude/GPT"])
    #expect(limits[2].resetsAt == nil)
    let status = object(#"{"userStatus": {"name": "A", "email": "Alex@Studio.dev", "planStatus": {"planInfo":"#
      + #"{"planName": "Pro", "teamsTier": "x"}}}}"#)
    #expect(Google.identity(status) == Identity(accountID: "google:alex@studio.dev", email: "Alex@Studio.dev",
                                                plan: "Pro"))
  }

  @Test func openRouterCreditsAndKeyLimit() {
    let credits = OpenRouter.credits(object(#"{"data": {"total_credits": 20, "total_usage": 7.6}}"#))
    #expect(credits?.unit == .money("USD"))
    #expect(credits.map { abs($0.left - 12.4) < 1e-9 } == true)
    #expect(credits?.total == 20)
    let key = OpenRouter.keyLimit(object(#"{"data": {"limit": 50, "limit_remaining": 30, "usage": 20}}"#), now: now)
    #expect(key?.left == 30 && key?.total == 50)
    #expect(OpenRouter.keyLimit(object(#"{"data": {"limit": null, "usage": 3}}"#), now: now) == nil)
  }

  @Test func agentLoginFormats() {
    let pi = Data("""
      {"openrouter": {"type": "oauth", "access": "sk-or-v1-abc0000000000000000", "refresh": "r",
                      "expires": 99999999999999999},
       "xai": {"type": "api", "key": "xai-1"}, "opencode-go": {"type": "api", "key": "sk-go-00000000000000"}}
      """.utf8)
    let logins = AgentFiles.authJSON(pi, agent: .pi, now: now)
    #expect(logins.map(\.provider) == [.opencodeGo, .openrouter])
    #expect(logins.map(\.source) == ["pi:opencode-go", "pi:openrouter"])
    #expect(logins.allSatisfy { $0.expires == nil && $0.provider.usesKeys })
    let daemon = Data(#"{"pid": 812, "httpsPort": 53001, "httpPort": 53000, "lsVersion": "1", "csrfToken": "t"}"#.utf8)
    #expect(AgentFiles.antigravityDaemon(daemon).map { [Int($0.pid), $0.port] } == [812, 53000])
    let ms = Int(now.timeIntervalSince1970 * 1000)
    let claude = Data(#"{"claudeAiOauth": {"accessToken": "t", "expiresAt": \#(ms - 9), "refreshTokenExpiresAt": \#(ms - 1)}}"#.utf8)
    #expect(AgentFiles.claude(claude, source: "claude-code:x", now: now)?.condition(at: now) == .signInAgain)
  }

  /// OpenCode's newest logins are read from its log, with or without the log's `-shm`, and nothing beside the database
  /// is created or changed.
  @Test(arguments: [false, true]) func openCodeDatabaseLeavesNoTrace(withShm: Bool) throws {
    let files = FileManager.default
    let work = files.temporaryDirectory.appending(path: "turnscope-test-\(UUID().uuidString)")
    let agent = work.appending(path: "opencode")
    try files.createDirectory(at: agent, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: work) }
    var db: OpaquePointer?
    #expect(sqlite3_open(work.appending(path: "opencode.db").path, &db) == SQLITE_OK)
    #expect(sqlite3_exec(db, """
      PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;
      CREATE TABLE credential (id TEXT, integration_id TEXT, value TEXT, active INTEGER);
      INSERT INTO credential VALUES ('c1', 'opencode-go', '{}', NULL), ('c2', 'anthropic', '{}', 0);
      """, nil, nil, nil) == SQLITE_OK)
    // Copied while the writer is open, as an agent that quit mid-write leaves it.
    for name in ["opencode.db", "opencode.db-wal"] + (withShm ? ["opencode.db-shm"] : []) {
      try files.copyItem(at: work.appending(path: name), to: agent.appending(path: name))
    }
    sqlite3_close(db)
    func contents() throws -> [String: Data] {
      try Dictionary(uniqueKeysWithValues: files.contentsOfDirectory(atPath: agent.path).map {
        ($0, try Data(contentsOf: agent.appending(path: $0)))
      })
    }
    let before = try contents()
    let result = OpenCodeDatabase.credentials(agent.appending(path: "opencode.db"))
    guard case .rows(let rows) = result else { Issue.record("Expected rows, got \(result)"); return }
    #expect(rows.map(\.id) == ["c1", "c2"] && rows.map(\.active) == [true, false])
    #expect(try contents() == before)
  }

  /// OpenCode 1.x databases without a `credential` table report `.noTable` so logins fall back to `auth.json`,
  /// and duplicate Keychain items pick the newest modification date and target its account.
  @Test func openCodeV1NoTableAndKeychainDuplicates() throws {
    let work = FileManager.default.temporaryDirectory.appending(path: "turnscope-v1-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: work) }
    let dbURL = work.appending(path: "opencode.db")
    var db: OpaquePointer?
    #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
    #expect(sqlite3_exec(db, "CREATE TABLE session (id TEXT);", nil, nil, nil) == SQLITE_OK)
    sqlite3_close(db)
    #expect(OpenCodeDatabase.credentials(dbURL) == .noTable)
    #expect(!OpenCodeDatabase.hasCredentialTable(dbURL))

    let items: [[String: Any]] = [
      [kSecAttrService as String: Keychain.claudeService, kSecAttrAccount as String: "old-acct",
       kSecAttrModificationDate as String: now - 60],
      [kSecAttrService as String: Keychain.claudeService, kSecAttrAccount as String: "new-acct",
       kSecAttrModificationDate as String: now],
    ]
    let picked = Keychain.claudeItems(from: items)[Keychain.claudeService]
    #expect(picked == Keychain.Item(modified: now, account: "new-acct"))
    #expect(Keychain.readArguments(service: Keychain.claudeService, account: picked?.account)
      == ["find-generic-password", "-s", Keychain.claudeService, "-a", "new-acct", "-w"])
  }

  @Test(arguments: [
    (200, "", true, "ok"), (401, #"{"error": "token expired"}"#, true, "expired"),
    (401, #"{"error": {"message": "User not found."}}"#, false, "refused"),
    (403, "<html>Just a moment</html>", true, "failed"), (403, #"{"error": "forbidden"}"#, false, "refused"),
    (429, "", false, "paused"), (500, "", false, "failed"),
  ])
  func statuses(_ code: Int, _ body: String, _ oauth: Bool, _ outcome: String) {
    let result: String
    do {
      try Request.check(status: code, headers: [:], body: Data(body.utf8), oauth: oauth, now: now)
      result = "ok"
    } catch {
      result = switch error {
      case .refused: "refused"
      case .expired: "expired"
      case .paused(let until): until >= now + 300 ? "paused" : "paused too briefly"
      case .offline: "offline"
      case .failed: "failed"
      }
    }
    #expect(result == outcome)
  }

  @Test func retryAfterLengthensAPause() throws {
    #expect(throws: Failure.paused(until: now + 900)) {
      try Request.check(status: 429, headers: ["Retry-After": "900"], body: Data(), oauth: false, now: now)
    }
  }
}
