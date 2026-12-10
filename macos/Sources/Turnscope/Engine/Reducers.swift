import Foundation

nonisolated struct NoticeEvent: Equatable, Sendable {
  /// In the order Settings › Notifications lists them.
  enum Kind: String, CaseIterable, Sendable { case earlyReset, back, attention }

  var kind: Kind
  var accountID: String
  var limitID: String?
  /// Never the same one twice: the same key is never posted again for the account.
  var key: String
}

/// The pure steps that change the state: a scan, a read, the clock. `State` in, `State` and notices out.
nonisolated extension State {
  static let historySpan: TimeInterval = 3600

  /// Takes in what a scan found. Returns the accounts whose token was renewed: they're read at once.
  mutating func apply(_ scan: Scan, at now: Date) -> Set<String> {
    installedAgents = scan.installed
    firstScanAt = firstScanAt ?? now
    var renewed: Set<String> = []
    var next: [String: LoginRecord] = [:]
    for login in scan.logins {
      let old = logins[login.source]
      let fingerprint = login.fingerprint
      let sameSecret = old?.fingerprint == fingerprint ? old : logins.values.first { $0.fingerprint == fingerprint }
      var unconfirmed = sameSecret?.identityUnconfirmed ?? false
      let accountID: String
      if login.provider.usesKeys, let known = sameSecret?.accountID {
        accountID = known  // a key folded into another subscription stays folded
      } else if let named = login.accountID {
        accountID = named
        unconfirmed = false
      } else if let known = sameSecret?.accountID {
        accountID = known
      } else if let previous = old?.accountID {
        // A new token in the same place is likely the same account, but only the provider can say so.
        accountID = previous
        unconfirmed = true
      } else {
        accountID = "\(login.provider.rawValue):~\(fingerprint)"
      }
      if let old, old.fingerprint != fingerprint {
        renewed.insert(accountID)
        if accounts[accountID]?.fetch.outcome == .expired || accounts[accountID]?.fetch.outcome == .refused {
          accounts[accountID]?.fetch.outcome = nil
          accounts[accountID]?.fetch.failures = 0
        }
      }
      next[login.source] = LoginRecord(
        agent: login.agent, provider: login.provider, fingerprint: fingerprint, accountID: accountID,
        active: login.active, present: true, condition: login.condition(at: now),
        refusals: old?.fingerprint == fingerprint ? old?.refusals ?? 0 : 0, sessions: login.sessions,
        identityUnconfirmed: unconfirmed)
      var account = accounts[accountID] ?? Account(provider: login.provider)
      account.email = account.email ?? login.email
      account.plan = account.plan ?? login.plan
      account.keyHint = account.keyHint ?? login.keyHint
      accounts[accountID] = account
    }
    // Antigravity shows its login only while it runs: closed, it's still signed in, just not readable.
    if var closed = logins["antigravity"], next["antigravity"] == nil, scan.installed.contains(.antigravity) {
      closed.present = false
      closed.sessions = []
      next["antigravity"] = closed
    }
    logins = next
    for (id, records) in Dictionary(grouping: logins.values, by: \.accountID) {
      let held = Set(records.map(\.agent))
      accounts[id]?.lastAgents = Agent.allCases.filter(held.contains)
    }
    accounts = accounts.filter { id, account in account.reading != nil || logins.values.contains { $0.accountID == id } }
    return renewed
  }

  /// Takes in one read of an account through one login. `notices` is false for the command, which never posts and
  /// so must leave the notice bookkeeping to the app.
  mutating func apply(
    _ result: Result<Fetched, Failure>, for accountID: String, via source: String, at now: Date, notices: Bool
  ) -> [NoticeEvent] {
    guard var account = accounts[accountID] else { return [] }
    account.fetch.lastTry = now
    var events: [NoticeEvent] = []
    switch result {
    case .success(let fetched):
      account.fetch = FetchState(lastTry: now, lastReached: now, outcome: .ok)
      logins[source]?.refusals = 0
      var id = accountID
      if let identity = fetched.identity {
        account.email = identity.email ?? account.email
        account.plan = identity.plan ?? account.plan
        if account.provider == .claude { account.team = identity.team }
        account.identityCheckedAt = now
        logins[source]?.identityUnconfirmed = false
        id = identity.accountID ?? id
      }
      if let subscription = fetched.subscription, let shared = sharedSubscription(subscription, besides: accountID) {
        id = shared
      }
      events = record(fetched.limits, in: &account, id: id, at: now)
      accounts[accountID] = account
      if id != accountID { fold(accountID, into: id) }
    case .failure(let failure):
      account.fetch.failures += 1
      switch failure {
      case .offline:
        account.fetch.outcome = .offline
      case .paused(let until):
        account.fetch.lastReached = now
        account.fetch.outcome = .paused
        account.fetch.failures -= 1
        account.fetch.pausedAt = now
        account.fetch.pauseLength = max(until.timeIntervalSince(now), 0)
      case .refused:
        account.fetch.lastReached = now
        account.fetch.outcome = .refused
        logins[source]?.refusals += 1
        // Refused for good (see `isRefused`), a login in use needs the person. Its sessions may start only after
        // that, so any later refusal says it too (`keep` posts it once).
        if let login = logins[source], login.isRefused, !login.sessions.isEmpty {
          events.append(NoticeEvent(kind: .attention, accountID: accountID, key: "attention:\(login.fingerprint)"))
        }
      case .expired:
        account.fetch.lastReached = now
        account.fetch.outcome = .expired
      case .failed:
        account.fetch.lastReached = now
        account.fetch.outcome = .failed
      }
      accounts[accountID] = account
    }
    return notices ? keep(events) : []
  }

  /// The "back" notices due at `now`, from a reading or because a reset passed: an account seen out is usable again.
  mutating func noticeBack(at now: Date) -> [NoticeEvent] {
    var events: [NoticeEvent] = []
    for (id, account) in accounts {
      guard let reading = account.reading else { continue }
      let outage = Snapshot.outage(reading.limits.map { Snapshot.standing($0, at: now) })
      if outage.out {
        if account.notices.outUntil == nil { accounts[id]?.notices.outUntil = outage.backAt ?? reading.at }
      } else if let until = account.notices.outUntil {
        accounts[id]?.notices.outUntil = nil
        events.append(NoticeEvent(kind: .back, accountID: id, key: "back:\(Int(until.timeIntervalSince1970))"))
      }
    }
    return keep(events)
  }

  /// A clock set back must not freeze anything: times recorded "in the future" happened now, and a pause keeps its
  /// length.
  mutating func settleClock(at now: Date) {
    func settle(_ date: inout Date?) { if let value = date, value > now { date = now } }
    settle(&firstScanAt)
    settle(&updateCheck.checkedAt)
    settle(&updateCheck.failedAt)
    for id in accounts.keys {
      guard var account = accounts[id] else { continue }
      let before = account
      if let at = account.reading?.at, at > now { account.reading?.at = now }
      for (limit, samples) in account.history where samples.contains(where: { $0.at > now }) {
        account.history[limit] = samples.map { Sample(at: min($0.at, now), left: $0.left) }
      }
      settle(&account.fetch.lastTry)
      settle(&account.fetch.lastReached)
      settle(&account.fetch.pausedAt)
      settle(&account.identityCheckedAt)
      settle(&account.lastUsedAt)
      settle(&account.outSince)
      if account != before { accounts[id] = account }
    }
  }

  // MARK: Steps

  private func record(_ limits: [Limit], in account: inout Account, id: String, at now: Date) -> [NoticeEvent] {
    var events: [NoticeEvent] = []
    let previous = account.reading
    let wasOut = previous.map { Snapshot.outage($0.limits.map { Snapshot.standing($0, at: now) }).out } ?? false
    var history: [String: [Sample]] = [:]
    for limit in limits {
      let old = previous?.limits.first { $0.id == limit.id }
      let standing = old.map { Snapshot.standing($0, at: now) }
      var samples = account.history[limit.id] ?? []
      // An early reset, a refill or a new window starts the pace measurement over.
      let newWindow = standing?.resetsAt.map { old in limit.resetsAt.map { abs($0.timeIntervalSince(old)) > 90 } ?? true }
        ?? false
      if standing == nil || newWindow || limit.left > (standing?.left ?? 0) + 1e-9 { samples = [] }
      if let old, let scheduled = old.resetsAt, old.unit == .percent, old.left <= 90, limit.left >= 99.5,
        scheduled.timeIntervalSince(now) >= 1800
      {
        events.append(NoticeEvent(kind: .earlyReset, accountID: id, limitID: limit.id,
                                  key: "early:\(limit.id):\(Int(scheduled.timeIntervalSince1970))"))
      }
      if let standing, limit.left < standing.left - 1e-9 { account.lastUsedAt = now }
      if samples.last?.left != limit.left { samples.append(Sample(at: now, left: limit.left)) }
      history[limit.id] = samples.filter { now.timeIntervalSince($0.at) <= Self.historySpan }
    }
    account.history = history
    let isOut = Snapshot.outage(limits).out
    if isOut, !wasOut { account.outSince = now }
    if !isOut { account.outSince = nil }
    account.reading = Reading(at: now, limits: limits)
    return events
  }

  /// Two OpenCode Go keys whose monthly limits reset at the same second are one subscription.
  private func sharedSubscription(_ reset: Date, besides id: String) -> String? {
    let second = reset.timeIntervalSince1970.rounded(.down)
    return accounts.filter { $0.key != id && $0.value.provider == .opencodeGo }.sorted { $0.key < $1.key }.first {
      $0.value.reading?.limits.first { $0.id == "monthly" }?.resetsAt?.timeIntervalSince1970.rounded(.down) == second
    }?.key
  }

  /// A placeholder (or a second key) becomes the account the provider named: its logins follow, and the person's own
  /// choices on an account that already existed win.
  private mutating func fold(_ from: String, into to: String) {
    guard let source = accounts.removeValue(forKey: from) else { return }
    var target = accounts[to] ?? source
    if accounts[to] != nil {
      target.nickname = target.nickname ?? source.nickname
      target.plan = source.plan ?? target.plan
      target.email = source.email ?? target.email
      target.team = source.team ?? target.team
      target.keyHint = target.keyHint ?? source.keyHint
      target.identityCheckedAt = source.identityCheckedAt ?? target.identityCheckedAt
      if let reading = source.reading, reading.at >= (target.reading?.at ?? .distantPast) {
        target.reading = reading
        target.history = source.history
        target.outSince = source.outSince
        target.fetch = source.fetch
      }
      target.lastUsedAt = [source.lastUsedAt, target.lastUsedAt].compactMap(\.self).max()
    }
    accounts[to] = target
    for (key, login) in logins where login.accountID == from { logins[key]?.accountID = to }
  }

  /// Hidden accounts never notify, and a key already posted for the account is never posted again.
  private mutating func keep(_ events: [NoticeEvent]) -> [NoticeEvent] {
    events.filter { event in
      guard let account = accounts[event.accountID], !account.hidden, account.notices.last != event.key else {
        return false
      }
      accounts[event.accountID]?.notices.last = event.key
      return settings[keyPath: Settings.notifies(event.kind)]
    }
  }
}

/// When each account is read (product.md "Refreshing").
nonisolated enum Schedule {
  static let inUse: TimeInterval = 60
  static let agentRunning: TimeInterval = 120
  static let idle: TimeInterval = 600
  /// Everything is at most this old while the panel is open.
  static let panelOpen: TimeInterval = 30
  /// What the command and the limits tool accept without the app: readings older than this are read again.
  static let command: TimeInterval = 60
  /// Claude's usage endpoint has a small budget per account that every open Claude Code session also spends.
  static let floor: TimeInterval = 300
  static let backoff: ClosedRange<TimeInterval> = 30...1800
  static let identityEvery: TimeInterval = 86400
  static let scanEvery: TimeInterval = 30

  /// When to read an account next, or nil when it shouldn't be read. `maxAge` tightens the interval (the open panel,
  /// the command); everything last tried before `readAllAfter` (wake, network back) is due at once. Backoff, a 429's
  /// pause and Claude's and Google AI's five-minute floor still apply.
  static func next(
    _ id: String, in state: State, at now: Date, maxAge: TimeInterval? = nil, readAllAfter: Date? = nil
  ) -> Date? {
    guard let account = state.accounts[id] else { return nil }
    let records = state.logins(of: id).map(\.record)
    guard let login = State.preferredLogin(records), login.present, login.condition == .valid,
      State.isListed(account, records),
      // A hidden login refused for good isn't asked again until it's shown or its agent renews it.
      !(account.hidden && login.isRefused)
    else { return nil }

    let fetch = account.fetch
    var next: Date
    if let lastTry = fetch.lastTry {
      if fetch.failures > 0 {
        let delay = backoff.lowerBound * pow(2, Double(min(fetch.failures - 1, 16)))
        next = lastTry + min(delay, backoff.upperBound)
      } else {
        next = lastTry + interval(account, records, in: state, at: now, maxAge: maxAge)
      }
      if let readAllAfter, lastTry < readAllAfter { next = min(next, readAllAfter) }
    } else {
      next = .distantPast
    }
    if let until = fetch.pausedUntil { next = max(next, until) }
    if account.provider == .claude || account.provider == .google, let reached = fetch.lastReached {
      next = max(next, reached + floor)
    }
    return next
  }

  static func checksIdentity(_ id: String, in state: State, via source: String, at now: Date) -> Bool {
    guard let account = state.accounts[id], account.provider == .claude || account.provider == .google else {
      return false
    }
    return id.contains(":~") || state.logins[source]?.identityUnconfirmed == true
      || account.identityCheckedAt.map { now.timeIntervalSince($0) >= identityEvery } ?? true
  }

  private static func interval(
    _ account: Account, _ records: [LoginRecord], in state: State, at now: Date, maxAge: TimeInterval?
  ) -> TimeInterval {
    let agents = Set(records.map(\.agent))
    let inUse = records.contains { !$0.sessions.isEmpty }
      || account.lastUsedAt.map { now.timeIntervalSince($0) < Snapshot.inUseFor } ?? false
    let running = state.logins.values.contains { agents.contains($0.agent) && !$0.sessions.isEmpty }
    let interval = account.hidden ? idle : inUse ? Self.inUse : running ? agentRunning : idle
    return min(interval, maxAge ?? interval)
  }
}
