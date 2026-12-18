import Darwin
import Foundation

/// The state file: one JSON file in Application Support, replaced atomically. A file that can't be read, or one in
/// another schema, is set aside under a dated name and never overwritten; one from a newer version is left alone and
/// the state lives in memory only.
nonisolated struct Store: Sendable {
  let url: URL
  /// False when the file on disk belongs to a newer version: nothing is saved over it.
  let writable: Bool

  static let defaultURL = Env.support.appending(path: "state.json")

  var fileStatus: String { !FileStamp.exists(url) ? "missing" : writable ? "ok" : "unreadable or newer" }

  /// Reads the state. `setAside` is false for the command while the app runs: the app's file is the app's to manage.
  static func load(_ url: URL = defaultURL, setAside: Bool = true, now: Date = Env.now()) -> (State, Store) {
    guard FileStamp.exists(url) else { return (State(), Store(url: url, writable: true)) }
    let data = try? Data(contentsOf: url)
    let schema = data.flatMap { JSON.object($0)?["schema"] }.flatMap(JSON.number).flatMap { Int(exactly: $0) }
    if let schema, schema > State.currentSchema { return (State(), Store(url: url, writable: false)) }
    if let data, schema == State.currentSchema, let state = try? decoder.decode(State.self, from: data) {
      return (state, Store(url: url, writable: true))
    }
    if let data, schema == 2, let legacy = try? decoder.decode(StateV2.self, from: data) {
      return (legacy.migrate(), Store(url: url, writable: true))
    }
    guard setAside else { return (State(), Store(url: url, writable: false)) }
    let aside = asideURL(for: url, at: now)
    guard (try? FileManager.default.moveItem(at: url, to: aside)) != nil else {
      return (State(), Store(url: url, writable: false))
    }
    return (State(), Store(url: url, writable: true))
  }

  func save(_ state: State) throws {
    guard writable else { return }
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Self.encoder.encode(state).write(to: url, options: .atomic)
  }

  static func asideURL(for url: URL, at now: Date) -> URL {
    let parts = Calendar(identifier: .gregorian).dateComponents(in: .current, from: now)
    let stamp = String(format: "%04d-%02d-%02d-%02d%02d%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0,
                       parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0)
    let folder = url.deletingLastPathComponent()
    let name = url.deletingPathExtension().lastPathComponent
    var candidate = folder.appending(path: "\(name)-\(stamp).json")
    var counter = 2
    while FileStamp.exists(candidate) {
      candidate = folder.appending(path: "\(name)-\(stamp)-\(counter).json")
      counter += 1
    }
    return candidate
  }

  // Dates keep their fractions: OpenCode Go's subscriptions are told apart to the second.
  static let encoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .custom { date, encoder in
      var container = encoder.singleValueContainer()
      try container.encode(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }
    return encoder
  }()

  static let decoder: JSONDecoder = {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .custom { decoder in
      let text = try decoder.singleValueContainer().decode(String.self)
      guard let date = JSON.date(text) else {
        throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not a date"))
      }
      return date
    }
    return decoder
  }()
}

/// Schema 2 reader for seamless upgrades from 0.2.x without losing settings, nicknames, hidden accounts or `madeConfig`.
private nonisolated struct StateV2: Decodable {
  struct Fetch: Decodable {
    var lastTry: Date?
    var lastReached: Date?
    var outcome: String?
    var failures = 0
    var pausedAt: Date?
    var pauseLength: TimeInterval?
  }

  struct Notices: Decodable {
    var outUntil: Date?
    var last: String?
  }

  struct AccountV2: Decodable {
    var provider: Provider
    var plan: String?
    var email: String?
    var team: String?
    var keyHint: String?
    var nickname: String?
    var hidden = false
    var reading: Reading?
    var history: [String: [Sample]] = [:]
    var fetch = Fetch()
    var identityCheckedAt: Date?
    var lastUsedAt: Date?
    var outSince: Date?
    var lastAgents: [Agent] = []
    var notices = Notices()
  }

  struct LoginV2: Decodable {
    var agent: Agent
    var provider: Provider
    var fingerprint: String
    var accountID: String
    var active = true
    var present = true
    var condition = LoginRecord.Condition.valid
    var refusals = 0
    var sessions: [Int32] = []
    var identityUnconfirmed = false
  }

  var settings = Settings()
  var accounts: [String: AccountV2] = [:]
  var logins: [String: LoginV2] = [:]
  var madeConfig: [Agent: Int] = [:]
  var installedAgents: [Agent] = []
  var firstScanAt: Date?

  func migrate() -> State {
    var state = State()
    state.settings = settings
    state.madeConfig = madeConfig
    state.installedAgents = installedAgents
    state.firstScanAt = firstScanAt
    for (id, old) in accounts {
      var account = Account(provider: old.provider)
      account.plan = old.plan
      account.email = old.email
      account.team = old.team
      account.keyHint = old.keyHint
      account.nickname = old.nickname
      account.hidden = old.hidden
      account.reading = old.reading
      account.history = old.history
      account.fetch = FetchState(lastReached: old.fetch.lastReached, pausedAt: old.fetch.pausedAt,
                                 pauseLength: old.fetch.pauseLength)
      account.identityCheckedAt = old.identityCheckedAt
      account.lastUsedAt = old.lastUsedAt
      account.outSince = old.outSince
      account.lastAgents = old.lastAgents
      account.notices.outUntil = old.notices.outUntil
      if let last = old.notices.last {
        if last.hasPrefix("early:") { account.notices.lastEarlyReset = last }
        else if last.hasPrefix("back:") { account.notices.lastBack = last }
        else if last.hasPrefix("attention:") { account.notices.lastAttention = last }
      }
      state.accounts[id] = account
    }
    let loginsPerAccount = Dictionary(grouping: logins.values, by: \.accountID).mapValues(\.count)
    for (source, old) in logins {
      let binding: LoginRecord.Binding =
        if old.accountID.contains(":~") { .placeholder(old.accountID) }
        else if old.identityUnconfirmed { .provisional(old.accountID) }
        else { .confirmed(old.accountID) }
      let record = LoginRecord(
        agent: old.agent, provider: old.provider, fingerprint: old.fingerprint, binding: binding,
        active: old.active, present: old.present, condition: old.condition, sessions: old.sessions)
      state.logins[source] = record

      var cred = state.credentials[record.credentialKey] ?? CredentialState()
      let fetch = accounts[old.accountID]?.fetch
      if old.refusals > cred.refusalCount { cred.rejection = .refused(old.refusals) }
      if let fetch {
        if let lastTry = fetch.lastTry { cred.lastTry = max(cred.lastTry ?? .distantPast, lastTry) }
        cred.failures = max(cred.failures, fetch.failures)
        switch fetch.outcome {
        case "ok": cred.transport = .ok
        case "offline": cred.transport = .offline
        case "paused": cred.transport = .paused
        case "expired":
          cred.transport = .failed
          if cred.rejection == .none, loginsPerAccount[old.accountID] == 1 { cred.rejection = .expired }
        case "refused", "failed": cred.transport = .failed
        default: break
        }
      }
      state.credentials[record.credentialKey] = cred
    }
    return state
  }
}

/// A `flock` on a file in Application Support, released when this is deallocated or the process ends.
/// `app.lock` is held while the app runs (a second copy exits; the command reads the app's saved state instead of
/// asking providers). `refresh.lock` lets one command at a time refresh; the rest wait and reuse its readings.
/// The holder writes its pid into the file, so a newcomer can tell which copy holds it.
nonisolated final class FileLock: Sendable {
  static let app = Env.support.appending(path: "app.lock")
  static let refresh = Env.support.appending(path: "refresh.lock")

  private let descriptor: Int32

  private init(holding descriptor: Int32) {
    self.descriptor = descriptor
    let pid = Array("\(getpid())\n".utf8)
    if ftruncate(descriptor, 0) == 0 { _ = pwrite(descriptor, pid, pid.count, 0) }
  }

  deinit { close(descriptor) }

  static func take(_ url: URL) -> FileLock? {
    guard let descriptor = open(url) else { return nil }
    guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
      close(descriptor)
      return nil
    }
    return FileLock(holding: descriptor)
  }

  @concurrent static func wait(_ url: URL) async -> FileLock? {
    guard let descriptor = open(url) else { return nil }
    while flock(descriptor, LOCK_EX) != 0 {
      guard errno == EINTR else {
        close(descriptor)
        return nil
      }
    }
    return FileLock(holding: descriptor)
  }

  static func isHeld(_ url: URL) -> Bool {
    guard FileStamp.exists(url), let descriptor = open(url) else { return false }
    defer { close(descriptor) }
    return flock(descriptor, LOCK_SH | LOCK_NB) != 0 && errno == EWOULDBLOCK
  }

  static func holder(_ url: URL) -> pid_t? {
    guard isHeld(url), let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
    return pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines))
  }

  private static func open(_ url: URL) -> Int32? {
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let descriptor = Darwin.open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
    return descriptor >= 0 ? descriptor : nil
  }
}
