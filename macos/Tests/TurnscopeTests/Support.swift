import Foundation
@testable import Turnscope

/// A fixed moment, so every rule is judged against the same clock.
let now = Date(timeIntervalSince1970: 1_796_000_000)
let minute: TimeInterval = 60, hour: TimeInterval = 3600, day: TimeInterval = 86400

/// English, UTC: wording that doesn't depend on the machine running the tests.
let english = Wording(locale: Locale(identifier: "en_US"), timeZone: TimeZone(identifier: "UTC")!)

func percent(_ id: String, _ left: Double, resetIn: TimeInterval? = nil, window: TimeInterval? = nil,
             stops: Bool = true, rolling: Bool = false, pool: String? = nil) -> Limit {
  Limit(id: id, name: id, left: left, resetsAt: resetIn.map { now + $0 }, window: window, rolling: rolling,
        stops: stops, pool: pool)
}

/// One account with a fresh reading and one login, in use when `sessions` or `usedAgo` say so.
func state(_ accounts: [(id: String, provider: Provider, limits: [Limit])], sessions: [String: [Int32]] = [:],
           usedAgo: [String: TimeInterval] = [:], outFor: [String: TimeInterval] = [:]) -> State {
  var state = State()
  for (id, provider, limits) in accounts {
    var account = Account(provider: provider)
    account.reading = Reading(at: now - 30, limits: limits)
    account.fetch.lastReached = now - 30
    account.lastUsedAt = usedAgo[id].map { now - $0 }
    account.outSince = outFor[id].map { now - $0 }
    state.accounts[id] = account
    let record = LoginRecord(
      agent: .claudeCode, provider: provider, fingerprint: Secret.fingerprint(of: id), binding: .confirmed(id),
      sessions: sessions[id] ?? [])
    state.logins["src:\(id)"] = record
    state.credentials[record.credentialKey] = CredentialState(lastTry: now - 30, transport: .ok)
  }
  return state
}

func object(_ text: String) -> JSONObject? {
  JSON.object(Data(text.utf8))
}
