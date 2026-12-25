import Foundation

/// Everything Turnscope remembers, saved as one file (schema 3). Never a secret: logins appear only as fingerprints.
nonisolated struct State: Codable, Equatable, Sendable {
  static let currentSchema = 3

  var schema = State.currentSchema
  var settings = Settings()
  /// Keyed by account id (`claude:<org>/<account>`, `chatgpt:<account>/<user>`, `google:<email>`,
  /// `opencode-go:<fingerprint>`, `openrouter:<fingerprint>`, or a placeholder `<provider>:~<fingerprint>`).
  var accounts: [String: Account] = [:]
  /// Keyed by where the login was found (`claude-code:<service>`, `codex`, `opencode:<id>`, `pi:<integration>`,
  /// `antigravity`).
  var logins: [String: LoginRecord] = [:]
  /// Per-secret provider health and retry backoff, keyed by `"\(provider.rawValue):\(fingerprint)"`.
  var credentials: [String: CredentialState] = [:]
  /// How many levels of each agent's config turning the limits tool on created (`LimitsTool`), so turning it off
  /// removes exactly those.
  var madeConfig: [Agent: Int] = [:]
  /// Sorted, so the file's bytes don't change from one save to the next.
  var installedAgents: [Agent] = []
  var firstScanAt: Date?

  func logins(of accountID: String) -> [(source: String, record: LoginRecord)] {
    logins.filter { $0.value.accountID == accountID }.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
  }

  func credential(for login: LoginRecord) -> CredentialState {
    credentials[login.credentialKey] ?? CredentialState()
  }

  /// Effective usability of one login, combining local token expiry and provider responses.
  func health(of login: LoginRecord) -> LoginHealth {
    let cred = credential(for: login)
    if login.condition == .signInAgain { return .needsSignIn }
    if cred.isRefused(for: login.provider) { return login.provider.usesKeys ? .keyRefused : .needsSignIn }
    if login.condition == .expired || cred.rejection == .expired { return .expired }
    return .ok
  }
}

nonisolated struct Settings: Codable, Equatable, Sendable {
  enum MenuBar: String, Codable, Sendable { case allInUse = "all-in-use", mostUrgent = "most-urgent" }

  var menuBar = MenuBar.allInUse
  var notifyEarlyReset = true
  var notifyBack = true
  var notifyAttention = true
  var updateAutomatically = true

  /// The one switch for all three, which 0.2.3 and earlier set apart: on while any is, so theirs stay as they were.
  var notifies: Bool {
    get { notifyEarlyReset || notifyBack || notifyAttention }
    set { (notifyEarlyReset, notifyBack, notifyAttention) = (newValue, newValue, newValue) }
  }

  static func notifies(_ kind: NoticeEvent.Kind) -> WritableKeyPath<Settings, Bool> {
    switch kind {
    case .earlyReset: \.notifyEarlyReset
    case .back: \.notifyBack
    case .attention: \.notifyAttention
    }
  }
}

/// One subscription identity: a provider plus whoever the login belongs to.
nonisolated struct Account: Codable, Equatable, Sendable {
  var provider: Provider
  var plan: String?
  var email: String?
  /// The organisation's name, kept only for team plans.
  var team: String?
  var keyHint: String?
  var nickname: String?
  var hidden = false
  var reading: Reading?
  /// Change points of each limit in its current window, newest last, kept for an hour: the last-hour forecast.
  var history: [String: [Sample]] = [:]
  var fetch = FetchState()
  /// When the provider last confirmed plan and email (done at most daily).
  var identityCheckedAt: Date?
  /// When its numbers last went down: "in use" for 15 minutes, "used within the last day" for a long forecast.
  var lastUsedAt: Date?
  /// When it last ran out (set on the reading that found it out): the menu bar's five-minute rule.
  var outSince: Date?
  /// The agents that held it last, for "To switch" once it's signed in nowhere.
  var lastAgents: [Agent] = []
  var notices = NoticeMarks()

  init(provider: Provider) { self.provider = provider }
}

/// Where a login was found and what became of it. Fingerprints only.
nonisolated struct LoginRecord: Codable, Equatable, Sendable {
  /// How confidently this login is tied to an account.
  enum Binding: Codable, Equatable, Sendable {
    /// Self-declared (JWT, Claude UUID, key fingerprint) or verified by the provider.
    case confirmed(String)
    /// Temporary `<provider>:~<fingerprint>` account created before the provider names it; folds when confirmed.
    case placeholder(String)
    /// Renewed token in a source slot previously held by a confirmed account; rebinds on mismatch, never folds.
    case provisional(String)

    var accountID: String {
      switch self {
      case .confirmed(let id), .placeholder(let id), .provisional(let id): id
      }
    }

    var isConfirmed: Bool { if case .confirmed = self { true } else { false } }
    var isPlaceholder: Bool { if case .placeholder = self { true } else { false } }
    var isProvisional: Bool { if case .provisional = self { true } else { false } }
  }

  var agent: Agent
  var provider: Provider
  /// First 8 bytes of the secret's SHA-256: notices a renewed token without keeping it.
  var fingerprint: String
  var binding: Binding
  /// False for a login saved in the agent but not in use (an inactive OpenCode row).
  var active = true
  /// False while Antigravity is closed: still signed in, just not readable.
  var present = true
  var condition = Condition.valid
  /// Live sessions using this login, so the command can tell its caller's account while the app runs.
  var sessions: [Int32] = []

  var accountID: String { binding.accountID }
  var credentialKey: String { "\(provider.rawValue):\(fingerprint)" }

  enum Condition: String, Codable, Sendable {
    case valid
    /// Expired; the agent renews it the next time it's used.
    case expired
    case signInAgain = "sign-in-again"
  }
}

/// Effective usability of a login, ordered best first.
nonisolated enum LoginHealth: Int, Comparable, Sendable {
  case ok, expired, needsSignIn, keyRefused
  static func < (a: LoginHealth, b: LoginHealth) -> Bool { a.rawValue < b.rawValue }

  var isRefused: Bool { self == .needsSignIn || self == .keyRefused }
}

/// Per-secret provider health and retry backoff, keyed in `State.credentials` by `LoginRecord.credentialKey`.
nonisolated struct CredentialState: Codable, Equatable, Sendable {
  enum Rejection: Codable, Equatable, Sendable {
    case none
    case expired
    case refused(Int)
  }

  enum Transport: String, Codable, Sendable { case ok, offline, failed, paused }

  var rejection = Rejection.none
  var lastTry: Date?
  var transport: Transport?
  var failures = 0

  var refusalCount: Int {
    if case .refused(let count) = rejection { count } else { 0 }
  }

  /// Refused for good: a key the first time, as nothing renews it; a signed-in token the second, as one refusal can
  /// catch it mid-renewal.
  func isRefused(for provider: Provider) -> Bool {
    refusalCount >= (provider.usesKeys ? 1 : 2)
  }
}

/// Per-account provider throttling: survives token renewals for the same subscription.
nonisolated struct FetchState: Codable, Equatable, Sendable {
  /// The last attempt that reached the provider: Claude's and Google AI's five-minute floor counts from it.
  var lastReached: Date?
  /// A 429's pause, kept as start and length so a clock set back keeps its length.
  var pausedAt: Date?
  var pauseLength: TimeInterval?

  var pausedUntil: Date? { pausedAt.flatMap { at in pauseLength.map { at + $0 } } }
}

/// What's been notified, so the same notice never fires twice, even across restarts, clock jumps or other notice kinds.
nonisolated struct NoticeMarks: Codable, Equatable, Sendable {
  /// While out: when it's due back. Cleared once the account is usable again.
  var outUntil: Date?
  var lastEarlyReset: String?
  var lastBack: String?
  var lastAttention: String?

  subscript(kind: NoticeEvent.Kind) -> String? {
    get {
      switch kind {
      case .earlyReset: lastEarlyReset
      case .back: lastBack
      case .attention: lastAttention
      }
    }
    set {
      switch kind {
      case .earlyReset: lastEarlyReset = newValue
      case .back: lastBack = newValue
      case .attention: lastAttention = newValue
      }
    }
  }
}

/// One limit as its provider reported it: what's left, when it resets and how it counts toward the account.
nonisolated struct Limit: Codable, Equatable, Sendable {
  enum Unit: Codable, Equatable, Sendable {
    case percent
    /// An amount of money in an ISO currency ("USD").
    case money(String)
    /// A provider's own credits, which aren't money.
    case credits
  }

  /// Stable within its account across readings ("session", "primary", "gemini-weekly"): history and notices key on it.
  var id: String
  var name: String
  var unit: Unit = .percent
  /// Percent left (0–100) for `.percent`; the amount left otherwise.
  var left: Double
  /// The whole amount, for money with a cap ("$12.40 of $20.00"); nil when only a balance is known.
  var total: Double?
  var resetsAt: Date?
  /// The window's length when known: what pace is judged against. A rolling window has a length but no fixed start.
  var window: TimeInterval?
  /// A rolling window refills continuously, so its reset only matters once it's out.
  var rolling = false
  /// At 0, the account can't be used (per pool: Google AI's pools stop it only together).
  var stops = true
  /// Add-on credits never lead and never make an account urgent.
  var addOn = false
  /// Limits sharing a pool stop the account together with the other pools ("Gemini", "Claude/GPT").
  var pool: String?
  /// The provider's smallest step: 1 point, or 0.1 when it reports decimals.
  var step: Double = 1

  /// What's left as a share of the whole (0–1); a balance with no cap counts as full.
  var share: Double {
    switch unit {
    case .percent: left / 100
    case .money, .credits: total.map { $0 > 0 ? min(max(left / $0, 0), 1) : 0 } ?? (left > 0 ? 1 : 0)
    }
  }

  /// Nothing left. Money is spent below half a cent.
  var isEmpty: Bool {
    switch unit {
    case .percent: left <= 0
    case .money, .credits: left < 0.005
    }
  }
}

nonisolated struct Reading: Codable, Equatable, Sendable {
  var at: Date
  var limits: [Limit]
}

nonisolated struct Sample: Codable, Equatable, Sendable {
  var at: Date
  var left: Double
}

nonisolated enum Provider: String, Codable, CaseIterable, Sendable {
  case claude, chatgpt, google, opencodeGo = "opencode-go", openrouter

  var name: String {
    switch self {
    case .claude: "Claude"
    case .chatgpt: "ChatGPT"
    case .google: "Google AI"
    case .opencodeGo: "OpenCode Go"
    case .openrouter: "OpenRouter"
    }
  }

  /// Read with an API key, which nothing renews, rather than a signed-in token.
  var usesKeys: Bool { self == .opencodeGo || self == .openrouter }
}

nonisolated enum Agent: String, Codable, CaseIterable, Sendable {
  case claudeCode = "claude-code", codex, opencode, pi, antigravity

  var name: String {
    switch self {
    case .claudeCode: "Claude Code"
    case .codex: "Codex"
    case .opencode: "OpenCode"
    case .pi: "Pi"
    case .antigravity: "Antigravity"
    }
  }

  var signIn: String {
    switch self {
    case .claudeCode: "Run /login in Claude Code"
    case .codex: "Run codex login"
    case .opencode: "Run opencode auth login"
    case .pi: "Run /login in Pi"
    case .antigravity: "Sign in from Antigravity"
    }
  }
}

// Keyed by agent in the state file as a JSON object rather than an alternating array.
nonisolated extension Agent: CodingKeyRepresentable {}
