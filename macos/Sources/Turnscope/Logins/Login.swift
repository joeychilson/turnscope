import Foundation
import CryptoKit
import SQLite3
import Security

/// A login as found in an agent's storage on this pass. Lives in memory only; the state keeps a `LoginRecord`.
nonisolated struct Login: Sendable {
  /// Where it was found: `claude-code:<service>`, `codex`, `opencode:<id>`, `pi:<integration>`, `antigravity`.
  var source: String
  var agent: Agent
  var provider: Provider
  /// Nil only for the `agy` command, which reads Google AI with its own login.
  var secret: Secret?
  var active = true
  var expires: Date?
  var renewableUntil: Date?
  var sessions: [Int32] = []
  /// The account the login names itself, when it does (Claude's uuids, ChatGPT's token, a key's fingerprint).
  var accountID: String?
  var email: String?
  var plan: String?
  /// ChatGPT's account id, sent with each request.
  var chatgptAccount: String?
  /// The `agy` command to read Google AI with while only the command runs.
  var agy: URL?

  var fingerprint: String { secret?.fingerprint ?? "agy" }
  var keyHint: String? { provider.usesKeys ? secret?.hint : nil }

  func condition(at now: Date) -> LoginRecord.Condition {
    if let renewableUntil, renewableUntil <= now { return .signInAgain }
    if let expires, expires <= now { return .expired }
    return .valid
  }
}

/// The login formats agents keep, read into `Login`s. Pure: the scanner does the I/O.
nonisolated enum AgentFiles {
  /// Claude Code's config folders: `~/.claude` and any `~/.claude-*`.
  static func claudeFolders() -> [URL] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: Env.home.path)) ?? []
    return names.filter { $0 == ".claude" || $0.hasPrefix(".claude-") }.sorted().map { Env.path($0) }
      .filter { FileStamp.exists($0.appending(path: ".")) }
  }

  /// Claude Code's keychain item or `.credentials.json`: `{"claudeAiOauth": {accessToken, expiresAt (ms),
  /// refreshTokenExpiresAt?, accountUuid?, organizationUuid?}}`.
  static func claude(_ data: Data, source: String, now: Date = Env.now()) -> Login? {
    guard let oauth = JSON.object(data)?.object("claudeAiOauth"), let token = oauth.string("accessToken") else {
      return nil
    }
    var login = Login(source: source, agent: .claudeCode, provider: .claude, secret: Secret(token, issuer: .anthropic))
    if let account = oauth.string("accountUuid"), let org = oauth.string("organizationUuid") {
      login.accountID = "claude:\(org)/\(account)"
    }
    login.expires = expiry(oauth["expiresAt"], now: now)
    login.renewableUntil = expiry(oauth["refreshTokenExpiresAt"], now: now)
    return login
  }

  /// Codex's `auth.json`: `{"tokens": {access_token, account_id?}}`, the access token a JWT naming the ChatGPT account,
  /// user, plan and email. An API-key login isn't a subscription.
  static func codex(_ data: Data, now: Date = Env.now()) -> Login? {
    guard let tokens = JSON.object(data)?.object("tokens"), let token = tokens.string("access_token") else { return nil }
    return chatgpt(token: token, account: tokens.string("account_id"), source: "codex", agent: .codex, now: now)
  }

  /// OpenCode's and Pi's `auth.json`: `{"<integration>": {type, …}}`.
  static func authJSON(_ data: Data, agent: Agent, now: Date = Env.now()) -> [Login] {
    guard let root = JSON.object(data) else { return [] }
    let prefix = agent == .pi ? "pi" : "opencode"
    return root.keys.sorted().compactMap { name in
      root.object(name).flatMap { credential(name, $0, source: "\(prefix):\(name)", agent: agent, now: now) }
    }
  }

  /// One saved credential, OpenCode's or Pi's: `{type: "oauth", access, refresh, expires (ms), …}` or
  /// `{type: "api", key}`. Integrations Turnscope doesn't read are skipped.
  static func credential(
    _ integration: String, _ value: JSONObject, source: String, agent: Agent, now: Date = Env.now()
  ) -> Login? {
    let oauth = value.string("type") == "oauth"
    switch integration {
    case "anthropic":
      guard oauth, let token = value.string("access") else { return nil }
      var login = Login(source: source, agent: agent, provider: .claude, secret: Secret(token, issuer: .anthropic))
      login.expires = expiry(value["expires"], now: now)
      return login
    case "openai", "openai-codex", "codex":
      guard oauth, let token = value.string("access") else { return nil }
      let account = value.object("metadata")?.string("accountID") ?? value.string("accountId")
      var login = chatgpt(token: token, account: account, source: source, agent: agent, now: now)
      login.expires = expiry(value["expires"], now: now) ?? login.expires
      return login
    case "opencode-go", "openrouter":
      // Keys, though Pi saves OpenRouter's as an OAuth record whose far-future expiry means nothing.
      guard let key = value.string("key") ?? value.string("access") else { return nil }
      let (provider, issuer): (Provider, Issuer) =
        integration == "openrouter" ? (.openrouter, .openrouter) : (.opencodeGo, .opencode)
      let secret = Secret(key, issuer: issuer)
      return Login(source: source, agent: agent, provider: provider, secret: secret,
                   accountID: "\(provider.rawValue):\(secret.fingerprint)")
    default:
      return nil
    }
  }

  /// Antigravity's daemon file (`hub_<pid>.json`): `{pid, httpPort, csrfToken, …}`.
  static func antigravityDaemon(_ data: Data) -> (pid: Int32, port: Int, token: String)? {
    guard let root = JSON.object(data), let pid = root.number("pid"), let port = root.number("httpPort"),
      let token = root.string("csrfToken"), pid > 0, pid < Double(Int32.max), port > 0, port < 65536
    else { return nil }
    return (Int32(pid), Int(port), token)
  }

  /// The payload of a JWT, unverified: it only says which account a token the agent already trusts belongs to.
  static func jwtPayload(_ token: String) -> JSONObject? {
    let parts = token.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 3 else { return nil }
    var base64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
    return Data(base64Encoded: base64).flatMap(JSON.object)
  }

  private static func chatgpt(token: String, account: String?, source: String, agent: Agent, now: Date) -> Login {
    var login = Login(source: source, agent: agent, provider: .chatgpt, secret: Secret(token, issuer: .chatgpt))
    let payload = jwtPayload(token)
    let auth = payload?.object("https://api.openai.com/auth")
    let accountID = account ?? auth?.string("chatgpt_account_id")
    if let accountID, let user = auth?.string("chatgpt_user_id") ?? auth?.string("user_id") {
      login.accountID = "chatgpt:\(accountID)/\(user)"
    }
    login.chatgptAccount = accountID
    login.email = Clean.text(payload?.object("https://api.openai.com/profile")?.string("email"), max: Clean.email)
    login.plan = auth?.string("chatgpt_plan_type").flatMap(ChatGPT.plan)
    login.expires = expiry(payload?["exp"], now: now)
    return login
  }

  /// An expiry worth believing: a far-future or unparseable one is no expiry.
  private static func expiry(_ value: Any?, now: Date) -> Date? {
    JSON.date(value).flatMap { abs($0.timeIntervalSince(now)) < 5 * 366 * 86400 ? $0 : nil }
  }
}

nonisolated enum Keychain {
  static let claudeService = "Claude Code-credentials"
  static let file = Env.path("Library/Keychains/login.keychain-db")

  /// The keychain service of a Claude Code config folder: the plain name for `~/.claude`, else the name plus the first
  /// 4 bytes of SHA-256 of the folder's absolute path, in hex.
  static func service(for folder: URL) -> String {
    let path = folder.standardizedFileURL.path
    if path == Env.path(".claude").standardizedFileURL.path { return claudeService }
    return claudeService + "-" + SHA256.hash(data: Data(path.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
  }

  struct Item: Equatable, Sendable {
    var modified: Date
    var account: String?
  }

  /// Claude Code's items and when each last changed. Attributes only, which never prompts.
  /// Returns nil on transient Keychain errors (e.g. locked keychain) so the scanner retries instead of dropping logins.
  static func claudeItems() -> [String: Item]? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecMatchLimit as String: kSecMatchLimitAll,
      kSecReturnAttributes as String: true,
    ]
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return [:] }
    guard status == errSecSuccess, let items = result as? [[String: Any]] else { return nil }
    return claudeItems(from: items)
  }

  static func claudeItems(from items: [[String: Any]]) -> [String: Item] {
    var found: [String: Item] = [:]
    for item in items {
      guard let service = item[kSecAttrService as String] as? String, service.hasPrefix(claudeService) else { continue }
      let modified = item[kSecAttrModificationDate as String] as? Date ?? .distantPast
      let account = (item[kSecAttrAccount as String] as? String).flatMap { $0.isEmpty ? nil : $0 }
      let candidate = Item(modified: modified, account: account)
      if let existing = found[service] {
        if candidate.modified > existing.modified
          || (candidate.modified == existing.modified && (candidate.account ?? "") > (existing.account ?? ""))
        {
          found[service] = candidate
        }
      } else {
        found[service] = candidate
      }
    }
    return found
  }

  static func readArguments(service: String, account: String? = nil) -> [String] {
    var args = ["find-generic-password", "-s", service]
    if let account, !account.isEmpty { args += ["-a", account] }
    args.append("-w")
    return args
  }

  /// An item's secret, read through `security`: Claude Code writes the item with that same tool, so its access list
  /// already trusts it and macOS never asks (the Security framework would put up a password prompt).
  static func read(service: String, account: String? = nil) async -> Data? {
    await Subprocess.output("/usr/bin/security", readArguments(service: service, account: account))
  }
}

/// OpenCode 2's `credential` table, read without leaving a trace beside the database.
nonisolated enum OpenCodeDatabase {
  struct Credential: Equatable, Sendable {
    var id: String
    var integration: String
    var value: Data
    /// Null means active; an inactive row is saved but not in use.
    var active: Bool
  }

  enum ReadResult: Equatable, Sendable {
    case rows([Credential])
    /// Database exists (e.g. OpenCode 1.x) without a `credential` table: fall back to `auth.json`.
    case noTable
    /// Transient lock or read error: preserve previously cached logins and retry on the next scan.
    case busy
  }

  /// True only when `opencode.db` has OpenCode 2's `credential` table (not OpenCode 1.x's session-only database).
  static func hasCredentialTable(_ url: URL) -> Bool {
    guard FileStamp.exists(url) else { return false }
    if case .rows = credentials(url) { return true }
    return false
  }

  /// Reads the `credential` table without creating or modifying any file beside the database. With a `-wal`
  /// and its `-shm` there, the newest rows live in the log, so it's opened read-only with the `-shm` read-only too;
  /// with neither, it's opened immutable. A `-wal` left without its `-shm` (OpenCode quit mid-write) can't be read
  /// in place without creating one, so a clone of both is read in a private folder: on APFS that's instant and takes no
  /// space. Where cloning isn't possible, only the main file is read: all but the last writes.
  static func credentials(_ url: URL) -> ReadResult {
    let wal = url.path + "-wal"
    switch (FileStamp.exists(URL(fileURLWithPath: wal)), FileStamp.exists(URL(fileURLWithPath: url.path + "-shm"))) {
    case (true, true): return rows(url, "readonly_shm=1")
    case (true, false):
      let folder = FileManager.default.temporaryDirectory.appending(path: "turnscope-\(UUID().uuidString)")
      defer { try? FileManager.default.removeItem(at: folder) }
      let clone = folder.appending(path: "opencode.db")
      guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)) != nil,
        clonefile(url.path, clone.path, 0) == 0, clonefile(wal, clone.path + "-wal", 0) == 0
      else { return rows(url, "immutable=1") }
      return rows(clone, "")
    case (false, _): return rows(url, "immutable=1")
    }
  }

  private static func rows(_ url: URL, _ option: String) -> ReadResult {
    guard let path = url.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return .busy }
    let uri = "file:\(path)?mode=ro" + (option.isEmpty ? "" : "&" + option)
    var db: OpaquePointer?
    defer { sqlite3_close_v2(db) }
    guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK
    else { return .busy }
    sqlite3_busy_timeout(db, 250)
    var statement: OpaquePointer?
    defer { sqlite3_finalize(statement) }
    let sql = "SELECT id, integration_id, value, active FROM credential"
    let prepared = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
    guard prepared == SQLITE_OK else {
      let message = db.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? ""
      return prepared == SQLITE_ERROR && message.contains("no such table") ? .noTable : .busy
    }
    var rows: [Credential] = []
    var step = sqlite3_step(statement)
    while step == SQLITE_ROW {
      if let id = text(statement, 0), let integration = text(statement, 1), let value = text(statement, 2) {
        let active = sqlite3_column_type(statement, 3) == SQLITE_NULL || sqlite3_column_int64(statement, 3) != 0
        rows.append(Credential(id: id, integration: integration, value: Data(value.utf8), active: active))
      }
      step = sqlite3_step(statement)
    }
    guard step == SQLITE_DONE else { return .busy }
    return .rows(rows)
  }

  private static func text(_ statement: OpaquePointer?, _ column: Int32) -> String? {
    sqlite3_column_text(statement, column).map { String(cString: $0) }
  }
}
