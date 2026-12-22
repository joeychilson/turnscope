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

  /// Takes in what a scan found. New credentials start with no backoff or refusal history automatically.
  mutating func apply(_ scan: Scan, at now: Date) {
    installedAgents = scan.installed
    firstScanAt = firstScanAt ?? now
    var next: [String: LoginRecord] = [:]
    for login in scan.logins {
      let old = logins[login.source]
      let fingerprint = login.fingerprint
      let sameSecret = (old?.provider == login.provider && old?.fingerprint == fingerprint)
        ? old
        : logins.values.first { $0.provider == login.provider && $0.fingerprint == fingerprint }
      let binding: LoginRecord.Binding
      if login.provider.usesKeys, let known = sameSecret?.binding {
        binding = known  // a key folded into another subscription stays folded
      } else if let named = login.accountID {
        binding = .confirmed(named)
      } else if let known = sameSecret?.binding {
        binding = known
      } else if let previous = old, previous.provider == login.provider, !previous.binding.isPlaceholder {
        // A new token in the same slot is likely the same confirmed account, but only the provider can confirm it.
        binding = .provisional(previous.accountID)
      } else {
        binding = .placeholder("\(login.provider.rawValue):~\(fingerprint)")
      }
      let accountID = binding.accountID
      next[login.source] = LoginRecord(
        agent: login.agent, provider: login.provider, fingerprint: fingerprint, binding: binding,
        active: login.active, present: true, condition: login.condition(at: now), sessions: login.sessions)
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
    let liveCredentials = Set(logins.values.map(\.credentialKey))
    credentials = credentials.filter { liveCredentials.contains($0.key) }
    refreshLastAgents()
    pruneAccounts()
  }

  /// Takes in one read of an account through one login. `notices` is false for the command, which never posts and
  /// so must leave the notice bookkeeping to the app.
  mutating func apply(
    _ result: Result<Fetched, Failure>, for accountID: String, via source: String, at now: Date, notices: Bool
  ) -> [NoticeEvent] {
    guard let login = logins[source], login.accountID == accountID, accounts[accountID] != nil else { return [] }
    let credKey = login.credentialKey
    var cred = credentials[credKey] ?? CredentialState()
    cred.lastTry = now

    var effective = result
    // A provisional token on a confirmed account must be confirmed by the provider before its usage can land
    // (except `agy`, which has no identity endpoint).
    if case .success(let fetched) = result, login.binding.isProvisional, login.fingerprint != "agy",
      fetched.identity?.accountID == nil
    {
      effective = .failure(.failed)
    }

    var events: [NoticeEvent] = []
    switch effective {
    case .success(let fetched):
      credentials[credKey] = CredentialState(rejection: .none, lastTry: now, transport: .ok, failures: 0)

      // 1. Resolve the destination account ID before mutating any account.
      var targetID = accountID
      if let named = fetched.identity?.accountID {
        targetID = named
      } else if let subscription = fetched.subscription,
        let shared = sharedSubscription(subscription, besides: accountID)
      {
        targetID = shared
      }

      // 2. Reconcile accounts and logins: fold placeholders or shared OpenCode Go keys; rebind provisional mismatches
      // without touching the old confirmed account.
      if targetID != accountID {
        if login.binding.isPlaceholder || login.provider == .opencodeGo {
          fold(accountID, into: targetID)
        } else {
          rebind(provider: login.provider, fingerprint: login.fingerprint, to: targetID)
        }
      }
      if fetched.identity?.accountID != nil || (login.provider == .opencodeGo && targetID != accountID) {
        confirmLogins(provider: login.provider, fingerprint: login.fingerprint, as: targetID)
      }

      // 3. Apply metadata, rate-limit timestamp and limits directly to the destination account.
      var account = accounts[targetID] ?? Account(provider: login.provider)
      account.fetch = FetchState(lastReached: now)
      if let identity = fetched.identity {
        account.email = identity.email ?? account.email
        account.plan = identity.plan ?? account.plan
        if account.provider == .claude { account.team = identity.team }
        account.identityCheckedAt = now
      }
      events = record(fetched.limits, in: &account, id: targetID, at: now)
      accounts[targetID] = account

    case .failure(let failure):
      switch failure {
      case .offline: cred.transport = .offline
      case .paused: cred.transport = .paused
      case .refused:
        cred.transport = .failed
        cred.rejection = .refused(cred.refusalCount + 1)
      case .expired:
        cred.transport = .failed
        cred.rejection = .expired
      case .failed: cred.transport = .failed
      }
      if cred.transport != .paused { cred.failures += 1 }
      credentials[credKey] = cred
      count(failure, for: accountID, at: now)
    }
    return notices ? keep(events) : []
  }

  /// Takes in a read whose login was renewed, signed out or moved meanwhile. It says nothing about the login there now,
  /// but it spent an account's budget, and the numbers are that account's if the provider named it or `confirmed` says
  /// the login already was.
  mutating func applyLate(
    _ result: Result<Fetched, Failure>, for id: String, confirmed: Bool, at now: Date, notices: Bool
  ) -> [NoticeEvent] {
    switch result {
    case .failure(let failure):
      count(failure, for: id, at: now)
      return []
    case .success(let fetched):
      let named = fetched.identity?.accountID
      guard var account = accounts[named ?? id] else { return [] }
      account.fetch = FetchState(lastReached: now)
      let events = named != nil || confirmed ? record(fetched.limits, in: &account, id: named ?? id, at: now) : []
      accounts[named ?? id] = account
      return notices ? keep(events) : []
    }
  }

  /// The state-derived notices due for `snapshot`: an account seen out is usable again ("back"), or an account in
  /// `.needsAttention` with active sessions needs the person ("attention").
  mutating func reconcileNotices(for snapshot: Snapshot) -> [NoticeEvent] {
    var events: [NoticeEvent] = []
    for (id, account) in accounts {
      let row = snapshot.row(id)
      if let reading = account.reading {
        let outage = Snapshot.outage(reading.limits.map { Snapshot.standing($0, at: snapshot.at) })
        if outage.out {
          if account.notices.outUntil == nil { accounts[id]?.notices.outUntil = outage.backAt ?? reading.at }
        } else if let until = account.notices.outUntil {
          accounts[id]?.notices.outUntil = nil
          if row?.section != .needsAttention {
            events.append(NoticeEvent(kind: .back, accountID: id, key: "back:\(Int(until.timeIntervalSince1970))"))
          }
        }
      }
      if let row, row.section == .needsAttention, row.sessions > 0, let login = preferredLogin(of: id) {
        events.append(NoticeEvent(kind: .attention, accountID: id, key: "attention:\(login.fingerprint)"))
      }
    }
    return keep(events)
  }

  /// A clock set back must not freeze anything: times recorded "in the future" happened now, and a pause keeps its
  /// length.
  mutating func settleClock(at now: Date) {
    func settle(_ date: inout Date?) { if let value = date, value > now { date = now } }
    settle(&firstScanAt)
    for key in credentials.keys {
      if let lastTry = credentials[key]?.lastTry, lastTry > now { credentials[key]?.lastTry = now }
    }
    for id in accounts.keys {
      guard var account = accounts[id] else { continue }
      let before = account
      if let at = account.reading?.at, at > now { account.reading?.at = now }
      for (limit, samples) in account.history where samples.contains(where: { $0.at > now }) {
        account.history[limit] = samples.map { Sample(at: min($0.at, now), left: $0.left) }
      }
      settle(&account.fetch.lastReached)
      settle(&account.fetch.pausedAt)
      settle(&account.identityCheckedAt)
      settle(&account.lastUsedAt)
      settle(&account.outSince)
      if account != before { accounts[id] = account }
    }
  }

  // MARK: Steps

  /// Any answer spends the account's budget, whichever login asked.
  private mutating func count(_ failure: Failure, for id: String, at now: Date) {
    if failure == .offline { return }
    accounts[id]?.fetch.lastReached = now
    guard case .paused(let until) = failure else { return }
    accounts[id]?.fetch.pausedAt = now
    accounts[id]?.fetch.pauseLength = max(until.timeIntervalSince(now), 0)
  }

  private func record(_ limits: [Limit], in account: inout Account, id: String, at now: Date) -> [NoticeEvent] {
    var events: [NoticeEvent] = []
    let previous = account.reading
    let wasOut = previous.map { Snapshot.outage($0.limits.map { Snapshot.standing($0, at: now) }).out } ?? false
    var history: [String: [Sample]] = [:]
    for limit in limits {
      let old = previous?.limits.first { $0.id == limit.id }
      let standingOld = old.map { Snapshot.standing($0, at: now) }
      let current = Snapshot.standing(limit, at: now)
      var samples = account.history[limit.id] ?? []
      // An early reset, a refill, a passed reset or a new window starts the pace measurement over.
      let oldPassed = old != nil && standingOld?.resetsAt != old?.resetsAt
      let newWindow = oldPassed || (old?.resetsAt.map { oldReset in
        limit.resetsAt.map { abs($0.timeIntervalSince(oldReset)) > 90 } ?? true
      } ?? false)
      if standingOld == nil || newWindow || current.left > (standingOld?.left ?? 0) + 1e-9 { samples = [] }
      if let old, !old.rolling, !limit.rolling, let scheduled = old.resetsAt, old.unit == .percent, old.left <= 90,
        current.left >= 99.5, scheduled.timeIntervalSince(now) >= 1800
      {
        events.append(NoticeEvent(kind: .earlyReset, accountID: id, limitID: limit.id,
                                  key: "early:\(limit.id):\(Int(scheduled.timeIntervalSince1970))"))
      }
      if let standingOld, current.left < standingOld.left - 1e-9 { account.lastUsedAt = now }
      if current.resetsAt == limit.resetsAt, samples.last?.left != current.left {
        samples.append(Sample(at: now, left: current.left))
      }
      history[limit.id] = samples.filter { now.timeIntervalSince($0.at) <= Self.historySpan }
    }
    account.history = history
    let isOut = Snapshot.outage(limits.map { Snapshot.standing($0, at: now) }).out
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
  /// choices and existing reading/history on an account that already existed win.
  private mutating func fold(_ from: String, into to: String) {
    guard let source = accounts.removeValue(forKey: from) else { return }
    var target = accounts[to] ?? source
    if accounts[to] != nil {
      target.nickname = target.nickname ?? source.nickname
      target.plan = target.plan ?? source.plan
      target.email = target.email ?? source.email
      target.team = target.team ?? source.team
      target.keyHint = target.keyHint ?? source.keyHint
      target.identityCheckedAt = target.identityCheckedAt ?? source.identityCheckedAt
      if let reading = source.reading, reading.at > (target.reading?.at ?? .distantPast) {
        target.reading = reading
        target.history = source.history
        target.outSince = source.outSince
      }
      target.lastUsedAt = [source.lastUsedAt, target.lastUsedAt].compactMap(\.self).max()
    }
    accounts[to] = target
    for (key, login) in logins where login.accountID == from { logins[key]?.binding = .confirmed(to) }
    refreshLastAgents()
  }

  /// Moves every login carrying `(provider, fingerprint)` to `to` without modifying the account they left.
  private mutating func rebind(provider: Provider, fingerprint: String, to accountID: String) {
    for (key, login) in logins where login.provider == provider && login.fingerprint == fingerprint {
      logins[key]?.binding = .confirmed(accountID)
    }
    if accounts[accountID] == nil { accounts[accountID] = Account(provider: provider) }
    refreshLastAgents()
    pruneAccounts()
  }

  private mutating func confirmLogins(provider: Provider, fingerprint: String, as accountID: String) {
    for (key, login) in logins where login.provider == provider && login.fingerprint == fingerprint {
      logins[key]?.binding = .confirmed(accountID)
    }
  }

  private mutating func refreshLastAgents() {
    for (id, records) in Dictionary(grouping: logins.values, by: \.accountID) {
      let held = Set(records.map(\.agent))
      accounts[id]?.lastAgents = Agent.allCases.filter(held.contains)
    }
  }

  private mutating func pruneAccounts() {
    accounts = accounts.filter { id, account in account.reading != nil || logins.values.contains { $0.accountID == id } }
  }

  /// Hidden accounts never notify, and a key already posted for its kind is never posted again.
  private mutating func keep(_ events: [NoticeEvent]) -> [NoticeEvent] {
    events.filter { event in
      guard let account = accounts[event.accountID], !account.hidden, account.notices[event.kind] != event.key else {
        return false
      }
      accounts[event.accountID]?.notices[event.kind] = event.key
      return settings[keyPath: Settings.notifies(event.kind)]
    }
  }
}

/// Refresh intervals and floors for each account.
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
    guard let login = state.preferredLogin(records), login.present, state.isListed(account, records) else { return nil }
    let health = state.health(of: login)
    // Expired logins wait for the agent to renew; non-renewable signInAgain can't be fetched; hidden refused logins stop.
    guard login.condition == .valid, health != .expired, !(account.hidden && health.isRefused) else { return nil }

    let cred = state.credential(for: login)
    var next: Date
    if let lastTry = cred.lastTry {
      if cred.failures > 0 {
        let delay = backoff.lowerBound * pow(2, Double(min(cred.failures - 1, 16)))
        next = lastTry + min(delay, backoff.upperBound)
      } else {
        next = lastTry + interval(account, records, in: state, at: now, maxAge: maxAge)
      }
      if let readAllAfter, lastTry < readAllAfter { next = min(next, readAllAfter) }
    } else {
      next = .distantPast
    }
    if let until = account.fetch.pausedUntil { next = max(next, until) }
    if account.provider == .claude || account.provider == .google, let reached = account.fetch.lastReached {
      next = max(next, reached + floor)
    }
    return next
  }

  static func checksIdentity(_ id: String, in state: State, via source: String, at now: Date) -> Bool {
    guard let account = state.accounts[id], account.provider == .claude || account.provider == .google else {
      return false
    }
    let needsConfirm = state.logins[source].map { !$0.binding.isConfirmed } ?? false
    return needsConfirm || account.identityCheckedAt.map { now.timeIntervalSince($0) >= identityEvery } ?? true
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
