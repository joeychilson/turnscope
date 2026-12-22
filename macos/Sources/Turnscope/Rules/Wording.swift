import Foundation

/// Every word Turnscope shows, built in one place so the panel, menu bar, command, limits tool and notifications agree.
/// Clock times follow the person's locale and time zone; tests pass their own.
nonisolated struct Wording: Sendable {
  let locale: Locale
  let timeZone: TimeZone
  private let calendar: Calendar
  /// Whether "11 PM" can stand for "11:00 PM": not where the hour alone is a bare number, which would read as a date.
  /// Nil for `.autoupdatingCurrent`, so switching 12h/24h or locale in System Settings takes effect while running.
  private let fixedDropsWholeMinutes: Bool?

  static let current = Wording(locale: .autoupdatingCurrent, timeZone: .autoupdatingCurrent, autoupdating: true)

  init(locale: Locale, timeZone: TimeZone) {
    self.init(locale: locale, timeZone: timeZone, autoupdating: false)
  }

  private init(locale: Locale, timeZone: TimeZone, autoupdating: Bool) {
    self.locale = locale
    self.timeZone = timeZone
    var calendar = Calendar(identifier: .gregorian)
    calendar.locale = locale
    calendar.timeZone = timeZone
    self.calendar = calendar
    fixedDropsWholeMinutes = autoupdating ? nil : Self.canDropWholeMinutes(locale: locale, calendar: calendar,
                                                                           timeZone: timeZone)
  }

  // MARK: Rows

  /// The big number: the headline limit's percent left, or its amount for money. Nil shows a dash.
  func number(_ row: Row) -> String? {
    row.headlineLimit.map { amount($0.limit) }
  }

  /// Under the title: the headline limit's name, or the status when there's no number or the account needs attention.
  func subtitle(_ row: Row) -> String {
    if let status = row.status { return Self.statusText(status) }
    return row.headlineLimit?.limit.name ?? Self.statusText(.noReading)
  }

  /// Under the number, the first that applies: back, stale, runs out, resets. `amber` when it makes the limit low.
  func countdown(_ row: Row, at now: Date) -> (text: String, amber: Bool)? {
    guard let headline = row.headlineLimit else { return nil }
    if let back = row.backAt { return ("Back in \(span(back.timeIntervalSince(now)))", false) }
    if row.stale, let at = row.readingAt { return ("Updated \(age(now.timeIntervalSince(at)))", false) }
    if let forecast = headline.forecast {
      return (runsOut(forecast, at: now), forecast.at.timeIntervalSince(now) <= Pace.lowHorizon)
    }
    return resetsIn(headline, at: now).map { ($0, false) }
  }

  static func statusText(_ status: Status) -> String {
    switch status {
    case .checking: "Checking…"
    case .waitingForNetwork: "Waiting for the network"
    case .loadsNextTime(let agent): "Loads next time you use \(agent.name)"
    case .noReading: "No reading yet"
    case .signInAgain(let agent): "Sign in again in \(agent.name)"
    case .keyRefused(let agent): "Key refused — replace it in \(agent.name)"
    }
  }

  /// "Claude Max", or "Claude Max (Work)" with its nickname or what tells it apart from a look-alike.
  func name(_ row: Row) -> String {
    row.who.map { "\(row.title) (\($0))" } ?? row.title
  }

  // MARK: Limits

  /// "18%", "$12.40", "250 credits".
  func amount(_ limit: Limit) -> String {
    switch limit.unit {
    case .percent: "\(percent(limit.left))%"
    case .money(let currency): money(limit.left, currency)
    case .credits: "\(limit.left.formatted(.number.precision(.fractionLength(0...2)).locale(locale))) credits"
    }
  }

  /// "18% left", "$12.40 of $20.00".
  func left(_ limit: Limit) -> String {
    if case .money(let currency) = limit.unit, let total = limit.total {
      return "\(money(limit.left, currency)) of \(money(total, currency))"
    }
    return "\(amount(limit)) left"
  }

  /// In a sentence: "18% left", "$12.40 of $20.00 left".
  func remaining(_ limit: Limit) -> String {
    let text = left(limit)
    return text.hasSuffix(" left") ? text : text + " left"
  }

  /// The foot line's left side: "Resets in 2h 11m", "Resets Sun 4:55 PM", "Resets Dec 31", or "Back …" once out.
  /// Nothing for a full limit, nor for a rolling window until it's out.
  func reset(_ row: LimitRow, at now: Date) -> String? {
    guard let at = resetDate(row) else { return nil }
    return "\(row.limit.isEmpty ? "Back" : "Resets") \(when(at, from: now))"
  }

  /// The closed row's "Resets in 3d".
  func resetsIn(_ row: LimitRow, at now: Date) -> String? {
    resetDate(row).map { "\(row.limit.isEmpty ? "Back" : "Resets") in \(span($0.timeIntervalSince(now)))" }
  }

  /// The foot line's right side: "Runs out in ~40m", "Runs out ~Tue 11 PM", or "Over pace".
  func pace(_ row: LimitRow, at now: Date) -> String? {
    if let forecast = row.forecast { return runsOut(forecast, at: now) }
    return row.overPace ? "Over pace" : nil
  }

  /// The reset worth showing: none for a full limit, nor for a rolling window until it's out.
  func resetDate(_ row: LimitRow) -> Date? {
    guard let at = row.limit.resetsAt, !row.isFull, !row.limit.rolling || row.limit.isEmpty else { return nil }
    return at
  }

  private func runsOut(_ forecast: Pace.Forecast, at now: Date) -> String {
    if forecast.at.timeIntervalSince(now) < 86400, !forecast.rough {
      return "Runs out in ~\(span(forecast.at.timeIntervalSince(now)))"
    }
    return "Runs out ~\(forecastDay(forecast, from: now))"
  }

  /// A run-out said by its day: "Tue 11 PM" (a rough one to the nearest hour) within six days, as resets are, then
  /// "Dec 31": a weekday further out would read as the coming one.
  func forecastDay(_ forecast: Pace.Forecast, from now: Date) -> String {
    let at = forecast.rough ? nearestHour(forecast.at) : forecast.at
    return at.timeIntervalSince(now) < 6 * 86400 ? dayClock(at) : day(at)
  }

  // MARK: Facts

  func facts(_ row: Row, at now: Date) -> [(label: String, value: String)] {
    var facts: [(String, String)] = [("Signed in", signedIn(row.presence))]
    if row.sessions > 0 { facts.append(("Running", sessions(row.sessions))) }
    if let agent = row.switchWith { facts.append(("To switch", agent.signIn)) }
    if let email = row.email {
      facts.append(("Email", email))
      if row.showTeam, let team = row.team { facts.append(("Account", team)) }
    } else if let team = row.team {
      facts.append(("Account", team))
    } else if let hint = row.keyHint {
      facts.append(("Key", hint))
    }
    if row.isOut, row.stale, let at = row.readingAt { facts.append(("Updated", age(now.timeIntervalSince(at)))) }
    if let until = row.pausedUntil {
      facts.append(("Paused", "Provider asked to slow down, back in \(span(until.timeIntervalSince(now)))"))
    }
    return facts
  }

  /// "Claude Code", "OpenCode and Pi", "Saved in Codex, not active", "Antigravity, not running", "Nowhere on this Mac".
  func signedIn(_ presence: Presence) -> String {
    switch presence {
    case .agents(let agents): list(agents.map(\.name))
    case .saved(let agents): "Saved in \(list(agents.map(\.name))), not active"
    case .notRunning(let agent): "\(agent.name), not running"
    case .nowhere: "Nowhere on this Mac"
    }
  }

  func sessions(_ count: Int) -> String { count == 1 ? "1 session" : "\(count) sessions" }

  // MARK: Footer, menu bar, settings

  /// "Looking for logins…", "Refreshing…", "Updated just now", "Updated 5m ago".
  func footer(_ snapshot: Snapshot, lookingForLogins: Bool, refreshing: Bool) -> String {
    if lookingForLogins { return "Looking for logins…" }
    if refreshing { return "Refreshing…" }
    return snapshot.newestReadingAt.map { "Updated \(age(snapshot.at.timeIntervalSince($0)))" } ?? ""
  }

  /// An item's text in the menu bar: "18%", "$12.40", or for an out account the time until it's back ("1h20m").
  func menuBar(_ row: Row, at now: Date) -> String {
    if let back = row.backAt { return span(back.timeIntervalSince(now), compact: true) }
    return number(row) ?? "–"
  }

  /// The tooltip and VoiceOver label: one line per account, or "Turnscope: nothing in use". On screen, an account is
  /// named by its title and nickname only, never by what tells look-alikes apart.
  func menuBarLabel(_ snapshot: Snapshot) -> String {
    let rows = snapshot.sections.first { $0.kind == .inUse }?.rows ?? []
    guard !rows.isEmpty else { return "Turnscope: nothing in use" }
    return rows.map { row in
      "\(row.nickname.map { "\(row.title) (\($0))" } ?? row.title): \(brief(row, at: snapshot.at))"
    }.joined(separator: "\n")
  }

  /// "18% left (5-hour), running low", "out (5-hour), back in 1h 20m".
  func brief(_ row: Row, at now: Date) -> String {
    guard let headline = row.headlineLimit else { return Self.statusText(row.status ?? .noReading) }
    if row.isOut {
      if let back = row.backAt { return "out (\(headline.limit.name)), back in \(span(back.timeIntervalSince(now)))" }
      return "out (\(headline.limit.name))"
    }
    let text = "\(remaining(headline.limit)) (\(headline.limit.name))"
    return row.urgency == .low ? text + ", running low" : text
  }

  /// A row as VoiceOver reads it: name, state, number, countdown.
  func spoken(_ row: Row, at now: Date) -> String {
    var parts = [row.nickname.map { "\(row.title), \($0)" } ?? row.title]
    if let status = row.status { parts.append(Self.statusText(status)) }
    if row.headlineLimit != nil { parts.append(brief(row, at: now)) }
    if row.backAt == nil, let countdown = countdown(row, at: now) { parts.append(countdown.text) }
    return parts.joined(separator: ", ")
  }

  /// Settings › Accounts' value: "None yet", "All shown", "2 hidden".
  func accountsSummary(_ snapshot: Snapshot) -> String {
    if snapshot.rows.isEmpty { return "None yet" }
    return snapshot.hiddenCount == 0 ? "All shown" : "\(snapshot.hiddenCount) hidden"
  }

  func signInHint(_ agent: Agent) -> String {
    switch agent {
    case .claudeCode, .pi: "Sign in with `/login`"
    case .codex: "Sign in with `codex login`"
    case .opencode: "Sign in with `opencode auth login`"
    case .antigravity: "Sign in from the app"
    }
  }

  // MARK: Building blocks

  /// A time to come, rounded up to the minute: "40m", "2h 10m" ("2h10m" compact), then whole days ("3d").
  func span(_ seconds: TimeInterval, compact: Bool = false) -> String {
    let minutes = max(Int((seconds / 60).rounded(.up)), 1)
    if minutes < 60 { return "\(minutes)m" }
    if minutes < 1440 {
      let (hours, rest) = (minutes / 60, minutes % 60)
      return rest == 0 ? "\(hours)h" : compact ? "\(hours)h\(rest)m" : "\(hours)h \(rest)m"
    }
    return "\(max(Int((Double(minutes) / 1440).rounded()), 1))d"
  }

  /// A time gone by: "just now", "5m ago", "9h ago", "2d ago".
  func age(_ seconds: TimeInterval) -> String {
    let minutes = Int(max(seconds, 0) / 60)
    if minutes < 1 { return "just now" }
    if minutes < 60 { return "\(minutes)m ago" }
    if minutes < 1440 { return "\(minutes / 60)h ago" }
    return "\(minutes / 1440)d ago"
  }

  /// When something happens, said the way the panel says resets: "in 2h 11m" within a day, "Sun 4:55 PM" within six
  /// days, then "Dec 31".
  func when(_ date: Date, from now: Date) -> String {
    let ahead = date.timeIntervalSince(now)
    return ahead < 86400 ? "in \(span(ahead))" : clockish(date, from: now)
  }

  /// "11:30 AM" within a day, "Wed 10:16 AM" within six days, then "Dec 31".
  func clockish(_ date: Date, from now: Date) -> String {
    let ahead = date.timeIntervalSince(now)
    return ahead < 86400 ? clock(date) : ahead < 6 * 86400 ? dayClock(date) : day(date)
  }

  /// "11:30 AM", "11 AM" on the hour where that reads as a time.
  func clock(_ date: Date) -> String {
    date.formatted(style.hour().minute(onHour(date) ? .omitted : .twoDigits))
  }

  /// "Sun 4:55 PM", "Sat 11 PM" (joined by hand: the combined style puts a comma after the day).
  func dayClock(_ date: Date) -> String {
    date.formatted(style.weekday(.abbreviated)) + " " + clock(date)
  }

  /// "Dec 31".
  func day(_ date: Date) -> String { date.formatted(style.month(.abbreviated).day()) }

  /// "Dec 7, 2026 at 9:20 AM".
  func moment(_ date: Date) -> String {
    date.formatted(style.month(.abbreviated).day().year().hour().minute())
  }

  func percent(_ left: Double) -> Int {
    let shown = Int(left.rounded())
    if left > 0, shown < 1 { return 1 }
    if left < 100, shown > 99 { return 99 }
    return min(max(shown, 0), 100)
  }

  func list(_ items: [String]) -> String {
    switch items.count {
    case 0: ""
    case 1: items[0]
    default: items.dropLast().joined(separator: ", ") + " and " + items[items.count - 1]
    }
  }

  private var style: Date.FormatStyle { Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone) }

  private func onHour(_ date: Date) -> Bool {
    guard calendar.component(.minute, from: date) == 0 else { return false }
    return fixedDropsWholeMinutes ?? Self.canDropWholeMinutes(locale: locale, calendar: calendar, timeZone: timeZone)
  }

  private static func canDropWholeMinutes(locale: Locale, calendar: Calendar, timeZone: TimeZone) -> Bool {
    let hourOnly = Date(timeIntervalSince1970: 82800).formatted(Date.FormatStyle(locale: locale, calendar: calendar,
      timeZone: timeZone).hour())
    return !hourOnly.allSatisfy(\.isNumber)
  }

  func nearestHour(_ date: Date) -> Date {
    let start = calendar.dateInterval(of: .hour, for: date)?.start ?? date
    return date.timeIntervalSince(start) >= 1800 ? start + 3600 : start
  }

  private func money(_ amount: Double, _ currency: String) -> String {
    if currency == "USD" {
      let sign = amount < 0 ? "-" : ""
      return sign + "$" + abs(amount).formatted(.number.precision(.fractionLength(2)).locale(locale))
    }
    return amount.formatted(.currency(code: currency).locale(locale))
  }
}

nonisolated extension Wording {
  /// "4 more" under a section, "2 hidden" for the hidden accounts.
  func fold(_ kind: Section.Kind, count: Int) -> String {
    kind == .hidden ? "\(count) hidden" : "\(count) more"
  }

  static let emptyTitle = "No logins yet"
  static let emptyBody = "Sign in to an agent and your limits show up here."

  /// "Also works with Codex, Pi and Antigravity." for the agents that aren't installed; nil when all are.
  func alsoWorksWith(_ installed: [Agent]) -> String? {
    let others = Agent.allCases.filter { !installed.contains($0) }
    return others.isEmpty ? nil : "Also works with \(list(others.map(\.name)))."
  }

  /// Settings › Notifications' value: "All on", "2 of 3 on", "Off", or amber "Off in System Settings".
  func notificationsSummary(_ settings: Settings, offInSystem: Bool) -> (text: String, amber: Bool) {
    if offInSystem { return ("Off in System Settings", true) }
    let on = [settings.notifyEarlyReset, settings.notifyBack, settings.notifyAttention].count { $0 }
    return (on == 3 ? "All on" : on == 0 ? "Off" : "\(on) of 3 on", false)
  }

  /// Settings › Agents' value: "None installed", "Off", "All on", "Claude Code and Pi", "3 of 4 on", or amber
  /// "Pi didn't change" / "Pi uses another copy". Nil until the agents' configs have been read.
  func agentsSummary(installed: [Agent], statuses: [Agent: LimitsToolStatus]?, failed: Set<Agent>)
    -> (text: String, amber: Bool)? {
    if installed.isEmpty { return ("None installed", false) }
    if let agent = installed.first(where: failed.contains) { return ("\(agent.name) didn't change", true) }
    guard let statuses else { return nil }
    if let agent = installed.first(where: { statuses[$0] == .anotherCopy }) {
      return ("\(agent.name) uses another copy", true)
    }
    let on = installed.filter { statuses[$0] == .on }
    if on.isEmpty { return ("Off", false) }
    if on.count == installed.count { return ("All on", false) }
    return (on.count <= 2 ? list(on.map(\.name)) : "\(on.count) of \(installed.count) on", false)
  }

  // MARK: Settings

  static let settings = "Settings"
  static let menuBar = "Menu bar"
  static let notifications = "Notifications"
  static let agents = "Agents"
  static let accounts = "Accounts"
  static let openAtLogin = "Open at login"
  static let updateAutomatically = "Update automatically"
  static let copyDiagnostics = "Copy diagnostics"
  static let copied = "Copied"

  func menuBarStyle(_ style: Settings.MenuBar) -> String {
    style == .allInUse ? "All in use" : "Most urgent"
  }

  func menuBarStyleSummary(_ style: Settings.MenuBar) -> String {
    style == .allInUse ? "Every account in use, up to three" : "The most urgent account in use, then how many more"
  }

  // MARK: Settings › Notifications

  static let notifyMeWhen = "Notify me when"
  static let offInSystemSettings = "Turned off in System Settings"
  static let open = "Open"

  func notify(_ kind: NoticeEvent.Kind) -> String {
    switch kind {
    case .earlyReset: "A limit resets early"
    case .back: "An account that ran out is back"
    case .attention: "A login needs attention"
    }
  }

  // MARK: Launch

  static let cannotStart = "Turnscope can't start"
  static let cannotWrite =
    "It can't write to \(Env.tilde(Env.support)). Check that folder's permissions, then open Turnscope again."

  // MARK: Settings › Agents

  static let diskImage = "Running from the disk image"
  static let moveToApplications = "Move Turnscope to Applications and open it there"
  static let limitsTool = "Limits tool"
  static let limitsToolAbout = "Lets an agent check what's left before long work."
  static let commandLine = "Command line"
  static let command = "turnscope"

  /// The note under an agent's switch, amber when it needs the person; nil for none.
  func limitsToolNote(installed: Bool, status: LimitsToolStatus?, updating: Bool, problem: String?)
    -> (text: String, amber: Bool)? {
    if !installed { return ("Not installed", false) }
    if updating { return ("Updating…", false) }
    if let problem { return (problem, true) }
    return status == .anotherCopy ? ("Uses another copy of Turnscope", true) : nil
  }

  /// VoiceOver's name for an agent's switch: "Limits tool in Codex".
  func limitsToolSwitch(_ agent: Agent) -> String { "Limits tool in \(agent.name)" }

  func commandStatus(_ status: CommandLinkStatus) -> String {
    switch status {
    case .onPath(let path): "On your PATH at \(Env.tilde(URL(fileURLWithPath: path)))"
    case .linkNotOnPath: "~/.local/bin isn't on your PATH"
    case .notInstalled: "Not on your PATH"
    case .anotherCopy(let path, _): "Another copy at \(Env.tilde(URL(fileURLWithPath: path)))"
    case .otherProgram(let answer, _):
      answer.hasPrefix("/") ? "Another program at \(Env.tilde(URL(fileURLWithPath: answer)))" : "Defined by your shell"
    }
  }

  func commandAction(_ action: CommandLinkState.Action) -> String {
    switch action {
    case .install: "Install"
    case .replace: "Replace"
    case .addToPath: "Add to PATH"
    }
  }

  // MARK: Settings › Accounts

  static let showInPanel = "Show in the panel"
  static let nickname = "Nickname"
  static let addNickname = "Add nickname"
  static let noAccounts = "Accounts show up here once an agent is signed in."

  /// The line under an account: its email (with the team when one email is in two), else its key hint, else its team,
  /// else where it's signed in (a login not read yet has nothing else to tell it from another).
  func detail(_ row: Row) -> String {
    if let email = row.email { return row.showTeam ? row.team.map { "\(email) · \($0)" } ?? email : email }
    if let known = row.keyHint ?? row.team { return known }
    if case .agents(let agents) = row.presence { return "Signed in to \(list(agents.map(\.name)))" }
    return signedIn(row.presence)
  }

  // MARK: Settings › footer

  func updateLine(_ phase: Updates.Phase) -> String {
    switch phase {
    case .current: "Turnscope \(Env.version)"
    case .available(let version): "Turnscope \(version) is available"
    case .ready(let version): "Ready to update · \(version)"
    }
  }

  func updateButton(_ action: Updates.Action) -> String {
    switch action {
    case .update: "Update"
    case .restart: "Restart now"
    }
  }
}

/// A notification, worded and ready to post. One per account: a newer one replaces it (post with `accountID` as the
/// identifier).
nonisolated struct Notice: Equatable, Sendable {
  var accountID: String
  var title: String
  var body: String
}

nonisolated extension Wording {
  /// Words a notice decided by the reducers, against the snapshot taken right after it.
  func notice(_ event: NoticeEvent, in snapshot: Snapshot) -> Notice? {
    guard let row = snapshot.row(event.accountID) else { return nil }
    let title: String
    var body: String
    switch event.kind {
    case .earlyReset:
      guard let limit = row.limits.first(where: { $0.limit.id == event.limitID }) else { return nil }
      title = "\(row.title) reset early"
      body = "\(limit.limit.name) is back to full ahead of schedule."
    case .back:
      title = "\(row.title) is back"
      body = row.headlineLimit.map { "Ready with \(remaining($0.limit))." } ?? "Ready."
      if let how = switchBack(row) { body += " " + how }
    case .attention:
      guard let status = row.status, status.needsAttention else { return nil }
      title = "\(row.title) needs attention"
      body = Self.statusText(status) + "."
    }
    // Who it is opens the body on its own line: in the title a long email pushes "is back" off the end.
    if let who = row.who, !body.contains(who) { body = who + "\n" + body }
    return Notice(accountID: row.id, title: title, body: body)
  }
}
