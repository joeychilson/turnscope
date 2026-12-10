import AppKit
import SwiftUI
import Observation

/// The menu bar item. It redraws only when what it shows changes (the picture is compared, not the snapshot), never
/// in response to its own appearance changing: AppKit draws it again for each menu bar by itself.
final class StatusItem: NSObject {
  private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
  private let panel: PanelController
  private var picture: MenuBarPicture?

  init(engine: Engine, panel: PanelController) {
    self.panel = panel
    super.init()
    guard let button = item.button else { return }
    button.target = self
    button.action = #selector(click)
    // Left or right button, on the press, as a menu opens.
    button.sendAction(on: [.leftMouseDown, .rightMouseDown])
    button.setAccessibilityTitle("Turnscope")
    panel.onClose = { [weak button] in button?.highlight(false) }
    Task { [weak self] in
      for await snapshot in Observations({ engine.snapshot }) { self?.show(snapshot, .current) }
    }
  }

  private func show(_ snapshot: Snapshot, _ wording: Wording) {
    guard let button = item.button else { return }
    let next = MenuBarPicture(snapshot, wording: wording)
    if next != picture {
      picture = next
      button.image = next.image(height: NSStatusBar.system.thickness)
    }
    let label = wording.menuBarLabel(snapshot)
    if button.toolTip != label {
      button.toolTip = label
      button.setAccessibilityValue(label)
    }
  }

  @objc private func click() {
    guard let button = item.button, let window = button.window, let screen = window.screen else { return }
    panel.toggle(under: window.convertToScreen(button.convert(button.bounds, to: nil)), on: screen)
    if panel.isOpen { button.highlight(true) }
  }
}

struct MenuBarPicture: Equatable {
  struct Entry: Equatable {
    var mark: String
    var text: String
    var urgency: Urgency
  }

  var entries: [Entry]
  var more: Int
}

extension MenuBarPicture {
  init(_ snapshot: Snapshot, wording: Wording) {
    entries = snapshot.menuBar.rows.map {
      Entry(mark: Mark.name($0.provider), text: wording.menuBar($0, at: snapshot.at), urgency: $0.urgency)
    }
    more = snapshot.menuBar.more
  }

  /// The fixed example Settings' cards draw, never the person's own accounts.
  static func example(_ style: Settings.MenuBar) -> MenuBarPicture {
    let claude = Entry(mark: Mark.name(.claude), text: "18%", urgency: .low)
    return style == .allInUse
      ? MenuBarPicture(entries: [claude, Entry(mark: Mark.name(.google), text: "70%", urgency: .ok)], more: 0)
      : MenuBarPicture(entries: [claude], more: 1)
  }

  private static let font = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .medium)
  private static let markSize: CGFloat = 14

  /// The picture at the menu bar's height. AppKit calls the drawing for each menu bar it's on, in that bar's
  /// appearance; while nothing is amber or red it's a template, which the system tints itself.
  func image(height: CGFloat) -> NSImage {
    let calm = entries.allSatisfy { $0.urgency == .ok }
    let font = Self.font
    let markSize = Self.markSize
    let texts = entries.map { NSAttributedString(string: $0.text, attributes: [.font: font]).size().width }
    let more = more > 0 ? "+\(more)" : nil
    let moreWidth = more.map { NSAttributedString(string: $0, attributes: [.font: font]).size().width } ?? 0
    let entryWidths = texts.map { markSize + 3 + ceil($0) }
    var width = entryWidths.reduce(0, +) + CGFloat(max(entries.count - 1, 0)) * 9
    if more != nil { width += 9 + ceil(moreWidth) }
    if entries.isEmpty { width = 16 }
    // Digits on the menu bar's own text baseline.
    let baseline = ((height + font.capHeight) / 2).rounded()
    let entries = entries

    let image = NSImage(size: NSSize(width: width, height: height), flipped: true) { _ in
      let ink: NSColor = calm || !NSAppearance.currentDrawing().isDark ? .black : .white
      guard !entries.isEmpty else {
        Self.draw(mark: Mark.turnscope, in: NSRect(x: 0, y: (height - 16) / 2, width: 16, height: 16), color: ink)
        return true
      }
      var x: CGFloat = 0
      for (index, entry) in entries.enumerated() {
        let color = entry.urgency == .ok ? ink.withAlphaComponent(0.85) : entry.urgency == .out ? NSColor.red : .amber
        Self.draw(mark: entry.mark, in: NSRect(x: x, y: ((height - markSize) / 2).rounded(), width: markSize,
                                               height: markSize), color: color)
        Self.draw(text: entry.text, at: x + markSize + 3, baseline: baseline, color: color)
        x += entryWidths[index] + 9
      }
      if let more { Self.draw(text: more, at: x, baseline: baseline, color: ink.withAlphaComponent(0.55)) }
      return true
    }
    image.isTemplate = calm
    return image
  }

  private static func draw(text: String, at x: CGFloat, baseline: CGFloat, color: NSColor) {
    NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
      .draw(at: NSPoint(x: x, y: baseline - font.ascender))
  }

  private static func draw(mark name: String, in rect: NSRect, color: NSColor) {
    guard let mark = NSImage(named: name), let context = NSGraphicsContext.current?.cgContext else { return }
    context.saveGState()
    context.beginTransparencyLayer(auxiliaryInfo: nil)
    mark.draw(in: rect)
    color.setFill()
    rect.fill(using: .sourceAtop)
    context.endTransparencyLayer()
    context.restoreGState()
  }
}

/// A borderless, non-activating panel at pop-up menu level, as wide as the panel plus shadow room and as tall as the
/// room under the menu bar. It never resizes while open: the panel grows and shrinks inside it, and clicks on its
/// transparent rest fall through to whatever is behind.
final class PanelWindow: NSPanel {
  /// Sees every event first: the keys the panel holds, and the pointer's moves and presses. True swallows it.
  var intercept: (NSEvent) -> Bool = { _ in false }

  init() {
    super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    level = .popUpMenu
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    animationBehavior = .none
    hidesOnDeactivate = false
    isReleasedWhenClosed = false
    acceptsMouseMovedEvents = true
    title = "Turnscope"
  }

  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }

  override func sendEvent(_ event: NSEvent) {
    if intercept(event) { return }
    super.sendEvent(event)
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    intercept(event) || super.performKeyEquivalent(with: event)
  }
}

/// Puts the panel under the menu bar item and takes it away: on a second click on the item, a click anywhere else,
/// Esc from the list, ⌘W, or when it stops being key. The window is built and laid out at launch, so the first open
/// costs no more than the rest.
final class PanelController: NSObject, NSWindowDelegate {
  let model: PanelModel
  private let window = PanelWindow()
  private let hosting: NSHostingView<AnyView>
  private var clickAway: Any?
  private(set) var isOpen = false
  var onClose: (() -> Void)?
  /// `TURNSCOPE_BENCH=1` (`mise run bench`): each open's and each key's frame is reported on stderr.
  private static let bench = ProcessInfo.processInfo.environment["TURNSCOPE_BENCH"] != nil

  init(model: PanelModel) {
    self.model = model
    hosting = NSHostingView(rootView: AnyView(PanelView().environment(model)))
    // The window's size is the controller's to set, never SwiftUI's.
    hosting.sizingOptions = []
    super.init()
    window.contentView = hosting
    window.delegate = self
    window.intercept = { [weak self] in self?.intercept($0) ?? false }
    model.close = { [weak self] in self?.close() }
    window.setFrame(NSRect(x: -10_000, y: -10_000, width: Theme.width + 2 * Theme.shadowRoom, height: 800),
                    display: false)
    hosting.layoutSubtreeIfNeeded()
  }

  func toggle(under anchor: NSRect, on screen: NSScreen) {
    isOpen ? close() : open(under: anchor, on: screen)
  }

  private func open(under anchor: NSRect, on screen: NSScreen) {
    let visible = screen.visibleFrame
    let top = min(anchor.minY, visible.maxY)
    let left = min(max(anchor.midX - Theme.width / 2, screen.frame.minX + 8), screen.frame.maxX - 8 - Theme.width)
    window.setFrame(NSRect(x: left - Theme.shadowRoom, y: visible.minY, width: Theme.width + 2 * Theme.shadowRoom,
                           height: top - visible.minY), display: false)
    model.willOpen(maxHeight: top - Theme.gap - visible.minY - Theme.bottomRoom)
    isOpen = true
    hosting.layoutSubtreeIfNeeded()
    window.orderFrontRegardless()
    if Self.bench { reportFrame("open") }
    // Key only once it's on screen.
    Task { @MainActor in if self.isOpen { self.window.makeKey() } }
    clickAway = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) {
      [weak self] _ in MainActor.assumeIsolated { self?.close() }
    }
    model.engine.panelOpened()
  }

  func close() {
    guard isOpen else { return }
    isOpen = false
    window.orderOut(nil)
    if let clickAway { NSEvent.removeMonitor(clickAway) }
    clickAway = nil
    model.didClose()
    model.engine.panelClosed()
    onClose?()
  }

  func windowDidResignKey(_ notification: Notification) { close() }

  private func intercept(_ event: NSEvent) -> Bool {
    switch event.type {
    case .keyDown:
      if Self.bench { reportFrame("key") }
      return model.key(event)
    case .mouseMoved: model.pointerMoved()
    case .leftMouseDown, .rightMouseDown: model.pointerPressed()
    default: break
    }
    return false
  }

  /// Writes "bench <what> <uptime>" once this run-loop turn's frame has been handed to the window server: just after
  /// Core Animation's own commit (order 2,000,000), which comes after SwiftUI's update. The bench subtracts the moment
  /// it clicked or posted the key.
  private func reportFrame(_ what: String) {
    let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, 2_000_001) {
      _, _ in
      let line = "bench \(what) \(String(format: "%.6f", ProcessInfo.processInfo.systemUptime))\n"
      FileHandle.standardError.write(Data(line.utf8))
    }
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
  }
}
