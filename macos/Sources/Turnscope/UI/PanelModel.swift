import AppKit
import Observation
import SwiftUI

/// What the panel shows right now: its pages, the open row and folds, and the one highlight the pointer and the keys
/// share. Every page lists its items in `items(on:)`, in order; keys walk that list, views mark themselves with
/// `.item(_:)`, and pressing goes through `press(_:byKeys:)`, which acts on what the item means at that moment.
///
/// It mirrors the engine only while the panel is open, so snapshot changes never re-render a closed panel.
@MainActor @Observable final class PanelModel {
  enum Page: Hashable {
    case list, settings, notifications, agents, accounts
  }

  enum Item: Hashable {
    case row(String)
    case hide(String)
    case fold(Section.Kind)
    case settings, quit, back
    case card(Settings.MenuBar)
    case topic(Page)
    case openAtLogin, updateAutomatically, copyDiagnostics
    case update(Updates.Action)
    case openNotificationSettings
    case notify(NoticeEvent.Kind)
    case limitsTool(Agent)
    case commandLink
    case nickname(String)
    case show(String)
  }

  /// What lit the highlight: the pointer shows only the soft fill, the keys add the focus ring.
  enum Light { case pointer, keys }

  // The engine's, copied in while the panel is open.
  private(set) var snapshot: Snapshot
  private(set) var lookingForLogins: Bool
  private(set) var refreshing: Bool
  private(set) var settings: Settings

  private(set) var pages: [Page] = [.list]
  private(set) var openRow: String?
  private(set) var openFolds: Set<Section.Kind> = []
  private(set) var lit: Item?
  private(set) var light = Light.pointer
  /// The field being typed in: it has the keys until typing ends.
  private(set) var editing: Item?
  /// The nickname as it was when typing began, for Esc to put back (typing saves as it goes).
  @ObservationIgnored private var nicknameBefore: String?
  private(set) var maxHeight: CGFloat = 600
  /// Bumped at every close, so a page's scroll view starts at the top next time.
  private(set) var generation = 0

  private(set) var openAtLogin = false
  private(set) var notificationsOffInSystem = false
  private(set) var copied = false
  let limitsTools: LimitsTools
  let commandLink = CommandLinkState()
  let updates: Updates

  // Views read PanelModel's mirrored properties, never Engine directly (which ticks every minute even when closed).
  @ObservationIgnored private let engine: Engine
  @ObservationIgnored let wording = Wording.current
  @ObservationIgnored var close: () -> Void = {}
  /// What the pointer is over, outermost first: a row, then the Hide inside it.
  @ObservationIgnored private var hovered: [Item] = []
  /// A panel that opens under a resting pointer lights nothing until the pointer moves.
  @ObservationIgnored private var pointerHasMoved = false
  @ObservationIgnored private var mirroring: Task<Void, Never>?
  @ObservationIgnored private var copiedReset: Task<Void, Never>?
  /// Open at login's flips, one after another; only the latest one's outcome lands.
  @ObservationIgnored private var loginItemChange: Task<Void, Never>?
  @ObservationIgnored private var loginItemFlips = 0

  init(engine: Engine, updates: Updates) {
    self.engine = engine
    self.updates = updates
    limitsTools = LimitsTools(engine: engine)
    snapshot = engine.snapshot
    lookingForLogins = engine.lookingForLogins
    refreshing = engine.refreshing
    settings = engine.settings
  }

  var top: Page { pages[pages.count - 1] }

  // MARK: Opening and closing

  /// Before the panel goes on screen: the engine's latest, and its changes from now until it closes.
  func willOpen(maxHeight: CGFloat) {
    if self.maxHeight != maxHeight { self.maxHeight = maxHeight }
    mirror()
    mirroring = Task { [weak self, engine] in
      let changes = Observations { (engine.snapshot, engine.lookingForLogins, engine.refreshing, engine.settings) }
      for await _ in changes { self?.mirror() }
    }
    engine.panelOpened()
  }

  /// After the panel left the screen: fresh for next time (the list, nothing open or lit, scrolled to the top).
  func didClose() {
    mirroring?.cancel()
    mirroring = nil
    engine.panelClosed()
    if pages != [.list] { pages = [.list] }
    if openRow != nil { openRow = nil }
    if !openFolds.isEmpty { openFolds = [] }
    if lit != nil { lit = nil }
    if light != .pointer { light = .pointer }
    if editing != nil { editing = nil }
    hovered = []
    pointerHasMoved = false
    generation += 1
    updates.installIfClosed()
  }

  private func mirror() {
    if snapshot != engine.snapshot { snapshot = engine.snapshot }
    if lookingForLogins != engine.lookingForLogins { lookingForLogins = engine.lookingForLogins }
    if refreshing != engine.refreshing { refreshing = engine.refreshing }
    if settings != engine.settings { settings = engine.settings }
  }

  private func updateEngine(_ change: (inout State) -> Void) {
    engine.update(change)
    mirror()
  }

  func setNickname(_ text: String, for id: String) {
    engine.setNickname(text, for: id)
    mirror()
  }

  // MARK: What's on each page

  /// The items of a page in the order keys move through them.
  func items(on page: Page) -> [Item] {
    switch page {
    case .list:
      var items: [Item] = []
      for section in snapshot.sections {
        section.unfolded.forEach { items += rowItems($0) }
        guard !section.folded.isEmpty else { continue }
        items.append(.fold(section.kind))
        if openFolds.contains(section.kind) { section.folded.forEach { items += rowItems($0) } }
      }
      return items + [.settings, .quit]
    case .settings:
      var items: [Item] = [.back, .card(.allInUse), .card(.mostUrgent), .topic(.notifications), .topic(.agents),
                           .topic(.accounts), .openAtLogin]
      if updates.canUpdate { items.append(.updateAutomatically) }
      if updates.phase == .current { items.append(.copyDiagnostics) }
      if let action = updates.action { items.append(.update(action)) }
      return items
    case .notifications:
      // Turned off in System Settings, the switches wait greyed until it's on again.
      return notificationsOffInSystem
        ? [.back, .openNotificationSettings] : [.back] + NoticeEvent.Kind.allCases.map { .notify($0) }
    case .agents:
      // Nothing may point at a copy on its disk image.
      guard !updates.onDiskImage else { return [.back] }
      return [.back] + snapshot.installedAgents.map { .limitsTool($0) }
        + (commandLink.action != nil ? [.commandLink] : [])
    case .accounts:
      return [.back] + accounts.flatMap { [Item.nickname($0.id), .show($0.id)] }
    }
  }

  /// Every account, hidden or not, in an order that doesn't move as they change: by provider, then title, then the
  /// line under it.
  var accounts: [Row] {
    let order = Provider.allCases
    return snapshot.rows.sorted { a, b in
      let left = (order.firstIndex(of: a.provider) ?? 0, a.title, wording.detail(a), a.id)
      let right = (order.firstIndex(of: b.provider) ?? 0, b.title, wording.detail(b), b.id)
      return left < right
    }
  }

  private func rowItems(_ row: Row) -> [Item] {
    hasHideButton(row) ? [.row(row.id), .hide(row.id)] : [.row(row.id)]
  }

  /// An open row has Hide or Show at its foot; a closed one only when it needs the person (Hide instead of a number).
  func hasHideButton(_ row: Row) -> Bool {
    openRow == row.id || row.section == .needsAttention
  }

  func light(of item: Item) -> Light? { lit == item ? light : nil }

  // MARK: Pointer

  /// The pointer entered or left an item. Leaving Hide for the rest of its row lights the row again.
  func hover(_ item: Item, _ inside: Bool) {
    hovered.removeAll { $0 == item }
    if inside { hovered.append(item) }
    if let under = underPointer {
      if pointerHasMoved { set(under, .pointer) }
    } else if lit == item, light == .pointer {
      lit = nil
    }
  }

  /// What's under a moving pointer counts as lit, even over what the keys lit.
  func pointerMoved() {
    pointerHasMoved = true
    if let under = underPointer, lit != under || light != .pointer { set(under, .pointer) }
  }

  /// A press takes the highlight from the keys before the control under the pointer sees it.
  func pointerPressed() {
    pointerHasMoved = true
    if let under = underPointer { set(under, .pointer) } else if light == .keys { lit = nil }
  }

  /// The innermost item under the pointer that is still on the page (a view taken away mid-hover never says it left).
  private var underPointer: Item? {
    guard !hovered.isEmpty else { return nil }
    let items = items(on: top)
    return hovered.last { items.contains($0) }
  }

  private func set(_ item: Item?, _ light: Light) {
    // Keys keep the highlight until the pointer moves: rows they scroll under a resting pointer don't take it back.
    if light == .keys { pointerHasMoved = false }
    if lit != item { lit = item }
    if self.light != light { self.light = light }
  }

  // MARK: Keys

  /// Handles a key the panel holds, like a menu does. False lets it through to the field being typed in.
  func key(_ event: NSEvent) -> Bool {
    let command = event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.command)
    let character = event.charactersIgnoringModifiers?.lowercased() ?? ""
    if command {
      switch character {
      case "w": close()
      case "q": NSApp.terminate(nil)
      case "[": back(byKeys: true)
      case ",": openSettings()
      default: return editing == nil || edit(character, shift: event.modifierFlags.contains(.shift))
      }
      return true
    }
    switch event.specialKey {
    case .upArrow?, .backTab?: finishEditing(); move(-1)
    case .downArrow?, .tab?: finishEditing(); move(1)
    case .carriageReturn?, .enter?:
      if editing != nil { finishEditing() } else if let lit { press(lit, byKeys: true) }
    default:
      if event.keyCode == 53 {
        // Esc puts a nickname back as it was (the engine skips it if nothing changed).
        if case .nickname(let id)? = editing { setNickname(nicknameBefore ?? "", for: id) }
        if editing != nil { finishEditing() } else if pages.count > 1 { back(byKeys: true) } else { close() }
      } else if editing != nil {
        return false
      } else if character == " ", let lit {
        press(lit, byKeys: true)
      }
    }
    return true
  }

  /// There's no app menu, so a field's editing keys are sent along the responder chain by hand.
  private func edit(_ character: String, shift: Bool) -> Bool {
    let action: String? = switch character {
    case "a": "selectAll:"
    case "c": "copy:"
    case "v": "paste:"
    case "x": "cut:"
    case "z": shift ? "redo:" : "undo:"
    default: nil
    }
    guard let action else { return false }
    NSApp.sendAction(Selector(action), to: nil, from: nil)
    return true
  }

  /// Keys move the highlight through the page's items and wrap around; from nothing, ↓ lights the first.
  func move(_ step: Int) {
    let items = items(on: top)
    guard !items.isEmpty else { return }
    let next = lit.flatMap { items.firstIndex(of: $0) }.map { ($0 + step + items.count) % items.count }
      ?? (step > 0 ? 0 : items.count - 1)
    set(items[next], .keys)
  }

  func beginEditing(_ item: Item) {
    set(item, light)
    guard editing != item else { return }
    editing = item
    if case .nickname(let id) = item { nicknameBefore = snapshot.row(id)?.nickname }
  }

  func finishEditing() {
    guard editing != nil else { return }
    editing = nil
    NSApp.keyWindow?.makeFirstResponder(nil)
  }

  // MARK: Pressing

  /// Presses an item, by the pointer or the keys. When that takes away what was lit (Hide or Show moved its account),
  /// the highlight lands on what slid into the account's place: the next account, on its Hide when a Hide was lit (so
  /// several can go in a row), or the hidden fold the account went into; never on to the footer. An account shown by
  /// the keys is followed to its place instead.
  func press(_ item: Item, byKeys: Bool = false) {
    let page = top
    let before = items(on: page)
    // A background update can remove the focused control between key presses.
    guard before.contains(item) else {
      if lit == item { lit = nil }
      return
    }
    withAnimation(Theme.motion) { perform(item, byKeys: byKeys) }
    guard top == page, let lit else { return }
    let after = items(on: page)
    guard !after.contains(lit) else { return }
    // A disappearing Update button must not move Return onto the automatic-update switch.
    if case .update = lit { return self.lit = nil }
    guard !after.isEmpty else { return self.lit = nil }
    let account: String? = switch lit { case .row(let id), .hide(let id): id; default: nil }
    if byKeys, let account, snapshot.row(account)?.hidden == false, after.contains(.row(account)) {
      return self.lit = .row(account)
    }
    let start = account.flatMap { before.firstIndex(of: .row($0)) } ?? before.firstIndex(of: lit) ?? 0
    let landing = after[min(start, after.count - 1)]
    if case .hide = lit, case .row(let next) = landing, after.contains(.hide(next)) { return self.lit = .hide(next) }
    self.lit = landing
  }

  private func perform(_ item: Item, byKeys: Bool) {
    if case .nickname = item {} else { finishEditing() }
    switch item {
    case .row(let id):
      openRow = openRow == id ? nil : id
    case .hide(let id), .show(let id):
      guard let row = snapshot.row(id) else { return }
      if openRow == id { openRow = nil }
      updateEngine { $0.accounts[id]?.hidden = !row.hidden }
    case .fold(let kind):
      if openFolds.contains(kind) { openFolds.remove(kind) } else { openFolds.insert(kind) }
    case .settings:
      push(.settings)
    case .quit:
      NSApp.terminate(nil)
    case .back:
      back(byKeys: byKeys)
    case .card(let style):
      updateEngine { $0.settings.menuBar = style }
    case .topic(let page):
      push(page)
    case .openAtLogin:
      flipOpenAtLogin()
    case .updateAutomatically:
      updateEngine { $0.settings.updateAutomatically.toggle() }
      updates.settingsChanged()
    case .copyDiagnostics:
      copyDiagnostics()
    case .update(let action):
      updates.press(action, closePanel: close)
    case .openNotificationSettings:
      NSWorkspace.shared.open(Notifier.settingsURL)
    case .notify(let kind):
      updateEngine { $0.settings[keyPath: Settings.notifies(kind)].toggle() }
    case .limitsTool(let agent):
      limitsTools.flip(agent)
    case .commandLink:
      Task { await commandLink.press() }
    case .nickname:
      beginEditing(item)
    }
  }

  // MARK: Pages

  func push(_ page: Page) {
    finishEditing()
    pages.append(page)
    if lit != nil { lit = nil }
    switch page {
    case .settings:
      Task { await limitsTools.refresh(snapshot.installedAgents) }
      Task { await readSystemSettings() }
      updates.checkSoon()
    case .agents:
      Task { await commandLink.refresh() }
    default:
      break
    }
  }

  /// Back one page. With the keys, the item that led to the page lights.
  func back(byKeys: Bool) {
    guard pages.count > 1 else { return }
    finishEditing()
    withAnimation(Theme.motion) {
      let page = pages.removeLast()
      if byKeys { set(entry(to: page), .keys) } else if lit != nil { lit = nil }
    }
  }

  func openSettings() {
    guard top != .settings else { return }
    withAnimation(Theme.motion) {
      if pages != [.list] { pages = [.list] }
      push(.settings)
    }
  }

  private func entry(to page: Page) -> Item? {
    switch page {
    case .list: nil
    case .settings: .settings
    case .notifications, .agents, .accounts: .topic(page)
    }
  }

  // MARK: Settings

  private func readSystemSettings() async {
    let off = await Notifier.offInSystem()
    if off != notificationsOffInSystem { notificationsOffInSystem = off }
    let flips = loginItemFlips
    if let on = await LoginItem.isOn(), flips == loginItemFlips, on != openAtLogin { openAtLogin = on }
  }

  /// Shows the flip at once and applies it off the main actor, after any flip still under way; only the latest
  /// flip's outcome lands, so a quick on-off never flashes.
  private func flipOpenAtLogin() {
    openAtLogin.toggle()
    let on = openAtLogin, previous = loginItemChange
    loginItemFlips += 1
    let flip = loginItemFlips
    loginItemChange = Task {
      await previous?.value
      let result = await LoginItem.set(on)
      if flip == loginItemFlips, result != openAtLogin { withAnimation(Theme.motion) { openAtLogin = result } }
    }
  }

  private func copyDiagnostics() {
    let text = Diagnostics.text(engine.state, at: Env.now(), appRunning: true, fileStatus: engine.store.fileStatus)
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
    copied = true
    copiedReset?.cancel()
    copiedReset = Task {
      guard (try? await Task.sleep(for: .seconds(1.5))) != nil else { return }
      withAnimation(Theme.motion) { copied = false }
    }
  }
}
