import Foundation

/// `turnscope --json`: the panel as data for scripts. This is the schema's one description; once released, field
/// names never change (add fields, never rename or remove). Hidden accounts are left out, as in the text. Every key is
/// always present; unknown values are `null`. Times are ISO 8601 in UTC.
///
///     {
///       "schema": 1,
///       "at": time,                          // when this was taken
///       "app_running": bool,                 // readings came from the running app rather than this command
///       "newest_reading_at": time | null,
///       "hidden_accounts": int,              // left out of "accounts"
///       "accounts": [{                       // in panel order
///         "id": string,                      // stable: "claude:<org>/<account>", "chatgpt:<account>/<user>",
///                                            // "google:<email>", "opencode-go:<fp>", "openrouter:<fp>", or a
///                                            // placeholder "<provider>:~<fp>" until the provider names it
///         "provider": "claude" | "chatgpt" | "google" | "opencode-go" | "openrouter",
///         "title": string,                   // "Claude Max"
///         "nickname": string | null,
///         "who": string | null,              // the nickname, or what tells look-alikes apart
///         "plan": string | null, "email": string | null, "team": string | null, "key_hint": string | null,
///         "section": "pending" | "in-use" | "ready" | "out" | "needs-attention",
///         "urgency": "ok" | "low" | "out",
///         "status": null | "checking" | "waiting-for-network" | "loads-next-time" | "no-reading"
///                   | "sign-in-again" | "key-refused",
///         "status_text": string | null,      // the status as the panel says it
///         "in_use": bool,
///         "sessions": int,                   // running sessions on its logins
///         "signed_in": [agent],              // agents using it: "claude-code", "codex", "opencode", "pi",
///         "saved_in": [agent],               // "antigravity"; saved but not active; signed in but not running
///         "not_running": [agent],
///         "reading_at": time | null,
///         "stale": bool,                     // over 10 minutes old in use, 6 hours otherwise
///         "back_at": time | null,            // when an out account is usable again
///         "paused_until": time | null,       // the provider asked to slow down
///         "headline": string | null,         // id of the limit the account leads with
///         "limits": [{
///           "id": string, "name": string,
///           "unit": "percent" | "money" | "credits",
///           "currency": string | null,       // "USD" for money
///           "left": number,                  // percent left, or the amount left
///           "total": number | null,          // money with a cap
///           "percent_left": number,          // 0–100 whatever the unit
///           "resets_at": time | null,        // null once a passed reset has refilled it
///           "window_seconds": number | null,
///           "rolling": bool,
///           "time_left_percent": number | null,  // share of the window's time still to come
///           "pace": number | null,           // percent left ÷ time left; under 0.9 is too fast
///           "runs_out_at": time | null,      // at the current pace, when worth saying
///           "runs_out_rough": bool,          // from the window's average pace, good to the hour
///           "stops_account": bool, "add_on": bool,
///           "pool": string | null,           // Google AI: pools stop the account only together
///           "urgency": "ok" | "low" | "out"
///         }]
///       }]
///     }
nonisolated enum JSONOutput {
  static let schema = 1

  static func data(_ snapshot: Snapshot, appRunning: Bool) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    return try encoder.encode(Document(snapshot: snapshot, appRunning: appRunning))
  }

  private struct Document: Encodable {
    let snapshot: Snapshot
    let appRunning: Bool

    enum Keys: String, CodingKey {
      case schema, at, appRunning = "app_running", newestReadingAt = "newest_reading_at"
      case hiddenAccounts = "hidden_accounts", accounts
    }

    func encode(to encoder: any Encoder) throws {
      var c = encoder.container(keyedBy: Keys.self)
      try c.encode(JSONOutput.schema, forKey: .schema)
      try c.encode(snapshot.at, forKey: .at)
      try c.encode(appRunning, forKey: .appRunning)
      try c.encode(snapshot.newestReadingAt, forKey: .newestReadingAt)
      try c.encode(snapshot.hiddenCount, forKey: .hiddenAccounts)
      try c.encode(snapshot.shownRows.map(AccountEntry.init), forKey: .accounts)
    }
  }

  private struct AccountEntry: Encodable {
    let row: Row

    enum Keys: String, CodingKey {
      case id, provider, title, nickname, who, plan, email, team, keyHint = "key_hint", section, urgency, status
      case statusText = "status_text", inUse = "in_use", sessions, signedIn = "signed_in", savedIn = "saved_in"
      case notRunning = "not_running", readingAt = "reading_at", stale, backAt = "back_at"
      case pausedUntil = "paused_until", headline, limits
    }

    func encode(to encoder: any Encoder) throws {
      var c = encoder.container(keyedBy: Keys.self)
      try c.encode(row.id, forKey: .id)
      try c.encode(row.provider.rawValue, forKey: .provider)
      try c.encode(row.title, forKey: .title)
      try c.encode(row.nickname, forKey: .nickname)
      try c.encode(row.who, forKey: .who)
      try c.encode(row.plan, forKey: .plan)
      try c.encode(row.email, forKey: .email)
      try c.encode(row.team, forKey: .team)
      try c.encode(row.keyHint, forKey: .keyHint)
      try c.encode(row.section.rawValue, forKey: .section)
      try c.encode(urgency(row.urgency), forKey: .urgency)
      try c.encode(row.status.map(status), forKey: .status)
      try c.encode(row.status.map(Wording.statusText), forKey: .statusText)
      try c.encode(row.inUse, forKey: .inUse)
      try c.encode(row.sessions, forKey: .sessions)
      var signedIn: [Agent] = [], saved: [Agent] = [], notRunning: [Agent] = []
      switch row.presence {
      case .agents(let agents): signedIn = agents
      case .saved(let agents): saved = agents
      case .notRunning(let agent): notRunning = [agent]
      case .nowhere: break
      }
      try c.encode(signedIn.map(\.rawValue), forKey: .signedIn)
      try c.encode(saved.map(\.rawValue), forKey: .savedIn)
      try c.encode(notRunning.map(\.rawValue), forKey: .notRunning)
      try c.encode(row.readingAt, forKey: .readingAt)
      try c.encode(row.stale, forKey: .stale)
      try c.encode(row.backAt, forKey: .backAt)
      try c.encode(row.pausedUntil, forKey: .pausedUntil)
      try c.encode(row.headlineLimit?.limit.id, forKey: .headline)
      try c.encode(row.limits.map(LimitEntry.init), forKey: .limits)
    }

    private func status(_ status: Status) -> String {
      switch status {
      case .checking: "checking"
      case .waitingForNetwork: "waiting-for-network"
      case .loadsNextTime: "loads-next-time"
      case .noReading: "no-reading"
      case .signInAgain: "sign-in-again"
      case .keyRefused: "key-refused"
      }
    }
  }

  private struct LimitEntry: Encodable {
    let row: LimitRow

    enum Keys: String, CodingKey {
      case id, name, unit, currency, left, total, percentLeft = "percent_left", resetsAt = "resets_at"
      case windowSeconds = "window_seconds", rolling, timeLeftPercent = "time_left_percent", pace
      case runsOutAt = "runs_out_at", runsOutRough = "runs_out_rough", stopsAccount = "stops_account"
      case addOn = "add_on", pool, urgency
    }

    func encode(to encoder: any Encoder) throws {
      var c = encoder.container(keyedBy: Keys.self)
      let limit = row.limit
      try c.encode(limit.id, forKey: .id)
      try c.encode(limit.name, forKey: .name)
      let (unit, currency): (String, String?) =
        switch limit.unit {
        case .percent: ("percent", nil)
        case .money(let currency): ("money", currency)
        case .credits: ("credits", nil)
        }
      try c.encode(unit, forKey: .unit)
      try c.encode(currency, forKey: .currency)
      try c.encode(rounded(limit.left), forKey: .left)
      try c.encode(limit.total.map(rounded), forKey: .total)
      try c.encode(rounded(row.share * 100), forKey: .percentLeft)
      try c.encode(limit.resetsAt, forKey: .resetsAt)
      try c.encode(limit.window, forKey: .windowSeconds)
      try c.encode(limit.rolling, forKey: .rolling)
      try c.encode(row.timeShare.map { rounded($0 * 100) }, forKey: .timeLeftPercent)
      try c.encode(row.pace.flatMap { $0.isFinite ? rounded($0) : nil }, forKey: .pace)
      try c.encode(row.forecast?.at, forKey: .runsOutAt)
      try c.encode(row.forecast?.rough ?? false, forKey: .runsOutRough)
      try c.encode(limit.stops, forKey: .stopsAccount)
      try c.encode(limit.addOn, forKey: .addOn)
      try c.encode(limit.pool, forKey: .pool)
      try c.encode(urgency(row.urgency), forKey: .urgency)
    }
  }
}

private nonisolated func urgency(_ urgency: Urgency) -> String {
  switch urgency {
  case .ok: "ok"
  case .low: "low"
  case .out: "out"
  }
}

private nonisolated func rounded(_ value: Double) -> Double { (value * 100).rounded() / 100 }
