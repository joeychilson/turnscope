import Foundation
import Testing
@testable import Turnscope

/// The state file is the person's nicknames, hidden accounts and settings: never lost, never half-written, and a
/// newer build's file is never overwritten.
@Suite struct StoreTests {
  let folder = FileManager.default.temporaryDirectory.appending(path: "turnscope-store-\(UUID().uuidString)")
  var url: URL { folder.appending(path: "Turnscope/state.json") }

  func write(_ text: String) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
  }

  func files() -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? []).sorted()
  }

  @Test func loadsLegacyStateWithUpdateCheckField() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    try write("""
      {
        "schema": 2,
        "settings": { "menuBar": "most-urgent", "notifyEarlyReset": true, "notifyBack": false, "notifyAttention": true, "updateAutomatically": false },
        "accounts": {},
        "logins": {},
        "madeConfig": {},
        "updateCheck": { "checkedAt": "2026-12-17T05:00:00.000Z", "latest": "0.1.3" },
        "installedAgents": ["claude-code"]
      }
      """)
    let (loaded, store) = Store.load(url, now: now)
    #expect(store.writable)
    #expect(loaded.settings.menuBar == .mostUrgent)
    #expect(loaded.settings.updateAutomatically == false)
    #expect(loaded.installedAgents == [.claudeCode])
  }

  @Test func roundTrips() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let original = sample(at: now)
    let (fresh, store) = Store.load(url, now: now)
    #expect(fresh == State() && store.writable)
    try store.save(original)
    let (loaded, again) = Store.load(url, now: now)
    #expect(loaded == original)
    #expect(again.writable)
    #expect(files() == ["state.json"])
  }

  @Test(arguments: ["{ not json", #"{"schema": 1, "accounts": {}}"#, #"{"schema": 2, "accounts": 7}"#, "",
                    #"{"schema": 1e300}"#])
  func setsAsideWhatItCantRead(_ text: String) throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    try write(text)
    let (state, store) = Store.load(url, now: now)
    #expect(state == State())
    #expect(store.writable)
    let aside = files().filter { $0 != "state.json" }
    #expect(aside.count == 1)
    #expect(aside.first?.hasPrefix("state-") == true)
    let kept = try String(contentsOf: url.deletingLastPathComponent().appending(path: aside[0]), encoding: .utf8)
    #expect(kept == text)
  }

  @Test func leavesANewerFormatAlone() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let newer = #"{"schema": 3, "accounts": {"x": {"future": true}}}"#
    try write(newer)
    let (state, store) = Store.load(url, now: now)
    #expect(state == State())
    #expect(!store.writable)
    try store.save(sample(at: now))
    #expect(try String(contentsOf: url, encoding: .utf8) == newer)
    #expect(files() == ["state.json"])
  }

  @Test func theCommandWhileTheAppRunsSetsNothingAside() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    try write("garbage")
    let (_, store) = Store.load(url, setAside: false, now: now)
    #expect(!store.writable)
    #expect(files() == ["state.json"])
  }

  @Test @MainActor func handoverSavesPendingChangesAndRejectsLateWrites() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = Store(url: url, writable: true)
    let engine = Engine(state: State(), store: store, mode: .app)
    engine.start()
    engine.update { $0.settings.menuBar = .mostUrgent }
    engine.stop()
    #expect(Store.load(url).0.settings.menuBar == .mostUrgent)

    var successor = engine.state
    successor.settings.notifyBack = false
    try store.save(successor)
    engine.update { $0.settings.notifyAttention = false }
    engine.flush()
    #expect(Store.load(url).0 == successor)
  }

  @Test func savesAtomically() throws {
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = Store(url: url, writable: true)
    try store.save(sample(at: now))
    let inode = try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? Int
    try store.save(sample(at: now + 60))
    // A new file renamed over the old one, never the old one rewritten in place.
    #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? Int != inode)
    #expect(files() == ["state.json"])
  }

  /// A state with every kind of field set: settings, a nickname, a hidden key, history, notices and logins.
  func sample(at moment: Date) -> State {
    let credits = Limit(id: "credits", name: "Credits", unit: .money("USD"), left: 3.5, total: 10)
    var sample = state([("a", .claude, [percent("session", 40, resetIn: hour, window: 5 * hour)]),
                        ("b", .openrouter, [credits])],
                       sessions: ["a": [12, 13]], usedAgo: ["a": minute])
    sample.settings.menuBar = .mostUrgent
    sample.settings.notifyBack = false
    sample.accounts["a"]?.nickname = "Work"
    sample.accounts["a"]?.history["session"] = [Sample(at: moment - hour, left: 60.5)]
    sample.accounts["a"]?.notices.outUntil = moment + 0.25
    sample.accounts["b"]?.hidden = true
    sample.accounts["b"]?.keyHint = "sk-or-v1-…3333"
    sample.firstScanAt = moment - day
    sample.installedAgents = [.claudeCode, .pi]
    sample.logins["src:a"]?.condition = .expired
    return sample
  }
}
