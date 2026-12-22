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
  /// Accounts being read now.
  @ObservationIgnored private var reading: Set<String> = []
  @ObservationIgnored private var panelOpen = false
  @ObservationIgnored private var readAllAfter: Date?
  @ObservationIgnored private var nextScan = Date.distantPast
  @ObservationIgnored private var retryKeychain = false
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
    flush()
    loop = nil
  }

  /// One pass for the command and the limits tool: look for logins, read every account whose reading is older than a
  /// minute, wait for the answers. Saving is left to the caller (`flush()`), who knows whether the app started.
  func refreshOnce() async {
    guard !frozen else { return }
    await scan()
    for read in startReads(maxAge: Schedule.command) { await read.value }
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
    retryKeychain = true
    poke()
  }

  func panelClosed() { panelOpen = false }

  /// On wake, unlock, and when the network comes back: look again and read at once, retrying failed keychain reads.
  func wake() {
    readAllAfter = Env.now()
    nextScan = .distantPast
    retryKeychain = true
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
          // Set first, so `wake()` during the scan still gets its own.
          nextScan = Env.now() + Schedule.scanEvery
          await scan()
          guard !Task.isCancelled else { return }
        }
        startReads(maxAge: panelOpen ? Schedule.panelOpen : nil)
      }
      refreshSnapshot()
      await sleep(until: nextWake())
    }
  }

  private func scan() async {
    let retry = retryKeychain
    retryKeychain = false
    let scan = await scanner.scan(retryKeychain: retry)
    guard !Task.isCancelled else { return }
    found = Dictionary(scan.logins.map { ($0.source, $0) }, uniquingKeysWith: { first, _ in first })
    let now = Env.now()
    state.settleClock(at: now)
    state.apply(scan, at: now)
    lookingForLogins = false
    changed()
  }

  /// Every account that could be read now, and when it's due.
  private func scheduled(maxAge: TimeInterval?) -> [(id: String, login: Login, at: Date)] {
    let now = Env.now()
    return state.accounts.keys.sorted().compactMap { id in
      guard !reading.contains(id), let login = state.preferredSource(of: id).flatMap({ found[$0] }),
        let at = Schedule.next(id, in: state, at: now, maxAge: maxAge, readAllAfter: readAllAfter)
      else { return nil }
      return (id, login, at)
    }
  }

  @discardableResult private func startReads(maxAge: TimeInterval?) -> [Task<Void, Never>] {
    let now = Env.now(), due = scheduled(maxAge: maxAge).filter { $0.at <= now }
    reading.formUnion(due.map(\.id))
    updateRefreshing()
    return due.map { read in Task { await self.read(read.id, read.login) } }
  }

  private func read(_ id: String, _ login: Login) async {
    let checkIdentity = Schedule.checksIdentity(id, in: state, via: login.source, at: Env.now())
    let confirmed = state.logins[login.source]?.binding.isConfirmed == true
    let result: Result<Fetched, Failure>
    do {
      result = .success(try await Providers.fetch(login, checkIdentity: checkIdentity, now: Env.now()))
    } catch {
      result = .failure(error)
    }
    reading.remove(id)
    updateRefreshing()
    guard mode == .command || loop != nil else { return }
    let now = Env.now()
    state.settleClock(at: now)
    // The same login can sit in several agents, and leave the one it was read from.
    if let source = state.logins.first(where: {
      $0.value.provider == login.provider && $0.value.fingerprint == login.fingerprint && $0.value.accountID == id
    })?.key {
      changed(state.apply(result, for: id, via: source, at: now, notices: mode == .app))
    } else {
      changed(state.applyLate(result, for: id, confirmed: confirmed, at: now, notices: mode == .app))
    }
    poke()
  }

  /// The next scan, the next read due, or the next clock minute (countdowns), whichever is first.
  private func nextWake() -> Date {
    let now = Env.now()
    let minute = Date(timeIntervalSince1970: (now.timeIntervalSince1970 / 60).rounded(.down) * 60 + 60)
    guard !frozen else { return minute }
    let reads = scheduled(maxAge: panelOpen ? Schedule.panelOpen : nil).map(\.at)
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

  /// A new snapshot for the current minute, with the state-derived notices ("back", "attention"), then posted.
  private func refreshSnapshot(_ events: [NoticeEvent] = []) {
    let now = Env.now()
    let next = Snapshot(of: state, at: now)
    var events = events
    if mode == .app {
      let before = state.accounts
      events += state.reconcileNotices(for: next)
      if state.accounts != before { scheduleSave() }
    }
    snapshot = next
    settings = state.settings
    for event in events {
      if let notice = Wording.current.notice(event, in: next) { post?(notice) }
    }
  }

  /// Shown once reads have taken a second.
  private func updateRefreshing() {
    if reading.isEmpty {
      refreshTimer?.cancel()
      refreshTimer = nil
      refreshing = false
    } else if refreshTimer == nil {
      refreshTimer = Task { if (try? await Task.sleep(for: .seconds(1))) != nil { refreshing = !reading.isEmpty } }
    }
  }
}
