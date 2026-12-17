import Foundation
import Observation

/// Owns the state and the snapshot everything shows. It looks for logins every 30 s, reads each account on its
/// schedule, applies what comes back through the pure reducers, saves about a second after a change, and hands
/// notices to `post`. The app runs it with `start()`; the command runs `refreshOnce()` when the app isn't running.
///
/// Observe `snapshot`, `lookingForLogins`, `refreshing` and `settings`; each is replaced only when it changes.
@MainActor @Observable final class Engine {
  enum Mode {
    /// Runs for good and decides notices.
    case app
    /// One pass for the command or the limits tool: never notifies, and saves only when told to.
    case command
  }

  /// What the panel, menu bar, command and limits tool show. Recomputed on each change and each clock minute.
  private(set) var snapshot: Snapshot
  private(set) var lookingForLogins: Bool
  private(set) var refreshing = false
  private(set) var settings: Settings

  /// Posts a notice (the app sets this; a newer notice for the same `accountID` replaces the last).
  @ObservationIgnored var post: ((Notice) -> Void)?

  /// Everything remembered. Change it only through the methods below, so it's saved and the snapshot follows.
  @ObservationIgnored private(set) var state: State
  @ObservationIgnored let store: Store
  @ObservationIgnored private let mode: Mode
  /// A fixed clock (`TURNSCOPE_NOW`) freezes the world: no scans, no reads.
  @ObservationIgnored private let frozen: Bool
  @ObservationIgnored private let scanner = LoginScanner()
  /// The last scan's logins by where they were found. Secrets live here, in memory only.
  @ObservationIgnored private var found: [String: Login] = [:]
  @ObservationIgnored private var inFlight: Set<String> = []
  @ObservationIgnored private var reads: [String: Task<Void, Never>] = [:]
  /// Accounts to read at once (a renewed token).
  @ObservationIgnored private var urgent: Set<String> = []
  @ObservationIgnored private var panelOpen = false
  @ObservationIgnored private var readAllAfter: Date?
  @ObservationIgnored private var nextScan = Date.distantPast
  @ObservationIgnored private var loop: Task<Void, Never>?
  @ObservationIgnored private var sleeper: Task<Void, Never>?
  @ObservationIgnored private var saving: Task<Void, Never>?
  @ObservationIgnored private var refreshTimer: Task<Void, Never>?
  /// What the file holds: a pass that changed nothing writes nothing.
  @ObservationIgnored private var saved: State

  init(state: State, store: Store, mode: Mode) {
    self.state = state
    saved = state
    self.store = store
    self.mode = mode
    frozen = Env.fixedNow != nil
    lookingForLogins = !frozen
    settings = state.settings
    snapshot = Snapshot(of: state, at: Env.now())
  }

  // MARK: Running

  func start() {
    guard loop == nil else { return }
    loop = Task { await run() }
  }

  func stop() {
    loop?.cancel()
    sleeper?.cancel()
    refreshTimer?.cancel()
    reads.values.forEach { $0.cancel() }
    flush()
    loop = nil
    sleeper = nil
    refreshTimer = nil
    reads.removeAll()
    inFlight.removeAll()
    if refreshing { refreshing = false }
  }

  /// One pass for the command and the limits tool: look for logins, read every account whose reading is older than a
  /// minute, wait for the answers. Saving is left to the caller (`flush()`), who knows whether the app started.
  func refreshOnce() async {
    guard !frozen else { return }
    await scan()
    let dueReads = due(at: Env.now(), maxAge: Schedule.command)
    await withTaskGroup(of: Void.self) { group in
      for (id, login) in dueReads {
        beginRead(id)
        group.addTask { await self.finishRead(id, login) }
      }
    }
    refreshSnapshot()
  }

  func flush() {
    // A suspended read or config change can finish after handover. Only the new app may save then.
    guard mode == .command || loop != nil else { return }
    saving?.cancel()
    saving = nil
    guard store.writable, state != saved else { return }
    do {
      try store.save(state)
      saved = state
    } catch {
      // Kept in memory; the next change tries again.
    }
  }

  // MARK: Triggers the app calls

  func panelOpened() {
    panelOpen = true
    poke()
  }

  func panelClosed() { panelOpen = false }

  /// On wake, and when the network comes back: look again and read at once, retrying anything whose last try never
  /// reached its provider.
  func wake() {
    readAllAfter = Env.now()
    nextScan = .distantPast
    poke()
  }

  // MARK: Changes the UI makes

  func update(_ change: (inout State) -> Void) {
    var next = state
    change(&next)
    guard next != state else { return }
    state = next
    changed()
  }

  func setNickname(_ text: String, for id: String) {
    let trimmed = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Clean.nickname))
    update { $0.accounts[id]?.nickname = trimmed.isEmpty ? nil : trimmed }
  }

  // MARK: The loop

  private func run() async {
    while !Task.isCancelled {
      if !frozen {
        if Env.now() >= nextScan {
          await scan()
          guard !Task.isCancelled else { return }
          nextScan = Env.now() + Schedule.scanEvery
        }
        for (id, login) in due(at: Env.now(), maxAge: panelOpen ? Schedule.panelOpen : nil) {
          beginRead(id)
          reads[id] = Task { await finishRead(id, login) }
        }
      }
      refreshSnapshot()
      await sleep(until: nextWake())
    }
  }

  private func scan() async {
    let scan = await scanner.scan()
    found = Dictionary(scan.logins.map { ($0.source, $0) }, uniquingKeysWith: { first, _ in first })
    let now = Env.now()
    state.settleClock(at: now)
    urgent.formUnion(state.apply(scan, at: now))
    lookingForLogins = false
    changed()
  }

  private func due(at now: Date, maxAge: TimeInterval?) -> [(String, Login)] {
    state.accounts.keys.sorted().compactMap { id in
      guard !inFlight.contains(id), let source = state.preferredSource(of: id), let login = found[source],
        let next = Schedule.next(id, in: state, at: now, maxAge: maxAge,
                                 readAllAfter: urgent.contains(id) ? now : readAllAfter),
        next <= now
      else { return nil }
      return (id, login)
    }
  }

  /// Marks `id` in flight before yielding, so `nextWake()` never schedules an immediate wake for a read just started.
  private func beginRead(_ id: String) {
    inFlight.insert(id)
    urgent.remove(id)
    updateRefreshing()
  }

  private func finishRead(_ id: String, _ login: Login) async {
    let checkIdentity = Schedule.checksIdentity(id, in: state, via: login.source, at: Env.now())
    let result: Result<Fetched, Failure>
    do {
      result = .success(try await Providers.fetch(login, checkIdentity: checkIdentity, now: Env.now()))
    } catch {
      result = .failure(error)
    }
    inFlight.remove(id)
    reads.removeValue(forKey: id)
    guard !Task.isCancelled else {
      if inFlight.isEmpty { updateRefreshing() }
      return
    }
    updateRefreshing()
    let now = Env.now()
    state.settleClock(at: now)
    changed(state.apply(result, for: id, via: login.source, at: now, notices: mode == .app))
    poke()
  }

  /// The next scan, the next read due, or the next clock minute (countdowns), whichever is first.
  private func nextWake() -> Date {
    let now = Env.now()
    let minute = Date(timeIntervalSince1970: (now.timeIntervalSince1970 / 60).rounded(.down) * 60 + 60)
    guard !frozen else { return minute }
    let maxAge = panelOpen ? Schedule.panelOpen : nil
    let reads = state.accounts.keys.compactMap {
      inFlight.contains($0) || found[state.preferredSource(of: $0) ?? ""] == nil
        ? nil : Schedule.next($0, in: state, at: now, maxAge: maxAge, readAllAfter: readAllAfter)
    }
    return ([nextScan, minute] + reads).min() ?? minute
  }

  private func sleep(until date: Date) async {
    let seconds = max(date.timeIntervalSince(Env.now()), 0.05)
    let sleeper = Task { _ = try? await Task.sleep(for: .seconds(seconds), tolerance: .milliseconds(500)) }
    self.sleeper = sleeper
    await sleeper.value
  }

  private func poke() { sleeper?.cancel() }

  // MARK: After a change

  private func changed(_ events: [NoticeEvent] = []) {
    refreshSnapshot(events)
    scheduleSave()
  }

  private func scheduleSave() {
    guard mode == .app, loop != nil, saving == nil else { return }
    saving = Task {
      guard (try? await Task.sleep(for: .seconds(1))) != nil else { return }
      saving = nil
      flush()
    }
  }

  /// A new snapshot for the current minute, with the "back" notices a passed reset brings, then the notices posted.
  private func refreshSnapshot(_ events: [NoticeEvent] = []) {
    let now = Env.now()
    var events = events
    if mode == .app {
      let before = state.accounts
      events += state.noticeBack(at: now)
      if state.accounts != before { scheduleSave() }
    }
    let next = Snapshot(of: state, at: now)
    if next != snapshot { snapshot = next }
    if settings != state.settings { settings = state.settings }
    for event in events {
      if let notice = Wording.current.notice(event, in: next) { post?(notice) }
    }
  }

  private func updateRefreshing() {
    if inFlight.isEmpty {
      refreshTimer?.cancel()
      refreshTimer = nil
      if refreshing { refreshing = false }
    } else if refreshTimer == nil, !refreshing {
      refreshTimer = Task {
        guard (try? await Task.sleep(for: .seconds(1))) != nil else { return }
        refreshTimer = nil
        refreshing = !inFlight.isEmpty
      }
    }
  }
}
