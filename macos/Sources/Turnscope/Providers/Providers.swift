import Foundation

nonisolated struct Identity: Equatable, Sendable {
  var accountID: String?
  var email: String?
  var plan: String?
  var team: String?
}

nonisolated struct Fetched: Sendable {
  var limits: [Limit]
  /// Set when identity was asked for (or comes with every reply).
  var identity: Identity?
  /// OpenCode Go: the monthly limit's reset, to the second. Two keys sharing it are one subscription.
  var subscription: Date?
}

nonisolated enum Providers {
  /// `checkIdentity` asks the provider whose login it is (Claude's profile, Google AI's user status), done when the
  /// login doesn't say, when a new token must be confirmed, and once a day.
  @concurrent static func fetch(_ login: Login, checkIdentity: Bool, now: Date) async throws(Failure) -> Fetched {
    let fetched: Fetched
    switch login.provider {
    case .claude: fetched = try await Claude.fetch(login, checkIdentity: checkIdentity, now: now)
    case .chatgpt: fetched = try await ChatGPT.fetch(login, now: now)
    case .google: fetched = try await Google.fetch(login, checkIdentity: checkIdentity, now: now)
    case .opencodeGo: fetched = try await OpenCodeGo.fetch(login, now: now)
    case .openrouter: fetched = try await OpenRouter.fetch(login, now: now)
    }
    // A reply with no primary limits in it (including add-on-only replies) isn't a reading: the last one stands.
    guard fetched.limits.contains(where: { !$0.addOn }) else { throw .failed }
    return fetched
  }

  /// The secret to send, or a failure for a login that has none (only the `agy` command has none).
  static func secret(_ login: Login) throws(Failure) -> Secret {
    guard let secret = login.secret else { throw .failed }
    return secret
  }

  /// "weekly_scoped" → "Weekly scoped".
  static func sentenceCase(_ raw: String) -> String {
    let words = raw.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ").lowercased()
    return words.prefix(1).uppercased() + words.dropFirst()
  }

  static func percentLeft(used: Double) -> Double { min(max(100 - used, 0), 100) }
}

nonisolated enum Claude {
  static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
  static let profileURL = URL(string: "https://api.anthropic.com/api/oauth/profile")!
  static let headers = ["anthropic-beta": "oauth-2025-04-20"]

  static func fetch(_ login: Login, checkIdentity: Bool, now: Date) async throws(Failure) -> Fetched {
    let secret = try Providers.secret(login)
    let usage = try await Request.send(usageURL, secret: secret, headers: headers, oauth: true)
    var fetched = Fetched(limits: limits(JSON.object(usage), now: now))
    if checkIdentity, !fetched.limits.isEmpty {
      // The usage stands even if the profile can't be read now; it's asked again next time.
      let profile = try? await Request.send(profileURL, secret: secret, headers: headers, oauth: true)
      fetched.identity = profile.flatMap { identity(JSON.object($0)) }
    }
    return fetched
  }

  /// Both shapes: `{"limits": [{kind, group?, percent_precise?, percent (used), resets_at, scope?}]}`, else the
  /// older `{five_hour, seven_day, seven_day_opus, seven_day_sonnet}` of `{utilization, resets_at}`; plus
  /// `extra_usage` as add-on credits.
  static func limits(_ json: JSONObject?, now: Date) -> [Limit] {
    guard let json else { return [] }
    var limits = json.objects("limits").compactMap { current($0, now: now) }
    if limits.isEmpty {
      let older: [(key: String, name: String, window: TimeInterval, stops: Bool)] = [
        ("five_hour", "5-hour", 5 * 3600, true), ("seven_day", "Weekly", 7 * 86400, true),
        ("seven_day_opus", "Opus weekly", 7 * 86400, false), ("seven_day_sonnet", "Sonnet weekly", 7 * 86400, false),
      ]
      limits = older.compactMap { entry in
        guard let window = json.object(entry.key) else { return nil }
        let precise = window.number("utilization_precise")
        guard let used = precise ?? window.number("utilization") else { return nil }
        return Limit(
          id: entry.key, name: entry.name, left: Providers.percentLeft(used: used),
          resetsAt: reset(window["resets_at"], now: now), window: entry.window, stops: entry.stops,
          step: precise == nil ? 1 : 0.1)
      }
    }
    if let extra = json.object("extra_usage").flatMap(extraUsage) { limits.append(extra) }
    return limits
  }

  /// `{account: {uuid, email}, organization: {uuid, organization_type, plan_display_name?, name}}`.
  static func identity(_ json: JSONObject?) -> Identity? {
    guard let json, let account = json.object("account") else { return nil }
    let organization = json.object("organization")
    var identity = Identity(email: Clean.text(account.string("email"), max: Clean.email))
    if let user = account.string("uuid"), let org = organization?.string("uuid") {
      identity.accountID = "claude:\(org)/\(user)"
    }
    let type = organization?.string("organization_type")
    let plan = organization?.string("plan_display_name")
      ?? type.map { Providers.sentenceCase($0.hasPrefix("claude_") ? String($0.dropFirst(7)) : $0) }
    identity.plan = Clean.text(plan, max: Clean.plan)
    if type == "claude_team" || type == "claude_enterprise" {
      identity.team = Clean.text(organization?.string("name"), max: Clean.email)
    }
    return identity
  }

  private static func current(_ entry: JSONObject, now: Date) -> Limit? {
    let precise = entry.number("percent_precise")
    guard let kind = entry.string("kind"), let used = precise ?? entry.number("percent") else { return nil }
    let group = entry.string("group")
    let session = kind == "session" || group == "session"
    let weekly = !session && (group == "weekly" || kind.hasPrefix("weekly") || kind.hasPrefix("seven_day"))
    let scope = entry.object("scope")
    let scoped = scope?.object("model")?.string("display_name") ?? scope?.object("surface")?.string("display_name")
    let name: String =
      if let scoped {
        // A per-model limit ("Fable weekly", "Opus 5-hour") doesn't stop the account.
        "\(scoped) \(session ? "5-hour" : weekly ? "weekly" : Providers.sentenceCase(kind).lowercased())"
      } else if session { "5-hour" } else if kind == "weekly_all" { "Weekly" } else { Providers.sentenceCase(kind) }
    return Limit(
      id: scoped.map { "\(kind):\($0)" } ?? (session ? "session" : kind),
      name: Clean.text(name, max: Clean.limitName) ?? name, left: Providers.percentLeft(used: used),
      resetsAt: reset(entry["resets_at"], now: now), window: session ? 5 * 3600 : weekly ? 7 * 86400 : nil,
      stops: scoped == nil && (session || kind == "weekly_all"), step: precise == nil ? 1 : 0.1)
  }

  /// `{is_enabled, monthly_limit, used_credits, decimal_places, currency}` in minor units: an add-on, never stopping.
  private static func extraUsage(_ extra: JSONObject) -> Limit? {
    guard extra.bool("is_enabled") == true, let cap = extra.number("monthly_limit"), cap > 0 else { return nil }
    let scale = pow(10, min(max(extra.number("decimal_places") ?? 2, 0), 6))
    let used = extra.number("used_credits") ?? 0
    let currency = Clean.text(extra.string("currency")?.uppercased(), max: 3) ?? "USD"
    return Limit(
      id: "extra_usage", name: "Extra usage", unit: .money(currency), left: max(cap - used, 0) / scale,
      total: cap / scale, stops: false, addOn: true)
  }

  /// `resets_at` wobbles by about a second around the minute it means.
  private static func reset(_ value: Any?, now: Date) -> Date? {
    JSON.reset(value, now: now).map { Date(timeIntervalSince1970: ($0.timeIntervalSince1970 / 60).rounded() * 60) }
  }
}

/// ChatGPT, at `chatgpt.com`. Every reply names its own account, which settles the identity.
nonisolated enum ChatGPT {
  static let usageURL = URL(string: "https://chatgpt.com/backend-api/wham/usage")!

  static func fetch(_ login: Login, now: Date) async throws(Failure) -> Fetched {
    let secret = try Providers.secret(login)
    let headers = login.chatgptAccount.map { ["ChatGPT-Account-Id": $0] } ?? [:]
    let body = try await Request.send(usageURL, secret: secret, headers: headers, oauth: true)
    let json = JSON.object(body)
    return Fetched(limits: limits(json, now: now), identity: identity(json))
  }

  /// `{rate_limit: {primary_window, secondary_window}, additional_rate_limits: [{limit_name or metered_feature,
  /// rate_limit}], credits: {has_credits, unlimited, balance}}`, each window `{used_percent, limit_window_seconds,
  /// reset_at (unix s)}`. The main windows stop the account; additional ones don't; credits are an add-on.
  static func limits(_ json: JSONObject?, now: Date) -> [Limit] {
    guard let json else { return [] }
    var limits = windows(json.object("rate_limit"), prefix: nil, stops: true, now: now)
    for extra in json.objects("additional_rate_limits") {
      guard let name = Clean.text(extra.string("limit_name") ?? extra.string("metered_feature"), max: 40) else {
        continue
      }
      limits += windows(extra.object("rate_limit"), prefix: Providers.sentenceCase(name), stops: false, now: now)
    }
    if let credits = json.object("credits"), credits.bool("has_credits") == true, credits.bool("unlimited") != true,
      let balance = credits.number("balance")
    {
      limits.append(Limit(id: "credits", name: "Credits", unit: .credits, left: max(balance, 0), stops: false,
                          addOn: true))
    }
    return limits
  }

  static func identity(_ json: JSONObject?) -> Identity? {
    guard let json else { return nil }
    var identity = Identity(
      email: Clean.text(json.string("email"), max: Clean.email), plan: json.string("plan_type").flatMap(plan))
    if let account = json.string("account_id"), let user = json.string("user_id") {
      identity.accountID = "chatgpt:\(account)/\(user)"
    }
    return identity
  }

  /// "team" is shown as "Business"; other plan types are capitalised.
  static func plan(_ type: String) -> String? {
    Clean.text(type == "team" ? "Business" : Providers.sentenceCase(type), max: Clean.plan)
  }

  /// A window's name from its length: about 5 h "5-hour", 24 h "Daily", 7 days "Weekly", 30 days "Monthly", else
  /// "N-hour" or "N-day". Zero or over a year is no window.
  static func windowName(_ seconds: TimeInterval) -> String? {
    guard seconds > 0, seconds <= 366 * 86400 else { return nil }
    let hours = seconds / 3600
    switch hours {
    case 4.5...5.5: return "5-hour"
    case 22...26: return "Daily"
    case 6.5 * 24...7.5 * 24: return "Weekly"
    case 28 * 24...31 * 24: return "Monthly"
    case ..<48: return "\(Int(hours.rounded()))-hour"
    default: return "\(Int((hours / 24).rounded()))-day"
    }
  }

  private static func windows(_ rateLimit: JSONObject?, prefix: String?, stops: Bool, now: Date) -> [Limit] {
    guard let rateLimit else { return [] }
    return ["primary_window", "secondary_window"].compactMap { key in
      guard let window = rateLimit.object(key), let used = window.number("used_percent"),
        let length = window.number("limit_window_seconds"), let name = windowName(length)
      else { return nil }
      let full = prefix.map { "\($0) \(name.lowercased())" } ?? name
      return Limit(
        id: [prefix, key].compactMap(\.self).joined(separator: ":"), name: Clean.text(full, max: Clean.limitName) ?? name,
        left: Providers.percentLeft(used: used), resetsAt: JSON.reset(window["reset_at"], now: now), window: length,
        stops: stops, step: used.rounded() == used ? 1 : 0.1)
    }
  }
}

/// Google AI, readable only while Antigravity runs: through its language server on this Mac, or `agy usage --json`.
nonisolated enum Google {
  static let service = "/exa.language_server_pb.LanguageServerService/"

  static func fetch(_ login: Login, checkIdentity: Bool, now: Date) async throws(Failure) -> Fetched {
    if let agy = login.agy {
      guard let output = await Subprocess.output(agy.path, ["usage", "--json"], timeout: .seconds(15)) else {
        throw .failed
      }
      return Fetched(limits: limits(JSON.object(output)?.object("command")?.object("data"), now: now))
    }
    let secret = try Providers.secret(login)
    guard let port = secret.issuer.port, let base = URL(string: "http://127.0.0.1:\(port)\(service)") else {
      throw .failed
    }
    let headers = ["Content-Type": "application/json"]
    let quota = try await Request.send(
      base.appending(path: "RetrieveUserQuotaSummary"), secret: secret, method: "POST",
      body: Data(#"{"forceRefresh":true}"#.utf8), headers: headers)
    var fetched = Fetched(limits: limits(JSON.object(quota)?.object("response"), now: now))
    if checkIdentity, !fetched.limits.isEmpty {
      let status = try? await Request.send(
        base.appending(path: "GetUserStatus"), secret: secret, method: "POST", body: Data("{}".utf8),
        headers: headers)
      fetched.identity = status.flatMap { identity(JSON.object($0)) }
    }
    return fetched
  }

  /// `{groups: [{displayName, buckets: [{bucketId, remainingFraction, window, resetTime, disabled}]}]}`, or the CLI's
  /// `{groups: [{name, buckets: [{id, remaining_fraction, window, reset_time}]}]}`. Buckets fold into pools ("Gemini",
  /// "Claude/GPT", else the group's name without " models"), each with a 5-hour and a weekly window.
  static func limits(_ json: JSONObject?, now: Date) -> [Limit] {
    guard let json else { return [] }
    var pooled: [String: Limit] = [:]
    var order: [String] = []
    for group in json.objects("groups") {
      let groupName = group.string("displayName") ?? group.string("name") ?? ""
      for bucket in group.objects("buckets") where bucket.bool("disabled") != true {
        let id = bucket.string("bucketId") ?? bucket.string("id") ?? ""
        let reset = JSON.reset(bucket["resetTime"] ?? bucket["reset_time"], now: now)
        // Zero values are left out of the reply, so a counting-down bucket with no fraction has nothing left; a full
        // one comes with a fraction of 1 and no reset.
        guard let fraction = bucket.number("remainingFraction") ?? bucket.number("remaining_fraction")
          ?? (reset != nil ? 0 : nil)
        else { continue }
        let pool =
          id.hasPrefix("gemini-") ? "Gemini" : id.hasPrefix("3p-") ? "Claude/GPT"
          : groupName.replacingOccurrences(of: " models", with: "", options: [.caseInsensitive, .anchored, .backwards])
        guard let poolName = Clean.text(pool, max: 12) else { continue }
        let weekly = (bucket.string("window") ?? "").lowercased() == "weekly"
        let key = "\(poolName.lowercased())-\(weekly ? "weekly" : "5h")"
        let limit = Limit(
          id: key, name: "\(poolName) \(weekly ? "weekly" : "5-hour")", left: min(max(fraction * 100, 0), 100),
          resetsAt: reset, window: weekly ? 7 * 86400 : 5 * 3600, pool: poolName, step: 0.1)
        if let known = pooled[key] {
          if limit.left < known.left { pooled[key] = limit }
        } else {
          pooled[key] = limit
          order.append(key)
        }
      }
    }
    return order.compactMap { pooled[$0] }
  }

  /// `{userStatus: {email, planStatus: {planInfo: {planName}}}}`.
  static func identity(_ json: JSONObject?) -> Identity? {
    guard let status = json?.object("userStatus"), let email = Clean.text(status.string("email"), max: Clean.email)
    else { return nil }
    let plan = status.object("planStatus")?.object("planInfo")?.string("planName")
    return Identity(accountID: "google:\(email.lowercased())", email: email, plan: Clean.text(plan, max: Clean.plan))
  }
}

/// OpenCode Go, at `opencode.ai`. A key says nothing about whose it is.
nonisolated enum OpenCodeGo {
  static let usageURL = URL(string: "https://opencode.ai/zen/go/v1/usage")!

  static func fetch(_ login: Login, now: Date) async throws(Failure) -> Fetched {
    let body = try await Request.send(usageURL, secret: try Providers.secret(login))
    let limits = limits(JSON.object(body), now: now)
    return Fetched(limits: limits, subscription: limits.first { $0.id == "monthly" }?.resetsAt)
  }

  /// `{usage: {rolling, weekly, monthly}}`, each `{percent (used), resetsAt, status}`; "rate-limited" means nothing
  /// is left. `rolling` is a 5-hour rolling window; a month is the calendar month before the reset.
  static func limits(_ json: JSONObject?, now: Date) -> [Limit] {
    guard let usage = json?.object("usage") else { return [] }
    let windows: [(key: String, name: String)] = [("rolling", "5-hour"), ("weekly", "Weekly"), ("monthly", "Monthly")]
    return windows.compactMap { key, name in
      guard let window = usage.object(key) else { return nil }
      let limited = window.string("status") == "rate-limited"
      guard let used = limited ? 100 : window.number("percent") else { return nil }
      // Kept to the second: two keys whose months reset at the same second are one subscription.
      let reset = JSON.reset(window["resetsAt"], now: now)
      let length: TimeInterval? =
        switch key {
        case "rolling": 5 * 3600
        case "weekly": 7 * 86400
        default:
          reset.flatMap { reset in
            month.date(byAdding: .month, value: -1, to: reset).map { reset.timeIntervalSince($0) }
          }
        }
      return Limit(
        id: key, name: name, left: Providers.percentLeft(used: used), resetsAt: reset, window: length,
        rolling: key == "rolling", step: used.rounded() == used ? 1 : 0.1)
    }
  }

  private static let month: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    return calendar
  }()
}

/// OpenRouter, at `openrouter.ai`: prepaid credits, and the key's own limit when it has one. Both are dollars and
/// both stop the account when spent.
nonisolated enum OpenRouter {
  static let creditsURL = URL(string: "https://openrouter.ai/api/v1/credits")!
  static let keyURL = URL(string: "https://openrouter.ai/api/v1/key")!

  static func fetch(_ login: Login, now: Date) async throws(Failure) -> Fetched {
    let secret = try Providers.secret(login)
    let credits = try await Request.send(creditsURL, secret: secret)
    var limits = self.credits(JSON.object(credits)).map { [$0] } ?? []
    // The key's limit is extra: the credits stand even when it can't be read now.
    if let key = try? await Request.send(keyURL, secret: secret), let limit = keyLimit(JSON.object(key), now: now) {
      limits.append(limit)
    }
    return Fetched(limits: limits)
  }

  /// `{data: {total_credits, total_usage}}`.
  static func credits(_ json: JSONObject?) -> Limit? {
    guard let data = json?.object("data"), let total = data.number("total_credits") else { return nil }
    let used = data.number("total_usage") ?? 0
    return Limit(id: "credits", name: "Credits", unit: .money("USD"), left: max(total - used, 0), total: max(total, 0))
  }

  /// `{data: {limit, limit_remaining, usage, budgets: [{scope: "key_limit", resets_at}]}}`, when the key has a limit.
  static func keyLimit(_ json: JSONObject?, now: Date) -> Limit? {
    guard let data = json?.object("data"), let cap = data.number("limit"), cap > 0 else { return nil }
    let left = data.number("limit_remaining") ?? cap - (data.number("usage") ?? 0)
    let reset = data.objects("budgets").first { $0.string("scope") == "key_limit" }.flatMap {
      JSON.reset($0["resets_at"], now: now)
    }
    return Limit(
      id: "key_limit", name: "Key limit", unit: .money("USD"), left: min(max(left, 0), cap), total: cap,
      resetsAt: reset)
  }
}
