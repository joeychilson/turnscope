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

/// A throwaway home folder, removed when the test ends.
final class TempHome {
  let url: URL
  var path: String { url.path }

  init() throws {
    url = FileManager.default.temporaryDirectory.appending(path: "turnscope-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
  }

  deinit { try? FileManager.default.removeItem(at: url) }

  func write(_ relative: String, _ text: String, mode: Int = 0o644) throws {
    let file = url.appending(path: relative)
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
  }

  func read(_ relative: String) -> String? {
    (try? Data(contentsOf: url.appending(path: relative))).map { String(decoding: $0, as: UTF8.self) }
  }

  /// Every file, folder and link under the home folder, with its bytes and permissions.
  func snapshot() -> [String: String] {
    var out: [String: String] = [:]
    let fm = FileManager.default
    for case let relative as String in fm.enumerator(atPath: path)! {
      let full = path + "/" + relative
      let attributes = (try? fm.attributesOfItem(atPath: full)) ?? [:]
      let mode = attributes[.posixPermissions] as? Int ?? 0
      switch attributes[.type] as? FileAttributeType {
      case .typeSymbolicLink: out[relative] = "link → " + ((try? fm.destinationOfSymbolicLink(atPath: full)) ?? "")
      case .typeDirectory: out[relative] = "folder \(String(mode, radix: 8))"
      default: out[relative] = "\(String(mode, radix: 8)) " + (read(relative) ?? "")
      }
    }
    return out
  }
}
