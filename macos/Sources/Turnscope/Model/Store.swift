import Darwin
import Foundation

/// The state file: one JSON file in Application Support, replaced atomically. A file that can't be read, or one in
/// another schema, is set aside under a dated name and never overwritten; one from a newer version is left alone and
/// the state lives in memory only.
nonisolated struct Store: Sendable {
  let url: URL
  /// False when the file on disk belongs to a newer version: nothing is saved over it.
  let writable: Bool

  static let defaultURL = Env.support.appending(path: "state.json")

  var fileStatus: String { !FileStamp.exists(url) ? "missing" : writable ? "ok" : "unreadable or newer" }

  /// Reads the state. `setAside` is false for the command while the app runs: the app's file is the app's to manage.
  static func load(_ url: URL = defaultURL, setAside: Bool = true, now: Date = Env.now()) -> (State, Store) {
    guard FileStamp.exists(url) else { return (State(), Store(url: url, writable: true)) }
    let data = try? Data(contentsOf: url)
    let object = data.flatMap(JSON.object)
    let schema = object?.number("schema").flatMap { Int(exactly: $0) }
    if let schema, schema > State.currentSchema { return (State(), Store(url: url, writable: false)) }
    let current = schema == 2 ? object.flatMap { try? JSONSerialization.data(withJSONObject: upgraded($0)) } : data
    if let current, let state = try? decoder.decode(State.self, from: current), state.schema == State.currentSchema {
      return (state, Store(url: url, writable: true))
    }
    guard setAside else { return (State(), Store(url: url, writable: false)) }
    let aside = asideURL(for: url, at: now)
    guard (try? FileManager.default.moveItem(at: url, to: aside)) != nil else {
      return (State(), Store(url: url, writable: false))
    }
    return (State(), Store(url: url, writable: true))
  }

  func save(_ state: State) throws {
    guard writable else { return }
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Self.encoder.encode(state).write(to: url, options: .atomic)
  }

  /// A file from 0.2.0 or earlier (schema 2) as this version writes it. What it kept per account about failed reads
  /// goes to that account's logins.
  private static func upgraded(_ old: JSONObject) -> JSONObject {
    var new = old, credentials = JSONObject()
    let accounts = old.object("accounts") ?? [:]
    let logins = (old.object("logins") ?? [:]).compactMapValues { $0 as? JSONObject }
    new["schema"] = State.currentSchema
    new["accounts"] = accounts.mapValues { value in
      guard var account = value as? JSONObject, var notices = account.object("notices") else { return value }
      for mark in ["lastEarlyReset", "lastBack", "lastAttention"] { notices[mark] = notices["last"] }
      account["notices"] = notices
      return account
    }
    // A secret found in two places keeps the most refusals.
    for (source, login) in logins.sorted(by: { $0.value.number("refusals") ?? 0 < $1.value.number("refusals") ?? 0 }) {
      let id = login.string("accountID") ?? "", fetch = accounts.object(id)?.object("fetch") ?? [:]
      let refusals = login.number("refusals") ?? 0, outcome = fetch.string("outcome")
      let alone = logins.values.count { $0.string("accountID") == id } == 1
      var credential = fetch
      credential["rejection"] = refusals > 0 ? ["refused": ["_0": refusals]]
        : outcome == "expired" && alone ? ["expired": [:]] : ["none": [:]]
      credential["transport"] = outcome.map { ["ok", "offline", "paused"].contains($0) ? $0 : "failed" }
      credentials["\(login.string("provider") ?? ""):\(login.string("fingerprint") ?? "")"] = credential
      let binding = id.contains(":~") ? "placeholder" : login.bool("identityUnconfirmed") == true ? "provisional" : "confirmed"
      new["logins"] = (new.object("logins") ?? [:]).merging([source: login.merging(["binding": [binding: ["_0": id]]]) { $1 }]) { $1 }
    }
    new["credentials"] = credentials
    return new
  }

  static func asideURL(for url: URL, at now: Date) -> URL {
    let parts = Calendar(identifier: .gregorian).dateComponents(in: .current, from: now)
    let stamp = String(format: "%04d-%02d-%02d-%02d%02d%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0,
                       parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0)
    let folder = url.deletingLastPathComponent()
    let name = url.deletingPathExtension().lastPathComponent
    var candidate = folder.appending(path: "\(name)-\(stamp).json")
    var counter = 2
    while FileStamp.exists(candidate) {
      candidate = folder.appending(path: "\(name)-\(stamp)-\(counter).json")
      counter += 1
    }
    return candidate
  }

  // Dates keep their fractions: OpenCode Go's subscriptions are told apart to the second.
  static let encoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .custom { date, encoder in
      var container = encoder.singleValueContainer()
      try container.encode(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }
    return encoder
  }()

  static let decoder: JSONDecoder = {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .custom { decoder in
      let text = try decoder.singleValueContainer().decode(String.self)
      guard let date = JSON.date(text) else {
        throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not a date"))
      }
      return date
    }
    return decoder
  }()
}

/// A `flock` on a file in Application Support, released when this is deallocated or the process ends.
/// `app.lock` is held while the app runs (a second copy exits; the command reads the app's saved state instead of
/// asking providers). `refresh.lock` lets one command at a time refresh; the rest wait and reuse its readings.
/// The holder writes its pid into the file, so a newcomer can tell which copy holds it.
nonisolated final class FileLock: Sendable {
  static let app = Env.support.appending(path: "app.lock")
  static let refresh = Env.support.appending(path: "refresh.lock")

  private let descriptor: Int32

  private init(holding descriptor: Int32) {
    self.descriptor = descriptor
    let pid = Array("\(getpid())\n".utf8)
    if ftruncate(descriptor, 0) == 0 { _ = pwrite(descriptor, pid, pid.count, 0) }
  }

  deinit { close(descriptor) }

  static func take(_ url: URL) -> FileLock? {
    guard let descriptor = open(url) else { return nil }
    guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
      close(descriptor)
      return nil
    }
    return FileLock(holding: descriptor)
  }

  @concurrent static func wait(_ url: URL) async -> FileLock? {
    guard let descriptor = open(url) else { return nil }
    while flock(descriptor, LOCK_EX) != 0 {
      guard errno == EINTR else {
        close(descriptor)
        return nil
      }
    }
    return FileLock(holding: descriptor)
  }

  static func isHeld(_ url: URL) -> Bool {
    guard FileStamp.exists(url), let descriptor = open(url) else { return false }
    defer { close(descriptor) }
    return flock(descriptor, LOCK_SH | LOCK_NB) != 0 && errno == EWOULDBLOCK
  }

  static func holder(_ url: URL) -> pid_t? {
    guard isHeld(url), let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
    return pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines))
  }

  private static func open(_ url: URL) -> Int32? {
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let descriptor = Darwin.open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
    return descriptor >= 0 ? descriptor : nil
  }
}
