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
    return try encoder.encode(object([
      "schema": schema,
      "at": snapshot.at,
      "app_running": appRunning,
      "newest_reading_at": snapshot.newestReadingAt,
      "hidden_accounts": snapshot.hiddenCount,
      "accounts": snapshot.shownRows.map(account),
    ]))
  }

  private static func account(_ row: Row) -> [String: Field] {
    var signedIn: [Agent] = [], saved: [Agent] = [], notRunning: [Agent] = []
    switch row.presence {
    case .agents(let agents): signedIn = agents
    case .saved(let agents): saved = agents
    case .notRunning(let agent): notRunning = [agent]
    case .nowhere: break
    }
    return object([
      "id": row.id,
      "provider": row.provider,
      "title": row.title,
      "nickname": row.nickname,
      "who": row.who,
      "plan": row.plan,
      "email": row.email,
      "team": row.team,
      "key_hint": row.keyHint,
      "section": row.section.rawValue,
      "urgency": urgency(row.urgency),
      "status": row.status.map(status),
      "status_text": row.status.map(Wording.statusText),
      "in_use": row.inUse,
      "sessions": row.sessions,
      "signed_in": signedIn,
      "saved_in": saved,
      "not_running": notRunning,
      "reading_at": row.readingAt,
      "stale": row.stale,
      "back_at": row.backAt,
      "paused_until": row.pausedUntil,
      "headline": row.headlineLimit?.limit.id,
      "limits": row.limits.map(limit),
    ])
  }

  private static func limit(_ row: LimitRow) -> [String: Field] {
    let limit = row.limit
    let (unit, currency): (String, String?) =
      switch limit.unit {
      case .percent: ("percent", nil)
      case .money(let currency): ("money", currency)
      case .credits: ("credits", nil)
      }
    return object([
      "id": limit.id,
      "name": limit.name,
      "unit": unit,
      "currency": currency,
      "left": rounded(limit.left),
      "total": limit.total.map(rounded),
      "percent_left": rounded(row.share * 100),
      "resets_at": limit.resetsAt,
      "window_seconds": limit.window,
      "rolling": limit.rolling,
      "time_left_percent": row.timeShare.map { rounded($0 * 100) },
      "pace": row.pace.flatMap { $0.isFinite ? rounded($0) : nil },
      "runs_out_at": row.forecast?.at,
      "runs_out_rough": row.forecast?.rough ?? false,
      "stops_account": limit.stops,
      "add_on": limit.addOn,
      "pool": limit.pool,
      "urgency": urgency(row.urgency),
    ])
  }

  private static func status(_ status: Status) -> String {
    switch status {
    case .checking: "checking"
    case .waitingForNetwork: "waiting-for-network"
    case .loadsNextTime: "loads-next-time"
    case .noReading: "no-reading"
    case .signInAgain: "sign-in-again"
    case .keyRefused: "key-refused"
    }
  }

  private static func urgency(_ urgency: Urgency) -> String {
    switch urgency {
    case .ok: "ok"
    case .low: "low"
    case .out: "out"
    }
  }

  private static func rounded(_ value: Double) -> Double { (value * 100).rounded() / 100 }

  private static func object(_ fields: [String: any Encodable]) -> [String: Field] { fields.mapValues(Field.init) }

  /// Any value, `nil` written as `null`.
  private struct Field: Encodable {
    let value: any Encodable
    func encode(to encoder: any Encoder) throws {
      var container = encoder.singleValueContainer()
      try container.encode(value)
    }
  }
}
