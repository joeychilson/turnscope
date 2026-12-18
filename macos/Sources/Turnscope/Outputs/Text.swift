import Foundation

nonisolated extension Wording {
  /// `turnscope`: sections, every limit, where each account is signed in, then the hidden count and the time.
  func report(_ snapshot: Snapshot) -> String {
    let sections = snapshot.sections.filter { $0.kind != .hidden }
    var parts = sections.map { section in
      ([caption(section.kind)] + section.rows.flatMap { block($0, at: snapshot.at) }.map { "  " + $0 })
        .joined(separator: "\n")
    }
    if sections.isEmpty { parts.append(empty(snapshot)) }
    parts.append(footnote(snapshot))
    return parts.joined(separator: "\n\n")
  }

  /// The limits tool: the caller's own accounts in full, then one line for each other account.
  func limitsTool(_ snapshot: Snapshot, caller: Agent?, own: [String], command: String) -> String {
    let shown = snapshot.sections.filter { $0.kind != .hidden }.flatMap(\.rows)
    let mine = shown.filter { own.contains($0.id) }
    let others = shown.filter { !own.contains($0.id) }
    var parts: [String] = []
    if let caller, !mine.isEmpty {
      let heading = mine.count == 1 ? "Your account in \(caller.name)" : "Your accounts in \(caller.name)"
      parts.append(([heading] + mine.flatMap { block($0, at: snapshot.at) }.map { "  " + $0 }).joined(separator: "\n"))
    }
    if !others.isEmpty {
      let heading = parts.isEmpty ? "Accounts" : "Other accounts"
      parts.append(([heading] + others.map { "  " + line($0, at: snapshot.at) }).joined(separator: "\n"))
    }
    if shown.isEmpty { parts.append(empty(snapshot)) }
    parts.append(footnote(snapshot) + "\nFor scripts and background monitoring, run `\(command)`.")
    return parts.joined(separator: "\n\n")
  }

  func block(_ row: Row, at now: Date) -> [String] {
    var lines = [heading(row, at: now)]
    lines += row.limits.map { "  " + sentence($0, at: now) }
    if row.status?.needsAttention != true { lines.append("  " + whereSignedIn(row)) }
    if let until = row.pausedUntil {
      lines.append("  The provider asked to slow down; back in \(span(until.timeIntervalSince(now))).")
    }
    return lines
  }

  /// An account on one line: "ChatGPT Plus (alex@studio.dev): ready, 81% left (Weekly), resets Thu 11:19 AM. …".
  func line(_ row: Row, at now: Date) -> String {
    if let status = row.status, status.needsAttention || row.headlineLimit == nil {
      return "\(name(row)): \(sentence(Self.statusText(status)))"
    }
    guard let headline = row.headlineLimit else { return "\(name(row))." }
    var facts: [String] = []
    if row.isOut {
      if let back = row.backAt {
        facts.append("out, back \(moment(back, from: now))")
      } else {
        facts.append("out")
        facts.append("\(remaining(headline.limit)) (\(headline.limit.name))")
      }
    } else {
      facts.append(row.inUse ? "in use" : "ready")
      if row.urgency == .low { facts.append("running low") }
      facts.append("\(remaining(headline.limit)) (\(headline.limit.name))")
      if let forecast = headline.forecast {
        facts.append("runs out ~\(forecastMoment(forecast, from: now))")
      } else if let reset = resetDate(headline) {
        facts.append("resets \(clockish(reset, from: now))")
      }
    }
    if row.stale, let at = row.readingAt { facts.append("read \(age(now.timeIntervalSince(at)))") }
    return "\(name(row)): \(facts.joined(separator: ", ")). \(whereSignedIn(row))"
  }

  // MARK: Pieces

  func caption(_ kind: Section.Kind) -> String {
    switch kind {
    case .pending: "No reading yet"
    case .inUse: "In use"
    case .ready: "Ready"
    case .out: "Out"
    case .needsAttention: "Needs attention"
    case .hidden: "Hidden"
    }
  }

  private func heading(_ row: Row, at now: Date) -> String {
    if let status = row.status { return "\(name(row)): \(sentence(Self.statusText(status)))" }
    var heading = name(row)
    if row.isOut { heading += ", out" } else if row.urgency == .low { heading += ", running low" }
    if row.stale, let at = row.readingAt { heading += ", read \(age(now.timeIntervalSince(at)))" }
    return heading
  }

  /// "5-hour: 18% left with 43% of the time left. Resets 11:30 AM (in 2h 10m). At this pace it runs out ~9:59 AM
  /// (in ~39m)."
  func sentence(_ row: LimitRow, at now: Date) -> String {
    var text = "\(row.limit.name): \(remaining(row.limit))"
    if let time = row.timeShare, !row.isFull { text += " with \(percent(time * 100))% of the time left" }
    text += "."
    if let reset = resetDate(row) {
      text += " \(row.limit.isEmpty ? "Back" : "Resets") \(moment(reset, from: now))."
    }
    if let forecast = row.forecast {
      text += " At this pace it runs out ~\(forecastMoment(forecast, from: now))."
    } else if row.overPace {
      text += " Going faster than the clock."
    }
    return text
  }

  private func whereSignedIn(_ row: Row) -> String {
    switch row.presence {
    case .agents(let agents):
      let running = row.sessions > 0 ? " \(sessions(row.sessions)) running." : ""
      return "Signed in to \(list(agents.map(\.name))).\(running)"
    case .saved(let agents):
      return "Saved in \(list(agents.map(\.name))), not active."
    case .notRunning(let agent):
      return "Signed in to \(agent.name), which isn't running."
    case .nowhere:
      return "Signed in nowhere on this Mac." + (switchBack(row).map { " " + $0 } ?? "")
    }
  }

  /// "To switch back, run codex login as alex@studio.dev.", for an account signed in nowhere.
  func switchBack(_ row: Row) -> String? {
    row.switchWith.map { "To switch back, \(lowercasedFirst($0.signIn))\(row.email.map { " as \($0)" } ?? "")." }
  }

  private func empty(_ snapshot: Snapshot) -> String {
    var lines = ["\(Self.emptyTitle). \(Self.emptyBody)"]
    lines += snapshot.installedAgents.map { "  \($0.name): \(signInHint($0).replacingOccurrences(of: "`", with: ""))" }
    return lines.joined(separator: "\n")
  }

  /// "1 hidden account not shown." then "As of Dec 7, 2026 at 9:20 AM. Newest reading just now."
  private func footnote(_ snapshot: Snapshot) -> String {
    var lines: [String] = []
    let hidden = snapshot.hiddenCount
    if hidden > 0 { lines.append("\(hidden) hidden account\(hidden == 1 ? "" : "s") not shown.") }
    var asOf = "As of \(moment(snapshot.at))."
    if let newest = snapshot.newestReadingAt { asOf += " Newest reading \(age(snapshot.at.timeIntervalSince(newest)))." }
    lines.append(asOf)
    return lines.joined(separator: "\n")
  }

  /// "11:30 AM (in 2h 10m)", "Wed 10:16 AM (in 2d)", "Dec 31 (in 23d)".
  private func moment(_ date: Date, from now: Date) -> String {
    "\(clockish(date, from: now)) (in \(span(date.timeIntervalSince(now))))"
  }

  private func forecastMoment(_ forecast: Pace.Forecast, from now: Date) -> String {
    if forecast.rough { return forecastDay(forecast, from: now) }
    return "\(clock(forecast.at)) (in ~\(span(forecast.at.timeIntervalSince(now))))"
  }

  private func lowercasedFirst(_ text: String) -> String { text.prefix(1).lowercased() + text.dropFirst() }

  /// A status as the end of a sentence: "checking…", "key refused — replace it in Pi.".
  private func sentence(_ status: String) -> String {
    lowercasedFirst(status) + (status.hasSuffix("…") ? "" : ".")
  }
}

/// `turnscope diag` and Settings' Copy diagnostics: what a bug report needs, from saved state only (never a keychain
/// or a provider). Never a login, email, team, key hint, nickname, account id, pid or path.
nonisolated enum Diagnostics {
  static func text(_ state: State, at now: Date, appRunning: Bool, fileStatus: String) -> String {
    let snapshot = Snapshot(of: state, at: now)
    let os = ProcessInfo.processInfo.operatingSystemVersion
    let settings = state.settings
    func on(_ flag: Bool) -> String { flag ? "on" : "off" }
    func age(_ date: Date?) -> String { date.map { "\(Int(now.timeIntervalSince($0)))s ago" } ?? "never" }

    let installed = state.installedAgents.map(\.rawValue).joined(separator: ", ")
    let made = state.madeConfig.sorted { $0.key.rawValue < $1.key.rawValue }.map { agent, made in
      "\(agent.rawValue) (\(made))"
    }
    let notify = "early reset \(on(settings.notifyEarlyReset)), back \(on(settings.notifyBack)), "
      + "attention \(on(settings.notifyAttention))"
    var lines: [String] = [
      "Turnscope \(Env.version) diagnostics",
      "macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion), app \(appRunning ? "running" : "not running")",
      "State: schema \(state.schema), file \(fileStatus), first scan \(age(state.firstScanAt))",
      "Settings: menu bar \(settings.menuBar.rawValue); notify \(notify); "
        + "update automatically \(on(settings.updateAutomatically))",
      "Installed: \(installed.isEmpty ? "none" : installed)",
      "Limits tool made: \(made.isEmpty ? "nothing" : made.joined(separator: ", "))",
      "",
      "Logins (\(state.logins.count)):",
    ]
    let order = { (login: LoginRecord) in "\(login.agent.rawValue) \(login.provider.rawValue)" }
    for login in state.logins.values.sorted(by: { order($0) < order($1) }) {
      let cred = state.credential(for: login)
      var facts = [login.agent.rawValue, login.provider.rawValue, login.condition.rawValue]
      if !login.active { facts.append("inactive") }
      if !login.present { facts.append("not running") }
      if cred.rejection == .expired { facts.append("server expired") }
      if cred.refusalCount > 0 { facts.append("refused \(cred.refusalCount)x") }
      if login.binding.isProvisional { facts.append("identity provisional") }
      facts.append("\(login.sessions.count) sessions")
      if login.binding.isPlaceholder { facts.append("placeholder") }
      lines.append("  " + facts.joined(separator: ", "))
    }
    lines += ["", "Accounts (\(state.accounts.count), \(snapshot.rows.count) listed):"]
    for row in snapshot.rows {
      guard let account = state.accounts[row.id] else { continue }
      let cred = state.preferredLogin(of: row.id).map(state.credential(for:))
      var facts = [row.provider.rawValue, row.plan ?? "no plan", row.section.rawValue, "urgency \(row.urgency)"]
      facts.append("reading \(age(row.readingAt))" + (row.stale ? " (stale)" : ""))
      facts.append("\(row.limits.count) limits")
      facts.append("last try \(age(cred?.lastTry)): \(cred?.transport?.rawValue ?? "none")")
      if let failures = cred?.failures, failures > 0 { facts.append("\(failures) failures") }
      if let until = row.pausedUntil { facts.append("paused \(Int(until.timeIntervalSince(now)))s") }
      if row.inUse { facts.append("in use, \(row.sessions) sessions") }
      if account.nickname != nil { facts.append("nicknamed") }
      if row.who != nil, account.nickname == nil { facts.append("has look-alike") }
      lines.append("  " + facts.joined(separator: ", "))
    }
    return lines.joined(separator: "\n")
  }
}
