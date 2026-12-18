#if DEBUG
import Foundation

/// `turnscope debug-sample` (DEBUG builds, `TURNSCOPE_HOME` only): writes a state that shows every section and status,
/// folds, hidden accounts, credits, pace forecasts, stale readings, look-alikes, signed-out accounts and a closed
/// Antigravity, relative to now (`TURNSCOPE_NOW` pins it). Run the app or the command with the same `TURNSCOPE_NOW`
/// to see it frozen: a fixed clock stops scans and reads, so the fake logins are never looked for or sent anywhere.
nonisolated enum SampleState {
  /// `debug-sample` writes the full sample; `debug-sample empty` no accounts with two agents installed;
  /// `debug-sample checking` two accounts on their first read.
  enum Variant: String { case full, empty, checking }

  static func write(_ variant: Variant) -> Int32 {
    guard Env.isIsolated else {
      FileHandle.standardError.write(Data("turnscope: debug-sample needs TURNSCOPE_HOME\n".utf8))
      return 2
    }
    do {
      let state = switch variant {
      case .full: make(at: Env.now())
      case .empty: empty()
      case .checking: checking(at: Env.now())
      }
      try Store(url: Store.defaultURL, writable: true).save(state)
      print("Wrote a sample state to \(Store.defaultURL.path)")
      return 0
    } catch {
      FileHandle.standardError.write(Data("turnscope: couldn't write the sample: \(error)\n".utf8))
      return 1
    }
  }

  static func make(at now: Date) -> State {
    var state = State()
    state.installedAgents = Agent.allCases
    state.firstScanAt = now - 3 * 86400
    let minute: TimeInterval = 60, hour: TimeInterval = 3600, day: TimeInterval = 86400

    func percent(_ id: String, _ name: String, left: Double, reset: TimeInterval?, window: TimeInterval?,
                 stops: Bool = true, rolling: Bool = false, pool: String? = nil) -> Limit {
      Limit(id: id, name: name, left: left, resetsAt: reset.map { now + $0 }, window: window, rolling: rolling,
            stops: stops, pool: pool)
    }
    func add(_ id: String, _ provider: Provider, plan: String? = nil, email: String? = nil, team: String? = nil,
             key: String? = nil, nickname: String? = nil, hidden: Bool = false, readAgo: TimeInterval? = 30,
             limits: [Limit] = [], edit: (inout Account) -> Void = { _ in }) {
      var account = Account(provider: provider)
      account.plan = plan
      account.email = email
      account.team = team
      account.keyHint = key
      account.nickname = nickname
      account.hidden = hidden
      if let readAgo, !limits.isEmpty { account.reading = Reading(at: now - readAgo, limits: limits) }
      account.fetch.lastReached = readAgo.map { now - $0 }
      account.identityCheckedAt = now - hour
      edit(&account)
      state.accounts[id] = account
    }
    func hold(_ source: String, _ agent: Agent, _ provider: Provider, _ account: String, active: Bool = true,
              present: Bool = true, condition: LoginRecord.Condition = .valid,
              rejection: CredentialState.Rejection = .none, transport: CredentialState.Transport? = .ok,
              failures: Int = 0, sessions: [Int32] = []) {
      let binding: LoginRecord.Binding = account.contains(":~") ? .placeholder(account) : .confirmed(account)
      let record = LoginRecord(
        agent: agent, provider: provider, fingerprint: Secret.fingerprint(of: source), binding: binding,
        active: active, present: present, condition: condition, sessions: sessions)
      state.logins[source] = record
      if transport != nil || rejection != .none || failures > 0 {
        state.credentials[record.credentialKey] = CredentialState(
          rejection: rejection, lastTry: now - 30, transport: transport, failures: failures)
      }
      state.accounts[account]?.lastAgents = Agent.allCases.filter { agent == $0 }
    }

    // In use: Claude Max running low, its last hour falling toward a run-out in about 45 minutes.
    add("claude:org-max/acct-alex", .claude, plan: "Max", email: "alex@studio.dev", limits: [
      percent("session", "5-hour", left: 18, reset: 2 * hour + 10 * minute, window: 5 * hour),
      percent("weekly_all", "Weekly", left: 46, reset: 3 * day + 15 * hour, window: 7 * day),
      percent("weekly_scoped:Fable", "Fable weekly", left: 88, reset: 3 * day + 15 * hour, window: 7 * day,
              stops: false),
      Limit(id: "extra_usage", name: "Extra usage", unit: .money("USD"), left: 8.2, total: 50, stops: false,
            addOn: true),
    ]) { account in
      account.history["session"] = [42, 36, 30, 24, 18].enumerated().map {
        Sample(at: now - 30 - Double(60 - $0.offset * 15) * minute, left: $0.element)
      }
      account.lastUsedAt = now - 30
    }
    hold("claude-code:Claude Code-credentials", .claudeCode, .claude, "claude:org-max/acct-alex",
         sessions: [41001, 41002, 41003])

    // In use by its numbers moving, while Antigravity is closed.
    add("google:alex@studio.dev", .google, plan: "Pro", email: "alex@studio.dev", readAgo: 4 * minute, limits: [
      percent("gemini-weekly", "Gemini weekly", left: 70, reset: 4 * day, window: 7 * day, pool: "Gemini"),
      percent("gemini-5h", "Gemini 5-hour", left: 88, reset: 3 * hour, window: 5 * hour, pool: "Gemini"),
      percent("claude/gpt-weekly", "Claude/GPT weekly", left: 100, reset: nil, window: 7 * day, pool: "Claude/GPT"),
      percent("claude/gpt-5h", "Claude/GPT 5-hour", left: 100, reset: nil, window: 5 * hour, pool: "Claude/GPT"),
    ]) { $0.lastUsedAt = now - 8 * minute }
    hold("antigravity", .antigravity, .google, "google:alex@studio.dev", present: false)

    // Ready: six accounts, so the section folds after four.
    add("chatgpt:acct-plus/user-alex", .chatgpt, plan: "Plus", email: "alex@studio.dev", limits: [
      percent("primary_window", "5-hour", left: 100, reset: nil, window: 5 * hour),
      percent("secondary_window", "Weekly", left: 81, reset: 3 * day, window: 7 * day),
    ]) { account in
      account.fetch.pausedAt = now - minute
      account.fetch.pauseLength = 5 * minute
    }
    hold("codex", .codex, .chatgpt, "chatgpt:acct-plus/user-alex", transport: .paused)

    add("opencode-go:5d41402abc4b2a76", .opencodeGo, key: "sk-…9f3c", limits: [
      percent("rolling", "5-hour", left: 100, reset: 2 * hour, window: 5 * hour, rolling: true),
      percent("weekly", "Weekly", left: 84, reset: 2 * day, window: 7 * day),
      percent("monthly", "Monthly", left: 69, reset: 4 * day, window: 30 * day),
    ])
    hold("opencode:cred-go", .opencode, .opencodeGo, "opencode-go:5d41402abc4b2a76")
    hold("pi:opencode-go", .pi, .opencodeGo, "opencode-go:5d41402abc4b2a76")
    state.accounts["opencode-go:5d41402abc4b2a76"]?.lastAgents = [.opencode, .pi]

    add("claude:org-ultra/acct-alexw", .claude, plan: "Ultra", email: "alex@work.example", readAgo: 9 * hour, limits: [
      percent("weekly_all", "Weekly", left: 61, reset: 3 * day, window: 7 * day),
      percent("weekly_scoped:Fable", "Fable weekly", left: 96, reset: 3 * day, window: 7 * day, stops: false),
    ]) { $0.lastAgents = [.claudeCode] }

    add("openrouter:7c4a8d09ca3762af", .openrouter, key: "sk-or-v1-…8e1d", limits: [
      Limit(id: "credits", name: "Credits", unit: .money("USD"), left: 12.4, total: 20),
      Limit(id: "key_limit", name: "Key limit", unit: .money("USD"), left: 30, total: 50, resetsAt: now + 9 * day),
    ])
    hold("opencode:cred-openrouter", .opencode, .openrouter, "openrouter:7c4a8d09ca3762af")

    // Look-alikes: one email in two teams. The first is going too fast for its week.
    add("claude:org-studio/acct-alex", .claude, plan: "Team", email: "alex@studio.dev", team: "Studio", limits: [
      percent("session", "5-hour", left: 100, reset: nil, window: 5 * hour),
      percent("weekly_all", "Weekly", left: 30, reset: 4 * day, window: 7 * day),
    ]) { $0.lastUsedAt = now - 3 * hour }
    hold("claude-code:Claude Code-credentials-1a2b3c4d", .claudeCode, .claude, "claude:org-studio/acct-alex")
    add("claude:org-lab/acct-alex", .claude, plan: "Team", email: "alex@studio.dev", team: "Lab", limits: [
      percent("session", "5-hour", left: 64, reset: 4 * hour, window: 5 * hour),
      percent("weekly_all", "Weekly", left: 90, reset: 5 * day, window: 7 * day),
    ])
    hold("claude-code:Claude Code-credentials-5e6f7a8b", .claudeCode, .claude, "claude:org-lab/acct-alex")

    // Out: one just ran out (signed in to OpenCode), one stale and saved but not active, with add-on credits.
    add("chatgpt:acct-k7/user-k7", .chatgpt, plan: "Plus", email: "k7x2p9@privaterelay.appleid.com", limits: [
      percent("primary_window", "5-hour", left: 0, reset: hour + 20 * minute, window: 5 * hour),
      percent("secondary_window", "Weekly", left: 72, reset: 5 * day, window: 7 * day),
    ]) { $0.outSince = now - 2 * minute }
    hold("opencode:cred-openai", .opencode, .chatgpt, "chatgpt:acct-k7/user-k7")
    add("chatgpt:acct-pro/user-alex", .chatgpt, plan: "Pro", email: "alex@studio.dev", nickname: "Side project",
        readAgo: 9 * hour, limits: [
          percent("primary_window", "5-hour", left: 100, reset: nil, window: 5 * hour),
          percent("secondary_window", "Weekly", left: 0, reset: 4 * day, window: 7 * day),
          Limit(id: "credits", name: "Credits", unit: .credits, left: 250, stops: false, addOn: true),
        ]) { $0.outSince = now - 9 * hour }
    hold("opencode:cred-openai-pro", .opencode, .chatgpt, "chatgpt:acct-pro/user-alex", active: false)

    // Needs attention: a key refused twice while Pi runs, and a Claude Code login that can't be renewed.
    add("openrouter:a94a8fe5ccb19ba6", .openrouter, key: "sk-or-v1-…4f2a", readAgo: nil)
    hold("pi:openrouter", .pi, .openrouter, "openrouter:a94a8fe5ccb19ba6", rejection: .refused(2), transport: .failed,
         failures: 2, sessions: [42001])
    add("claude:org-z/acct-z", .claude, plan: "Pro", email: "sam@lab.example", readAgo: nil)
    hold("claude-code:Claude Code-credentials-9c0d1e2f", .claudeCode, .claude, "claude:org-z/acct-z",
         condition: .signInAgain, transport: nil)

    // No reading yet: each status a row can show.
    add("claude:~e3b0c44298fc1c14", .claude, readAgo: nil)
    hold("opencode:cred-anthropic", .opencode, .claude, "claude:~e3b0c44298fc1c14", transport: nil)
    add("claude:~2c26b46b68ffc68f", .claude, readAgo: nil)
    hold("claude-code:Claude Code-credentials-3a4b5c6d", .claudeCode, .claude, "claude:~2c26b46b68ffc68f",
         condition: .expired, rejection: .expired, transport: .failed)
    add("chatgpt:acct-x/user-x", .chatgpt, plan: "Plus", email: "jo@home.example", readAgo: nil)
    hold("pi:openai-codex", .pi, .chatgpt, "chatgpt:acct-x/user-x", transport: .offline)
    add("opencode-go:fcde2b2edba56bf4", .opencodeGo, key: "sk-…77aa", readAgo: nil)
    hold("opencode:cred-go-2", .opencode, .opencodeGo, "opencode-go:fcde2b2edba56bf4", transport: .failed)

    // Hidden: a spent key and an old Claude Pro, neither signed in anywhere now.
    add("openrouter:9f86d081884c7d65", .openrouter, key: "sk-or-v1-…b0c1", hidden: true, readAgo: 2 * day, limits: [
      Limit(id: "credits", name: "Credits", unit: .money("USD"), left: 7.5, total: 10),
    ]) { $0.lastAgents = [.pi] }
    add("claude:org-old/acct-old", .claude, plan: "Pro", email: "alex@old.example", hidden: true, readAgo: 3 * day,
        limits: [percent("weekly_all", "Weekly", left: 95, reset: 2 * day, window: 7 * day)]) {
      $0.lastAgents = [.claudeCode]
    }
    return state
  }

  static func empty() -> State {
    var state = State()
    state.installedAgents = [.claudeCode, .opencode]
    return state
  }

  static func checking(at now: Date) -> State {
    var state = State()
    state.installedAgents = [.claudeCode, .codex]
    state.firstScanAt = now
    for (id, provider, plan, agent, source) in [
      ("claude:org-max/acct-alex", Provider.claude, "Max", Agent.claudeCode, "claude-code:Claude Code-credentials"),
      ("chatgpt:acct-plus/user-alex", .chatgpt, "Plus", .codex, "codex"),
    ] {
      var account = Account(provider: provider)
      account.plan = plan
      account.email = "alex@studio.dev"
      state.accounts[id] = account
      state.logins[source] = LoginRecord(agent: agent, provider: provider, fingerprint: Secret.fingerprint(of: source),
                                         binding: .confirmed(id))
    }
    return state
  }
}
#endif
