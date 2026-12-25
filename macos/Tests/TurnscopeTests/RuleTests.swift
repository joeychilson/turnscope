import Foundation
import Testing
@testable import Turnscope

/// Rules for urgency, the headline, sections, the menu bar and notices, through the snapshot and reducers.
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
    state.logins["src:pending"] = LoginRecord(agent: .codex, provider: .claude, fingerprint: "f",
                                              binding: .confirmed("pending"))
    let snapshot = Snapshot(of: state, at: now)
    #expect(snapshot.sections.map(\.kind) == [.inUse, .ready, .out, .pending, .hidden])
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

  /// Each notice fires once: an early reset (never rolling), a "back" noticed after a restart and not again when the
  /// clock is set back, and an attention notice (refused or sign-in-again) as soon as a session runs.
  @Test func noticesFireOnce() throws {
    let id = "chatgpt:a/u"
    var s = state([(id, .chatgpt, [percent("primary", 50, resetIn: hour, window: 5 * hour)])])
    func read(_ left: Double, resetIn: TimeInterval, rolling: Bool = false, at t: Date) -> [String] {
      let limit = percent("primary", left, resetIn: resetIn, window: 5 * hour, rolling: rolling)
      return s.apply(.success(Fetched(limits: [limit])), for: id, via: "src:\(id)", at: t, notices: true).map(\.key)
    }
    func reconcile(at t: Date) -> [NoticeEvent.Kind] {
      s.reconcileNotices(for: Snapshot(of: s, at: t)).map(\.kind)
    }
    #expect(read(100, resetIn: 5 * hour, at: now) == ["early:primary:\(Int((now + hour).timeIntervalSince1970))"])
    #expect(read(100, resetIn: 5 * hour, at: now + minute).isEmpty)

    // Rolling windows never trigger early-reset notices when they refill.
    _ = read(40, resetIn: 2 * hour, rolling: true, at: now + 2 * minute)
    #expect(read(100, resetIn: 2 * hour, rolling: true, at: now + 3 * minute).isEmpty)

    #expect(read(0, resetIn: 2 * hour, at: now + 4 * minute).isEmpty)
    #expect(reconcile(at: now + 4 * minute).isEmpty)
    s = try Store.decoder.decode(State.self, from: Store.encoder.encode(s))
    #expect(reconcile(at: now + 3 * hour) == [.back])
    s.settleClock(at: now + hour)
    #expect(reconcile(at: now + hour).isEmpty && reconcile(at: now + 3 * hour).isEmpty)

    // Two refusals put the account in needs-attention; once a session starts, attention fires immediately and once.
    #expect(s.apply(.failure(.refused), for: id, via: "src:\(id)", at: now + 4 * hour, notices: true).isEmpty)
    #expect(s.apply(.failure(.refused), for: id, via: "src:\(id)", at: now + 4 * hour + minute, notices: true).isEmpty)
    #expect(reconcile(at: now + 4 * hour + minute).isEmpty)
    s.logins["src:\(id)"]?.sessions = [42]
    #expect(reconcile(at: now + 4 * hour + 2 * minute) == [.attention])
    #expect(reconcile(at: now + 4 * hour + 3 * minute).isEmpty)

    // Sign-in-again (expired refresh token) also fires attention when sessions run.
    let id2 = "claude:o/u"
    var s2 = state([(id2, .claude, [percent("session", 50, resetIn: hour, window: 5 * hour)])], sessions: [id2: [99]])
    s2.logins["src:\(id2)"]?.condition = .signInAgain
    #expect(s2.reconcileNotices(for: Snapshot(of: s2, at: now)).map(\.kind) == [.attention])
  }

  /// Switching accounts on a non-self-identifying login (provisional binding) never overwrites or folds the old
  /// confirmed account, and folding a placeholder into an existing account preserves its pace history and `outSince`.
  @Test func provisionalRebindAndPlaceholderFold() {
    let a = "claude:org-a/user-a", b = "claude:org-b/user-b"
    var s = state([(a, .claude, [percent("session", 80, resetIn: 3 * hour, window: 5 * hour)])])
    s.accounts[a]?.nickname = "Work"
    s.accounts[a]?.email = "a@x.dev"
    s.accounts[a]?.history["session"] = [Sample(at: now - 1800, left: 90), Sample(at: now - 30, left: 80)]
    let oldSource = "opencode:anthropic"
    s.logins[oldSource] = LoginRecord(agent: .opencode, provider: .claude, fingerprint: "fp-a",
                                      binding: .confirmed(a))

    // Token changes in opencode without self-declared accountID → provisional on `a`, fresh credential (no backoff).
    let loginB = Login(source: oldSource, agent: .opencode, provider: .claude,
                       secret: Secret("tok-b", issuer: .anthropic))
    let existingA = Login(source: "src:\(a)", agent: .claudeCode, provider: .claude,
                          secret: Secret("tok-a", issuer: .anthropic), sessions: [7], accountID: a)
    s.apply(Scan(logins: [existingA, loginB], installed: [.claudeCode, .opencode]), at: now)
    #expect(s.logins[oldSource]?.binding == .provisional(a))
    // Untried provisional token gets priority to confirm its account instead of starving behind Claude Code's session.
    #expect(s.preferredSource(of: a) == oldSource)

    // Usage without confirmed identity must not pollute account `a`.
    _ = s.apply(.success(Fetched(limits: [percent("session", 10, resetIn: hour, window: 5 * hour)], identity: nil)),
                for: a, via: oldSource, at: now + 10, notices: false)
    #expect(s.accounts[a]?.reading?.limits.first?.left == 80)

    // Confirmed identity for `b` rebinds `opencode:anthropic` to `b` while leaving `a` and its Claude Code login intact.
    let fetchedB = Fetched(limits: [percent("session", 10, resetIn: hour, window: 5 * hour)],
                           identity: Identity(accountID: b, email: "b@x.dev", plan: "Pro"))
    _ = s.apply(.success(fetchedB), for: a, via: oldSource, at: now + 20, notices: false)
    #expect(s.accounts[a]?.nickname == "Work" && s.accounts[a]?.email == "a@x.dev")
    #expect(s.accounts[a]?.reading?.limits.first?.left == 80)
    #expect(s.logins["src:\(a)"]?.accountID == a)
    #expect(s.logins[oldSource]?.binding == .confirmed(b))
    #expect(s.accounts[b]?.reading?.limits.first?.left == 10 && s.accounts[b]?.email == "b@x.dev")

    // Folding a placeholder into existing account `a` preserves `a`'s history instead of wiping it.
    let piLogin = Login(source: "pi:anthropic", agent: .pi, provider: .claude,
                        secret: Secret("tok-pi", issuer: .anthropic))
    s.apply(Scan(logins: [existingA, loginB, piLogin], installed: [.claudeCode, .opencode, .pi]), at: now + 30)
    let placeholderID = s.logins["pi:anthropic"]!.accountID
    #expect(s.logins["pi:anthropic"]?.binding.isPlaceholder == true)
    let fetchedA = Fetched(limits: [percent("session", 70, resetIn: 3 * hour, window: 5 * hour)],
                           identity: Identity(accountID: a, email: "a@x.dev"))
    _ = s.apply(.success(fetchedA), for: placeholderID, via: "pi:anthropic", at: now + 40, notices: false)
    #expect(s.accounts[placeholderID] == nil)
    #expect(s.accounts[a]?.history["session"]?.map(\.left) == [90, 80, 70])
  }

  /// A login renewed while it's being read still spent Claude's five minutes, and its numbers are still the account's
  /// unless the login was someone else's.
  @Test func aLateReplyCountsForTheAccount() {
    let id = "claude:o/u", late = now + hour
    func replied(_ result: Result<Fetched, Failure>, confirmed: Bool = true) -> State {
      var s = state([(id, .claude, [percent("session", 80, resetIn: 3 * hour, window: 5 * hour)])])
      s.logins["src:\(id)"]?.fingerprint = "renewed"
      _ = s.applyLate(result, for: id, confirmed: confirmed, at: late, notices: false)
      return s
    }
    let limits = [percent("session", 70, resetIn: 3 * hour, window: 5 * hour)]
    for (s, left) in [
      (replied(.success(Fetched(limits: limits))), 70.0), (replied(.failure(.expired)), 80),
      (replied(.success(Fetched(limits: limits)), confirmed: false), 80),
    ] {
      #expect(s.accounts[id]?.reading?.limits.first?.left == left)
      #expect(Schedule.next(id, in: s, at: late) == late + Schedule.floor)
      #expect(s.credentials["claude:renewed"] == nil)
    }
    // Offline never reached Claude, and someone else's login wasn't this account: the renewed one is read at once.
    let other = Fetched(limits: limits, identity: Identity(accountID: "claude:o/other"))
    for s in [replied(.failure(.offline)), replied(.success(other))] {
      #expect(s.accounts[id]?.reading?.limits.first?.left == 80)
      #expect(Schedule.next(id, in: s, at: late)! <= late)
    }
  }

  /// Credential health is shared by `(provider, fingerprint)`, prefers healthy > expired > refused, and never lets
  /// one stale broken login hide an actively used healthy login.
  @Test func credentialHealthAndPreferredLogin() {
    let id = "chatgpt:a/u"
    var s = state([(id, .chatgpt, [percent("primary", 60, resetIn: 2 * hour, window: 5 * hour)])], sessions: [id: [1]])
    // Add a broken refused login in Codex alongside the healthy login.
    let bad = LoginRecord(agent: .codex, provider: .chatgpt, fingerprint: "bad-fp", binding: .confirmed(id))
    s.logins["codex"] = bad
    s.credentials[bad.credentialKey] = CredentialState(rejection: .refused(2), lastTry: now, transport: .failed, failures: 2)
    let snap = Snapshot(of: s, at: now)
    #expect(snap.row(id)?.section == .inUse)
    #expect(snap.row(id)?.status == nil)

    // When only expired vs refused remain, renewable expired beats refused.
    s.logins["src:\(id)"]?.condition = .expired
    #expect(s.preferredSource(of: id) == "src:\(id)")

    // Two agents sharing one secret share refusal count (2 total, not 4).
    var shared = State()
    shared.accounts[id] = Account(provider: .chatgpt)
    shared.logins["codex"] = LoginRecord(agent: .codex, provider: .chatgpt, fingerprint: "same", binding: .confirmed(id))
    shared.logins["pi:openai"] = LoginRecord(agent: .pi, provider: .chatgpt, fingerprint: "same", binding: .confirmed(id))
    _ = shared.apply(.failure(.refused), for: id, via: "codex", at: now, notices: false)
    _ = shared.apply(.failure(.refused), for: id, via: "pi:openai", at: now + 60, notices: false)
    #expect(shared.health(of: shared.logins["codex"]!) == .needsSignIn)
    #expect(shared.health(of: shared.logins["pi:openai"]!) == .needsSignIn)
  }

  /// A stale pre-reset reading right after `resetsAt` does not mark an idle account as in use, and an exhausted
  /// account without a reset time still reports itself as out.
  @Test func staleResetAndNoResetOutage() {
    let id = "claude:o/u"
    var s = state([(id, .claude, [percent("session", 60, resetIn: 0, window: 5 * hour)])])
    _ = s.apply(.success(Fetched(limits: [percent("session", 60, resetIn: 0, window: 5 * hour)])),
                for: id, via: "src:\(id)", at: now + 5, notices: false)
    #expect(s.accounts[id]?.lastUsedAt == nil)

    let orID = "openrouter:abc"
    let orState = state([(orID, .openrouter, [Limit(id: "credits", name: "Credits", unit: .money("USD"), left: 0, total: 20)])])
    let row = Snapshot(of: orState, at: now).row(orID)!
    #expect(row.isOut && row.backAt == nil)
    #expect(english.brief(row, at: now).hasPrefix("out"))
    #expect(english.line(row, at: now).contains(": out,"))
  }
}
