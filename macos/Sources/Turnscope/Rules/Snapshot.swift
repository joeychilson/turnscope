import Foundation

/// Everything the panel, menu bar, command and limits tool show, derived from the state at one moment. A pure function
/// of state and time, computed once per state change or clock minute; words for it come from `Wording`.
nonisolated struct Snapshot: Equatable, Sendable {
  var at: Date
  /// Non-empty sections in panel order, the hidden accounts last.
  var sections: [Section]
  var menuBar: MenuBar
  /// The newest reading of a shown account: the footer's "Updated 5m ago".
  var newestReadingAt: Date?
  var installedAgents: [Agent]

  var rows: [Row] { sections.flatMap(\.rows) }
  var shownRows: [Row] { rows.filter { !$0.hidden } }
  var hiddenCount: Int { sections.first { $0.kind == .hidden }?.rows.count ?? 0 }
  func row(_ id: String) -> Row? { rows.first { $0.id == id } }
}

nonisolated struct Section: Equatable, Sendable, Identifiable {
  /// In panel order.
  enum Kind: String, CaseIterable, Sendable {
    case inUse = "in-use"
    case ready
    case out
    /// No reading yet; under no caption when it's all there is.
    case pending
    case needsAttention = "needs-attention"
    case hidden
  }

  var kind: Kind
  var rows: [Row]
  /// A Ready or Out section longer than five shows its first four, then "N more", so a fold never holds just one.
  var foldAfter: Int? { (kind == .ready || kind == .out) && rows.count > 5 ? 4 : nil }
  /// The rows always shown, then the rows behind the fold ("N more"); the hidden accounts are all behind "N hidden".
  var unfolded: [Row] { kind == .hidden ? [] : Array(rows.prefix(foldAfter ?? rows.count)) }
  var folded: [Row] { kind == .hidden ? rows : Array(rows.dropFirst(foldAfter ?? rows.count)) }
  var id: Kind { kind }
}

/// How urgent an account or a limit is; ordered most urgent first.
nonisolated enum Urgency: Int, Comparable, Sendable {
  case out, low, ok
  static func < (a: Urgency, b: Urgency) -> Bool { a.rawValue < b.rawValue }
}

/// What a row says instead of a number, and what needs the person.
nonisolated enum Status: Equatable, Sendable {
  case checking
  case waitingForNetwork
  /// The agent's token expired; it renews it the next time it's used.
  case loadsNextTime(Agent)
  case noReading
  /// Needs attention: the agent can't renew the login, or the provider refused it for good (`isRefused`).
  case signInAgain(Agent)
  case keyRefused(Agent)

  var needsAttention: Bool {
    switch self {
    case .signInAgain, .keyRefused: true
    default: false
    }
  }
}

/// Where an account is signed in, for the "Signed in" fact.
nonisolated enum Presence: Equatable, Sendable {
  case agents([Agent])
  /// Saved in these agents but not the one they use.
  case saved([Agent])
  /// Antigravity shows its login only while it runs, so a closed Antigravity is not a sign-out.
  case notRunning(Agent)
  case nowhere
}

nonisolated struct Row: Equatable, Sendable, Identifiable {
  var id: String
  var provider: Provider
  /// The provider plus the plan when known ("Claude Max").
  var title: String
  var plan: String?
  var nickname: String?
  /// What tells look-alikes apart where there's no row to open (command, limits tool, notifications): the nickname,
  /// or, when another shown account has the same title, the email, team, agents or key hint. Nil otherwise.
  var who: String?
  var section: Section.Kind
  var hidden: Bool
  var urgency: Urgency
  /// Shown instead of a number, or (needing attention) instead of the headline.
  var status: Status?
  var limits: [LimitRow]
  /// Index into `limits` of the limit the row leads with.
  var headline: Int?
  var readingAt: Date?
  var stale: Bool
  var inUse: Bool
  var backAt: Date?
  var outSince: Date?
  var sessions: Int
  var presence: Presence
  /// The agent to sign in with, when it's signed in nowhere.
  var switchWith: Agent?
  var email: String?
  var team: String?
  var keyHint: String?
  /// One email in two teams: the team is shown too.
  var showTeam: Bool
  var pausedUntil: Date?

  var headlineLimit: LimitRow? { headline.map { limits[$0] } }
  var isOut: Bool { urgency == .out }
}

nonisolated struct LimitRow: Equatable, Sendable {
  var limit: Limit
  var share: Double
  /// The share of the window's time still to come: the bar's tick.
  var timeShare: Double?
  /// Share left over time left; below 0.9 is too fast.
  var pace: Double?
  var forecast: Pace.Forecast?
  /// Too fast on an account in use: "Over pace".
  var overPace: Bool
  var urgency: Urgency

  var isFull: Bool { limit.unit == .percent ? limit.left >= 100 : limit.total.map { limit.left >= $0 } ?? false }
}

nonisolated struct MenuBar: Equatable, Sendable {
  var rows: [Row]
  /// In-use accounts that didn't fit: the trailing "+N".
  var more: Int
}

nonisolated extension Snapshot {
  static let inUseFor: TimeInterval = 15 * 60
  static let staleInUse: TimeInterval = 10 * 60
  static let staleIdle: TimeInterval = 6 * 3600
  /// An out account makes room in the menu bar this long after running out.
  static let outMakesRoom: TimeInterval = 5 * 60

  init(of state: State, at now: Date) {
    var rows = state.accounts.compactMap { Self.row($0.key, $0.value, state, now) }
    Self.tellApart(&rows)
    let bySection = Dictionary(grouping: rows, by: \.section)
    sections = Section.Kind.allCases.compactMap { kind in
      bySection[kind].map { Section(kind: kind, rows: $0.sorted(by: Self.order(kind))) }
    }
    at = now
    installedAgents = state.installedAgents
    newestReadingAt = rows.filter { !$0.hidden }.compactMap(\.readingAt).max()
    menuBar = Self.menuBar(sections.first { $0.kind == .inUse }?.rows ?? [], state.settings.menuBar, now)
  }

  private static func row(_ id: String, _ account: Account, _ state: State, _ now: Date) -> Row? {
    let logins = state.logins(of: id).map(\.record)
    guard state.isListed(account, logins) else { return nil }

    let sessions = Set(logins.flatMap(\.sessions)).count
    let usedRecently = account.lastUsedAt.map { now.timeIntervalSince($0) < inUseFor } ?? false
    let inUse = sessions > 0 || usedRecently
    let usedWithinDay = sessions > 0 || account.lastUsedAt.map { now.timeIntervalSince($0) < 86400 } ?? false

    var limits = account.reading.map { reading in
      reading.limits.map { limit($0, history: account.history[$0.id] ?? [], readingAt: reading.at, now: now,
                                 inUse: inUse, usedWithinDay: usedWithinDay) }
    } ?? []
    let (out, backAt, stopping) = outage(limits.map(\.limit))
    for index in limits.indices where limits[index].limit.isEmpty {
      // An empty limit that doesn't stop the account (another pool works, or a per-model limit) is running low.
      limits[index].urgency = out && limits[index].limit.stops ? .out : .low
    }
    let headline = out ? stopping : lead(limits)
    let urgency: Urgency = out ? .out : limits.contains { !$0.limit.addOn && $0.urgency == .low } ? .low : .ok

    let status = status(account, logins, in: state)
    let section: Section.Kind =
      if account.hidden { .hidden }
      else if status?.needsAttention == true { .needsAttention }
      else if account.reading == nil { .pending }
      else if inUse { .inUse }
      else if out { .out }
      else { .ready }

    let readingAt = account.reading?.at
    let stale = readingAt.map { now.timeIntervalSince($0) > (inUse ? staleInUse : staleIdle) } ?? false
    let team = account.team
    let showTeam = team != nil && account.email.map { email in
      state.accounts.contains { $0.key != id && $0.value.email == email && $0.value.provider == account.provider }
    } ?? false
    let presence = presence(logins)

    return Row(
      id: id, provider: account.provider, title: title(account), plan: account.plan, nickname: account.nickname,
      who: account.nickname,
      section: section, hidden: account.hidden, urgency: urgency,
      status: status?.needsAttention == true || account.reading == nil ? status : nil,
      limits: limits, headline: headline, readingAt: readingAt, stale: stale, inUse: inUse,
      backAt: out ? backAt : nil, outSince: out ? account.outSince : nil, sessions: sessions, presence: presence,
      switchWith: presence == .nowhere ? account.lastAgents.first ?? defaultAgent(account.provider) : nil,
      email: account.email, team: team, keyHint: account.keyHint, showTeam: showTeam,
      pausedUntil: account.fetch.pausedUntil.flatMap { $0 > now ? $0 : nil })
  }

  static func title(_ account: Account) -> String {
    account.plan.map { "\(account.provider.name) \($0)" } ?? account.provider.name
  }

  private static func limit(
    _ reported: Limit, history: [Sample], readingAt: Date, now: Date, inUse: Bool, usedWithinDay: Bool
  ) -> LimitRow {
    let limit = standing(reported, at: now)
    let history = limit.resetsAt == reported.resetsAt ? history : []
    let timeShare = Pace.timeShare(limit, at: now)
    let pace = Pace.ratio(share: limit.share, timeShare: timeShare)
    let forecast = Pace.lastHour(limit, history: history, readingAt: readingAt, now: now)
      ?? Pace.wholeWindow(limit, readingAt: readingAt, now: now, usedWithinDay: usedWithinDay)
    let low = Pace.isLow(share: limit.share, ratio: pace, forecast: forecast, now: now)
    return LimitRow(
      limit: limit, share: limit.share, timeShare: timeShare, pace: pace, forecast: forecast,
      overPace: inUse && (pace ?? .infinity) < Pace.tooFast, urgency: low ? .low : .ok)
  }

  /// Out when every pool has an empty limit that stops the account (limits outside a pool form one pool). It's back
  /// when the first pool is: that pool's latest reset among its empty limits, which is also the headline.
  /// Takes limits as they stand at `now` (see `standing`).
  static func outage(_ limits: [Limit]) -> (out: Bool, backAt: Date?, headline: Int?) {
    let pools = Dictionary(grouping: limits.indices.filter { limits[$0].stops }) { limits[$0].pool ?? "" }
    guard !pools.isEmpty else { return (false, nil, nil) }
    var back: (at: Date?, index: Int)?
    for key in pools.keys.sorted() {
      let members = pools[key]!
      let empty = members.filter { limits[$0].isEmpty }
      guard let last = empty.max(by: { (limits[$0].resetsAt ?? .distantFuture) < (limits[$1].resetsAt ?? .distantFuture) })
      else { return (false, nil, nil) }
      let at = limits[last].resetsAt
      if back == nil || (at ?? .distantFuture) < (back?.at ?? .distantFuture) { back = (at, last) }
    }
    return (true, back?.at, back?.index)
  }

  /// A limit as it stands at `now`: a window whose reset has passed is full again, whether or not it has been re-read.
  static func standing(_ limit: Limit, at now: Date) -> Limit {
    guard limit.resetsAt.map({ $0 <= now }) == true else { return limit }
    var full = limit
    full.left = limit.unit == .percent ? 100 : limit.total ?? limit.left
    full.resetsAt = nil
    return full
  }

  /// The running-low limit that runs out soonest (then least left); otherwise the one with least left, where a limit
  /// that stops the account beats one that doesn't and the sooner reset wins a tie. Add-on credits never lead.
  private static func lead(_ limits: [LimitRow]) -> Int? {
    let candidates = limits.indices.filter { !limits[$0].limit.addOn }
    let low = candidates.filter { limits[$0].urgency == .low }
    if let index = low.min(by: { a, b in
      let (x, y) = (limits[a], limits[b])
      let (p, q) = (x.forecast?.at ?? .distantFuture, y.forecast?.at ?? .distantFuture)
      return p != q ? p < q : x.share < y.share
    }) { return index }
    return candidates.min { a, b in
      let (x, y) = (limits[a], limits[b])
      if x.limit.stops != y.limit.stops { return x.limit.stops }
      let (p, q) = (Int((x.share * 100).rounded()), Int((y.share * 100).rounded()))
      if p != q { return p < q }
      return (x.limit.resetsAt ?? .distantFuture) < (y.limit.resetsAt ?? .distantFuture)
    }
  }

  /// What a row says about its login, judged on the login Turnscope reads with.
  private static func status(_ account: Account, _ logins: [LoginRecord], in state: State) -> Status? {
    guard let login = state.preferredLogin(logins) else { return .noReading }
    let health = state.health(of: login)
    if login.active && login.present {
      switch health {
      case .keyRefused: return .keyRefused(login.agent)
      case .needsSignIn: return .signInAgain(login.agent)
      case .expired: return .loadsNextTime(login.agent)
      case .ok: break
      }
    } else if health == .expired {
      return .loadsNextTime(login.agent)
    }
    return switch state.credential(for: login).transport {
    case nil: .checking
    case .offline: .waitingForNetwork
    default: .noReading
    }
  }

  private static func presence(_ logins: [LoginRecord]) -> Presence {
    let signedIn = agents(logins.filter { $0.active && $0.present })
    if !signedIn.isEmpty { return .agents(signedIn) }
    if let closed = logins.first(where: { !$0.present }) { return .notRunning(closed.agent) }
    let saved = agents(logins)
    return saved.isEmpty ? .nowhere : .saved(saved)
  }

  private static func agents(_ logins: [LoginRecord]) -> [Agent] {
    let held = Set(logins.map(\.agent))
    return Agent.allCases.filter(held.contains)
  }

  static func defaultAgent(_ provider: Provider) -> Agent {
    switch provider {
    case .claude: .claudeCode
    case .chatgpt: .codex
    case .google: .antigravity
    case .opencodeGo, .openrouter: .opencode
    }
  }

  /// `who` for shown accounts whose titles collide and that have no nickname: the email unless another shares it,
  /// then the team; for keys, the agents holding them unless another key sits in the same ones, then the key's hint.
  private static func tellApart(_ rows: inout [Row]) {
    let shown = rows.indices.filter { !rows[$0].hidden }
    for members in Dictionary(grouping: shown, by: { rows[$0].title }).values where members.count > 1 {
      for index in members where rows[index].nickname == nil {
        let row = rows[index]
        let others = members.filter { $0 != index }.map { rows[$0] }
        if let email = row.email {
          rows[index].who = others.contains { $0.email == email } ? row.team ?? email : email
        } else if case .agents(let held) = row.presence, !others.contains(where: { $0.presence == row.presence }) {
          rows[index].who = held.map(\.name).joined(separator: ", ")
        } else {
          rows[index].who = row.keyHint ?? row.team
        }
      }
    }
  }

  /// In use: most urgent first, then least left. Ready: most left first. Out: soonest back first. The rest: by
  /// provider, then title, then email or key. The fixed order settles every tie.
  private static func order(_ kind: Section.Kind) -> (Row, Row) -> Bool {
    { a, b in
      let (x, y) = (a.headlineLimit?.share ?? 1, b.headlineLimit?.share ?? 1)
      switch kind {
      case .inUse where a.urgency != b.urgency: return a.urgency < b.urgency
      case .inUse where x != y: return x < y
      case .ready where x != y: return x > y
      case .out where a.backAt != b.backAt: return (a.backAt ?? .distantFuture) < (b.backAt ?? .distantFuture)
      default: return fixedOrder(a, b)
      }
    }
  }

  static func fixedOrder(_ a: Row, _ b: Row) -> Bool {
    let (p, q) = (Provider.allCases.firstIndex(of: a.provider)!, Provider.allCases.firstIndex(of: b.provider)!)
    if p != q { return p < q }
    if a.title != b.title { return a.title < b.title }
    let (x, y) = (a.email ?? a.keyHint ?? "", b.email ?? b.keyHint ?? "")
    return x != y ? x < y : a.id < b.id
  }

  /// The accounts in use: out first (soonest back), then running low, then healthy, each lowest first. Five minutes
  /// after running out, an out account makes room for in-use accounts that still work; if none works, it stays.
  private static func menuBar(_ inUse: [Row], _ style: Settings.MenuBar, _ now: Date) -> MenuBar {
    let anyWorks = inUse.contains { !$0.isOut }
    let candidates = inUse.filter { row in
      !(anyWorks && row.isOut && row.outSince.map { now.timeIntervalSince($0) >= outMakesRoom } ?? false)
    }
    let ordered = candidates.sorted { a, b in
      if a.urgency != b.urgency { return a.urgency < b.urgency }
      if a.isOut, a.backAt != b.backAt { return (a.backAt ?? .distantFuture) < (b.backAt ?? .distantFuture) }
      let (x, y) = (a.headlineLimit?.share ?? 1, b.headlineLimit?.share ?? 1)
      return x != y ? x < y : fixedOrder(a, b)
    }
    let shown = style == .allInUse ? 3 : 1
    return MenuBar(rows: Array(ordered.prefix(shown)), more: max(ordered.count - shown, 0))
  }
}

nonisolated extension State {
  /// Listed while it has a reading or a login that's in use or still worth trying. An account that never produced a
  /// reading disappears once no agent holds it, and so does one whose only logins are saved but unused and were
  /// refused or expired: there's nothing to show or fix.
  func isListed(_ account: Account, _ logins: [LoginRecord]) -> Bool {
    account.reading != nil || logins.contains {
      $0.active || (health(of: $0) == .ok && credential(for: $0).refusalCount == 0)
    }
  }

  /// The login Turnscope reads an account with: in use and present first, then healthier, then fewest refusals, then
  /// running sessions.
  func preferredLogin(_ logins: [LoginRecord]) -> LoginRecord? { logins.min(by: prefers) }

  func preferredLogin(of id: String) -> LoginRecord? {
    preferredSource(of: id).flatMap { logins[$0] }
  }

  func preferredSource(of id: String) -> String? {
    logins(of: id).min { prefers($0.record, $1.record) }?.source
  }

  private func prefers(_ a: LoginRecord, _ b: LoginRecord) -> Bool {
    if (a.active && a.present) != (b.active && b.present) { return a.active && a.present }
    let (ah, bh) = (health(of: a), health(of: b))
    if ah != bh { return ah < bh }
    let (ac, bc) = (credential(for: a), credential(for: b))
    if ac.refusalCount != bc.refusalCount { return ac.refusalCount < bc.refusalCount }
    // Give a fresh, untried provisional token one turn to confirm its account instead of starving behind another agent.
    let (aProbe, bProbe) = (a.binding.isProvisional && ac.lastTry == nil, b.binding.isProvisional && bc.lastTry == nil)
    if aProbe != bProbe { return aProbe }
    return !a.sessions.isEmpty && b.sessions.isEmpty
  }
}

/// How fast a limit is going, and when it runs out at that pace.
nonisolated enum Pace {
  /// Pace below this is too fast ("Over pace"); above `slow` is slow.
  static let tooFast = 0.9
  static let slow = 1.1
  /// At or under this share left, going faster than the clock is running low.
  static let lowShare = 0.15
  static let lowHorizon: TimeInterval = 6 * 3600

  /// A run-out time worth saying. `rough` ones come from the window's average pace and are said to the nearest hour of
  /// the person's own clock (rounded where it's worded, since that depends on the time zone).
  struct Forecast: Equatable, Sendable {
    var at: Date
    var rough: Bool
  }

  /// The share of the window's time still to come (0–1): the bar's tick. Nil without a fixed clock.
  static func timeShare(_ limit: Limit, at now: Date) -> Double? {
    guard !limit.rolling, let window = limit.window, window > 0, let reset = limit.resetsAt else { return nil }
    return min(max(reset.timeIntervalSince(now) / window, 0), 1)
  }

  /// Share left over share of time left: below 1 it's going faster than the clock.
  static func ratio(share: Double, timeShare: Double?) -> Double? {
    guard let timeShare else { return nil }
    guard timeShare > 0 else { return share > 0 ? .infinity : 1 }
    return share / timeShare
  }

  /// From the last hour of readings: they must span 20 minutes, still be falling in their second half and have dropped
  /// three of the provider's steps. Said only when it runs out at least 5 minutes before the reset and within 6 hours.
  static func lastHour(_ limit: Limit, history: [Sample], readingAt: Date, now: Date) -> Forecast? {
    guard !limit.isEmpty else { return nil }
    let windowStart = limit.window.flatMap { window in limit.resetsAt.map { $0 - window } } ?? .distantPast
    let since = max(now - 3600, windowStart)
    var points = history.filter { $0.at >= since && $0.at <= readingAt }
    if points.last?.at != readingAt { points.append(Sample(at: readingAt, left: limit.left)) }
    guard let first = points.first, let last = points.last else { return nil }
    let span = last.at.timeIntervalSince(first.at)
    let drop = first.left - last.left
    guard span >= 20 * 60, drop >= 3 * limit.step - 1e-9 else { return nil }
    let middle = first.at + span / 2
    let atMiddle = points.last { $0.at <= middle }?.left ?? first.left
    guard last.left < atMiddle else { return nil }
    let runsOut = readingAt + last.left / (drop / span)
    guard runsOut > now, runsOut.timeIntervalSince(now) <= lowHorizon else { return nil }
    if let reset = limit.resetsAt, runsOut > reset - 5 * 60 { return nil }
    return Forecast(at: roundedToMinute(runsOut), rough: false)
  }

  /// From the window's own average pace since it began. Said only when the account is over pace, the window is a day
  /// old (a week, for windows longer than a week), the account was used within the last day, and even three quarters
  /// of that pace would run it out before the reset.
  static func wholeWindow(_ limit: Limit, readingAt: Date, now: Date, usedWithinDay: Bool) -> Forecast? {
    guard usedWithinDay, !limit.isEmpty, limit.unit == .percent, !limit.rolling,
      let window = limit.window, let reset = limit.resetsAt,
      let pace = ratio(share: limit.share, timeShare: timeShare(limit, at: now)), pace < tooFast
    else { return nil }
    let age = readingAt.timeIntervalSince(reset - window)
    guard age >= (window > 7 * 86400 ? 7 * 86400 : 86400) else { return nil }
    let rate = (100 - limit.left) / age
    guard rate > 0, readingAt + limit.left / (rate * 0.75) < reset else { return nil }
    let runsOut = readingAt + limit.left / rate
    guard runsOut > now else { return nil }
    return Forecast(at: runsOut, rough: true)
  }

  /// Running low (amber): runs out within six hours (by either forecast), or 15% or less left while going faster than
  /// the clock (or with no clock). A run-out days away is said, but never called running low (the person's decision,
  /// 2026-12-07).
  static func isLow(share: Double, ratio: Double?, forecast: Forecast?, now: Date) -> Bool {
    if let forecast, forecast.at.timeIntervalSince(now) <= lowHorizon { return true }
    return share <= lowShare && (ratio.map { $0 < 1 } ?? true)
  }

  private static func roundedToMinute(_ date: Date) -> Date {
    Date(timeIntervalSinceReferenceDate: (date.timeIntervalSinceReferenceDate / 60).rounded() * 60)
  }
}
