import Foundation
import Testing
@testable import Turnscope

/// product.md's rules for urgency, the headline, sections, the menu bar and notices, through the snapshot and reducers.
@Suite struct RuleTests {
  // MARK: Urgency and headline

  @Test func urgencyFromTheLimitsThatStop() {
    let accounts: [(String, Provider, [Limit])] = [
      ("a", .claude, [percent("session", 0, resetIn: hour, window: 5 * hour)]),
      ("b", .claude, [percent("session", 10, resetIn: 4 * hour, window: 5 * hour)]),
      ("c", .claude, [percent("session", 90, resetIn: 4 * hour, window: 5 * hour),
                      percent("scoped", 0, resetIn: 4 * hour, window: 5 * hour, stops: false)]),
      ("d", .claude, [percent("session", 90, resetIn: hour, window: 5 * hour),
                      Limit(id: "extra", name: "Extra", unit: .money("USD"), left: 0, total: 50, stops: false,
                            addOn: true)]),
      ("e", .google, [percent("g-w", 0, resetIn: day, window: 7 * day, pool: "Gemini"),
                      percent("c-w", 80, resetIn: day, window: 7 * day, pool: "Claude/GPT")]),
      ("f", .google, [percent("g-w", 0, resetIn: day, window: 7 * day, pool: "Gemini"),
                      percent("c-w", 0, resetIn: 2 * day, window: 7 * day, pool: "Claude/GPT")]),
    ]
    let snapshot = Snapshot(of: state(accounts), at: now)
    let urgency = Dictionary(uniqueKeysWithValues: snapshot.rows.map { ($0.id, $0.urgency) })
    #expect(urgency == ["a": .out, "b": .low, "c": .low, "d": .ok, "e": .low, "f": .out])
    #expect(snapshot.row("f")?.backAt == now + day)
    #expect(snapshot.row("d")?.headlineLimit?.limit.id == "session")
  }

  @Test(arguments: [
    // Healthy: the stopping limit with the least left leads; ties go to the sooner reset.
    ([percent("weekly", 60, resetIn: 3 * day, window: 7 * day), percent("session", 80, resetIn: hour, window: 5 * hour)],
     "weekly"),
    ([percent("weekly", 50, resetIn: 3 * day, window: 7 * day), percent("session", 50, resetIn: hour, window: 5 * hour)],
     "session"),
    // A non-stopping limit leads only when it's the one running low.
    ([percent("session", 70, resetIn: hour, window: 5 * hour),
      percent("scoped", 5, resetIn: 3 * day, window: 7 * day, stops: false)], "scoped"),
    ([percent("session", 70, resetIn: hour, window: 5 * hour),
      percent("scoped", 40, resetIn: 3 * day, window: 7 * day, stops: false)], "session"),
  ])
  func headline(_ limits: [Limit], _ lead: String) {
    let snapshot = Snapshot(of: state([("x", .claude, limits)]), at: now)
    #expect(snapshot.row("x")?.headlineLimit?.limit.id == lead)
  }

  @Test func passedResetIsFullAgain() {
    let snapshot = Snapshot(of: state([("x", .claude, [percent("session", 0, resetIn: -minute, window: 5 * hour)])]),
                            at: now)
    #expect(snapshot.row("x")?.urgency == .ok)
    #expect(snapshot.row("x")?.limits.first?.limit.left == 100)
  }

  // MARK: Sections and the menu bar

  @Test func sectionsAndOrder() {
    var accounts: [(String, Provider, [Limit])] = (1...7).map {
      ("ready\($0)", .chatgpt, [percent("w", Double(90 - $0), resetIn: 3 * day, window: 7 * day)])
    }
    accounts.append(("used", .claude, [percent("session", 50, resetIn: hour, window: 5 * hour)]))
    accounts.append(("out", .claude, [percent("session", 0, resetIn: hour, window: 5 * hour)]))
    var state = state(accounts, sessions: ["used": [1]])
    state.accounts["ready7"]?.hidden = true
    state.accounts["pending"] = Account(provider: .claude)
    state.logins["src:pending"] = LoginRecord(agent: .codex, provider: .claude, fingerprint: "f", accountID: "pending")
    let snapshot = Snapshot(of: state, at: now)
    #expect(snapshot.sections.map(\.kind) == [.pending, .inUse, .ready, .out, .hidden])
    #expect(snapshot.sections.first { $0.kind == .ready }?.rows.count == 6)
    #expect(snapshot.sections.first { $0.kind == .ready }?.foldAfter == 4)
    #expect(snapshot.row("pending")?.status == .checking)
    #expect(snapshot.hiddenCount == 1)
  }

  @Test(arguments: [
    // (style, accounts as (id, left, out for), shown, more)
    (Settings.MenuBar.allInUse, [("a", 50.0, nil), ("b", 10, nil), ("c", 80, nil), ("d", 30, nil)],
     ["b", "d", "a"], 1),
    (.mostUrgent, [("a", 50, nil), ("b", 10, nil)], ["b"], 1),
    // Out for over five minutes makes room for in-use accounts that still work...
    (.allInUse, [("a", 50, nil), ("x", 0, 6 * minute)], ["a"], 0),
    // ...but not before then, and not when nothing else works.
    (.allInUse, [("a", 50, nil), ("x", 0, 2 * minute)], ["x", "a"], 0),
    (.allInUse, [("x", 0, 30 * minute)], ["x"], 0),
  ] as [(Settings.MenuBar, [(String, Double, TimeInterval?)], [String], Int)])
  func menuBar(_ style: Settings.MenuBar, _ accounts: [(String, Double, TimeInterval?)], _ shown: [String],
               _ more: Int) {
    var state = state(
      accounts.map { ($0.0, .claude, [percent("session", $0.1, resetIn: 2 * hour, window: 5 * hour)]) },
      sessions: Dictionary(uniqueKeysWithValues: accounts.map { ($0.0, [Int32(1)]) }),
      outFor: Dictionary(uniqueKeysWithValues: accounts.compactMap { id, _, out in out.map { (id, $0) } }))
    state.settings.menuBar = style
    let bar = Snapshot(of: state, at: now).menuBar
    #expect(bar.rows.map(\.id) == shown)
    #expect(bar.more == more)
  }

  @Test func outFirstSoonestBack() {
    let state = state(
      [("late", .claude, [percent("session", 0, resetIn: 3 * hour, window: 5 * hour)]),
       ("soon", .claude, [percent("session", 0, resetIn: hour, window: 5 * hour)]),
       ("low", .claude, [percent("session", 9, resetIn: 3 * hour, window: 5 * hour)])],
      sessions: ["late": [1], "soon": [2], "low": [3]])
    #expect(Snapshot(of: state, at: now).menuBar.rows.map(\.id) == ["soon", "late", "low"])
  }

  // MARK: Telling look-alikes apart

  @Test func whoTellsLookAlikesApart() {
    var state = state([
      ("p1", .chatgpt, [percent("w", 50)]), ("p2", .chatgpt, [percent("w", 60)]),
      ("t1", .claude, [percent("w", 50)]), ("t2", .claude, [percent("w", 60)]), ("solo", .google, [percent("w", 1)]),
    ])
    for id in ["p1", "p2"] { state.accounts[id]?.plan = "Plus" }
    state.accounts["p1"]?.email = "a@x.dev"
    state.accounts["p2"]?.email = "b@x.dev"
    for (id, team) in [("t1", "Studio"), ("t2", "Lab")] {
      state.accounts[id]?.plan = "Team"
      state.accounts[id]?.email = "a@x.dev"
      state.accounts[id]?.team = team
    }
    state.accounts["solo"]?.email = "a@x.dev"
    let who = Dictionary(uniqueKeysWithValues: Snapshot(of: state, at: now).rows.map { ($0.id, $0.who ?? "-") })
    #expect(who == ["p1": "a@x.dev", "p2": "b@x.dev", "t1": "Studio", "t2": "Lab", "solo": "-"])
  }

  // MARK: Notices

  /// Each notice fires once: an early reset, a "back" noticed after a restart and not again when the clock is set
  /// back, and a refused login once its sessions run, even when they start after the second refusal.
  @Test func noticesFireOnce() throws {
    let id = "chatgpt:a/u"
    var s = state([(id, .chatgpt, [percent("primary", 50, resetIn: hour, window: 5 * hour)])])
    func read(_ left: Double, resetIn: TimeInterval, at t: Date) -> [String] {
      let limit = percent("primary", left, resetIn: resetIn, window: 5 * hour)
      return s.apply(.success(Fetched(limits: [limit])), for: id, via: "src:\(id)", at: t, notices: true).map(\.key)
    }
    #expect(read(100, resetIn: 5 * hour, at: now) == ["early:primary:\(Int((now + hour).timeIntervalSince1970))"])
    #expect(read(100, resetIn: 5 * hour, at: now + minute).isEmpty)

    #expect(read(0, resetIn: 2 * hour, at: now + 2 * minute).isEmpty)
    #expect(s.noticeBack(at: now + 2 * minute).isEmpty)
    s = try Store.decoder.decode(State.self, from: Store.encoder.encode(s))
    #expect(s.noticeBack(at: now + 3 * hour).map(\.kind) == [.back])
    s.settleClock(at: now + hour)
    #expect(s.noticeBack(at: now + hour).isEmpty && s.noticeBack(at: now + 3 * hour).isEmpty)

    func refused(at t: Date) -> [NoticeEvent.Kind] {
      s.apply(.failure(.refused), for: id, via: "src:\(id)", at: t, notices: true).map(\.kind)
    }
    #expect(refused(at: now + 4 * hour).isEmpty && refused(at: now + 4 * hour + minute).isEmpty)
    s.logins["src:\(id)"]?.sessions = [42]
    #expect(refused(at: now + 5 * hour) == [.attention])
    #expect(refused(at: now + 6 * hour).isEmpty)
  }
}
