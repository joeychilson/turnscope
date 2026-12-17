import Foundation
import Testing
@testable import Turnscope

/// Tokens and keys go from an agent's storage to their provider and nowhere else: not into any output, the state
/// file, a description or a dump.
@Suite struct SecretTests {
  static let claudeToken = "sk-ant-oat01-LEAKCHECK-claude-token-AAAA1111"
  static let refresh = "sk-ant-ort01-LEAKCHECK-refresh"
  static let goKey = "sk-LEAKCHECK-opencode-go-key-BBBB2222"
  static let routerKey = "sk-or-v1-LEAKCHECK-openrouter-key-CCCC3333"
  static let chatgptSignature = "LEAKCHECKSIGNATURE"
  static let csrf = "LEAKCHECK-csrf-token"

  static var chatgptToken: String {
    func part(_ object: Any) -> String {
      try! JSONSerialization.data(withJSONObject: object).base64EncodedString()
        .replacingOccurrences(of: "=", with: "").replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
    }
    let payload: [String: Any] = [
      "exp": now.timeIntervalSince1970 + day,
      "https://api.openai.com/auth": ["chatgpt_account_id": "acct-1", "chatgpt_user_id": "user-1",
                                      "chatgpt_plan_type": "plus"],
      "https://api.openai.com/profile": ["email": "alex@studio.dev"],
    ]
    return part(["alg": "none"]) + "." + part(payload) + "." + chatgptSignature
  }

  /// Every secret, and the parts that must never show (the hint keeps a key's first and last characters).
  static var forbidden: [String] {
    [claudeToken, refresh, goKey, routerKey, chatgptToken, chatgptSignature, csrf, "LEAKCHECK"]
  }

  static func logins() -> [Login] {
    let claude = Data("""
      {"claudeAiOauth": {"accessToken": "\(claudeToken)", "refreshToken": "\(refresh)", "expiresAt": 9999999999999,
       "accountUuid": "acct-c", "organizationUuid": "org-c"}}
      """.utf8)
    let codex = Data(#"{"tokens": {"access_token": "\#(chatgptToken)", "account_id": "acct-1"}}"#.utf8)
    let pi = Data("""
      {"openrouter": {"type": "oauth", "access": "\(routerKey)", "refresh": "\(refresh)", "expires": 99999999999999999},
       "opencode-go": {"type": "api", "key": "\(goKey)"}}
      """.utf8)
    var logins = [AgentFiles.claude(claude, source: "claude-code:Claude Code-credentials", now: now)!,
                  AgentFiles.codex(codex, now: now)!]
    logins += AgentFiles.authJSON(pi, agent: .pi, now: now)
    logins.append(Login(source: "antigravity", agent: .antigravity, provider: .google,
                        secret: Secret(csrf, issuer: .antigravity(port: 53_000))))
    for index in logins.indices { logins[index].sessions = [Int32(4_000 + index)] }
    return logins
  }

  /// A state as the engine would keep it after a scan and a read of every account, with notices on.
  static func populated() -> State {
    var state = State()
    let found = logins()
    _ = state.apply(Scan(logins: found, installed: Agent.allCases), at: now)
    for login in found {
      guard let id = state.logins[login.source]?.accountID else { continue }
      let fetched = Fetched(limits: [percent("weekly", 40, resetIn: 2 * day, window: 7 * day)],
                            identity: Identity(email: login.email), subscription: nil)
      _ = state.apply(.success(fetched), for: id, via: login.source, at: now, notices: true)
    }
    return state
  }

  @Test func neverInAnyOutput() throws {
    let state = Self.populated()
    #expect(state.logins.count == 5)
    let snapshot = Snapshot(of: state, at: now)
    #expect(snapshot.rows.count >= 4)
    let encoded = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
    var outputs = [
      english.report(snapshot),
      english.limitsTool(snapshot, caller: .pi, own: snapshot.rows.map(\.id), command: "turnscope --json"),
      String(decoding: try JSONOutput.data(snapshot, appRunning: false), as: UTF8.self),
      Diagnostics.text(state, at: now, appRunning: true, fileStatus: "ok"),
      encoded,
      english.menuBarLabel(snapshot),
    ]
    for row in snapshot.rows {
      outputs.append(english.spoken(row, at: now))
      outputs += english.facts(row, at: now).map(\.value)
    }
    for login in Self.logins() {
      outputs += [String(describing: login), String(reflecting: login), "\(login.secret!)"]
      var dumped = ""
      dump(login, to: &dumped)
      outputs.append(dumped)
    }
    for output in outputs {
      for secret in Self.forbidden { #expect(!output.contains(secret), "\(secret) in \(output.prefix(80))") }
    }
  }

  @Test func neverInTheStateFile() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "turnscope-test-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = Store(url: folder.appending(path: "state.json"), writable: true)
    try store.save(Self.populated())
    let saved = try String(contentsOf: store.url, encoding: .utf8)
    for secret in Self.forbidden { #expect(!saved.contains(secret)) }
  }

  @Test func keyHintsHideEnough() {
    #expect(Secret(Self.goKey, issuer: .opencode).hint == "sk-…2222")
    #expect(Secret(Self.routerKey, issuer: .openrouter).hint == "sk-or-v1-…3333")
    // Too short to hide 8 characters behind its prefix: the prefix goes.
    #expect(Secret("sk-or-v1-abcdef12", issuer: .openrouter).hint == "…ef12")
  }

  @Test func sentOnlyToItsIssuer() {
    let secret = Secret(Self.claudeToken, issuer: .anthropic)
    let urls = ["https://api.anthropic.com/api/oauth/usage", "http://api.anthropic.com/x", "https://evil.example/x",
                "https://api.anthropic.com.evil.example/x", "https://user@api.anthropic.com/x"]
    let authorized = urls.map { url in
      var request = URLRequest(url: URL(string: url)!)
      return secret.authorize(&request) && request.value(forHTTPHeaderField: "Authorization") != nil
    }
    #expect(authorized == [true, false, false, false, false])
    var local = URLRequest(url: URL(string: "http://127.0.0.1:53000/x")!)
    #expect(Secret(Self.csrf, issuer: .antigravity(port: 53_000)).authorize(&local))
    var otherPort = URLRequest(url: URL(string: "http://127.0.0.1:53001/x")!)
    #expect(!Secret(Self.csrf, issuer: .antigravity(port: 53_000)).authorize(&otherPort))
  }
}
