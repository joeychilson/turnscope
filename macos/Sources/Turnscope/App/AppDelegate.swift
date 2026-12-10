import AppKit
import Foundation
import Network
import ServiceManagement
import UserNotifications

final class AppDelegate: NSObject, NSApplicationDelegate {
  /// Held for the app's life, let go only to hand over to an updated copy: while it's held, the command reads the
  /// app's saved state and only this copy saves it.
  private var lock: FileLock?
  private var engine: Engine?
  private var statusItem: StatusItem?
  private let notifier = Notifier()
  private var wake: NotificationCenter.ObservationToken?

  /// Runs the app; returns if another copy keeps running, or once the person has been told this one can't.
  static func run() {
    guard let lock = OneCopy.lock() else {
      // No copy holds the lock: its folder can't be written, which no copy can run without.
      if !FileLock.isHeld(FileLock.app) { cannotStart() }
      return
    }
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate(lock: lock)
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
  }

  private init(lock: FileLock) {
    self.lock = lock
  }

  private static func cannotStart() {
    NSApplication.shared.activate()
    let alert = NSAlert()
    alert.messageText = Wording.cannotStart
    alert.informativeText = Wording.cannotWrite
    alert.runModal()
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    #if DEBUG
    // `TURNSCOPE_APPEARANCE=dark|light` dresses this copy alone, for captures.
    switch ProcessInfo.processInfo.environment["TURNSCOPE_APPEARANCE"] {
    case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
    case "light": NSApp.appearance = NSAppearance(named: .aqua)
    default: break
    }
    #endif
    let (state, store) = Store.load()
    let engine = Engine(state: state, store: store, mode: .app)
    engine.post = { [notifier] in notifier.post($0) }
    let updates = Updates(engine: engine, place: Updater.place(of: Bundle.main.bundleURL))
    let panel = PanelController(model: PanelModel(engine: engine, updates: updates))
    updates.panelIsOpen = { [weak panel] in panel?.isOpen ?? false }
    updates.handOver = { [weak self] in await self?.handOver() ?? false }
    statusItem = StatusItem(engine: engine, panel: panel)
    self.engine = engine
    engine.start()
    watch(engine)
    Task { await updates.start() }
  }

  func applicationWillTerminate(_ notification: Notification) {
    // After a handover the new copy owns the state file.
    if lock != nil { engine?.stop() }
  }

  private func watch(_ engine: Engine) {
    wake = NSWorkspace.shared.notificationCenter.addObserver(of: NSWorkspace.shared, for: .didWake) { _ in
      debugLog("woke")
      engine.wake()
    }
    Task {
      var online: Bool?
      for await path in NWPathMonitor() {
        let now = path.status == .satisfied
        if now != online { debugLog("network \(now ? "up" : "down")") }
        if now, online == false { engine.wake() }
        online = now
      }
    }
  }

  /// Hands over to the copy an update just swapped in: saves, lets go of the lock, starts it as a new instance without
  /// bringing it forward, and quits. If it can't start, takes the lock back and carries on.
  private func handOver() async -> Bool {
    guard let engine else { return false }
    engine.stop()
    lock = nil
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.createsNewApplicationInstance = true
    configuration.activates = false
    do {
      _ = try await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration)
    } catch {
      guard let lock = FileLock.take(FileLock.app) else {
        // Another copy started meanwhile and keeps running.
        NSApp.terminate(nil)
        return true
      }
      self.lock = lock
      engine.start()
      return false
    }
    NSApp.terminate(nil)
    return true
  }
}

/// Only one app runs at a time. A copy opened from anywhere but a disk image takes over from one still running off its
/// disk image (or App Translocation): it asks that copy to quit, and waits for it to save and let go of the lock.
enum OneCopy {
  static func lock() -> FileLock? {
    if let lock = FileLock.take(FileLock.app) { return lock }
    guard Updater.place(of: Bundle.main.bundleURL) != .diskImage, let pid = FileLock.holder(FileLock.app),
      let other = NSRunningApplication(processIdentifier: pid), other.bundleIdentifier == Env.bundleID,
      let url = other.bundleURL, Updater.place(of: url) == .diskImage, other.terminate()
    else { return nil }
    // Nothing is on screen yet, so waiting here holds nothing up.
    for _ in 0..<100 {
      usleep(50_000)
      if let lock = FileLock.take(FileLock.app) { return lock }
    }
    return nil
  }
}

/// Open at login: this app registered with macOS as a login item. An isolated (`TURNSCOPE_HOME`) run never registers
/// or reads it: the login item belongs to the installed app.
nonisolated enum LoginItem {
  /// Whether macOS opens Turnscope at login; nil in an isolated run, which leaves the switch as it is.
  @concurrent static func isOn() async -> Bool? {
    guard !Env.isIsolated else { return nil }
    return SMAppService.mainApp.status == .enabled
  }

  @concurrent static func set(_ on: Bool) async -> Bool {
    guard !Env.isIsolated else {
      debugLog("login item: would \(on ? "register" : "unregister")")
      return on
    }
    let service = SMAppService.mainApp
    // Where it was left is read below either way.
    if on { try? service.register() } else { try? await service.unregister() }
    if on, service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    return service.status == .enabled
  }
}

/// Posts the engine's notices: one notification per account, a newer one replacing it (the account id is the request's
/// identifier). Permission is asked the first time there's something to say. An isolated (`TURNSCOPE_HOME`) run never
/// posts or asks, and never reads the system's settings either: they belong to the installed app.
@MainActor final class Notifier {
  /// Notices go out one after another, so a newer one for an account always lands last.
  private var last: Task<Void, Never>?

  func post(_ notice: Notice) {
    guard !Env.isIsolated else {
      debugLog("notification for \(notice.accountID): \(notice.title) / \(notice.body)")
      return
    }
    let previous = last
    last = Task {
      await previous?.value
      let center = UNUserNotificationCenter.current()
      switch await center.notificationSettings().authorizationStatus {
      case .notDetermined:
        guard (try? await center.requestAuthorization(options: [.alert])) == true else { return }
      case .denied: return
      default: break
      }
      let content = UNMutableNotificationContent()
      content.title = notice.title
      content.body = notice.body
      try? await center.add(UNNotificationRequest(identifier: notice.accountID, content: content, trigger: nil))
    }
  }

  /// Whether macOS has Turnscope's notifications turned off. A DEBUG isolated run can pretend so with
  /// `TURNSCOPE_NOTIFICATIONS=off`.
  static func offInSystem() async -> Bool {
    guard !Env.isIsolated else {
      #if DEBUG
      return ProcessInfo.processInfo.environment["TURNSCOPE_NOTIFICATIONS"] == "off"
      #else
      return false
      #endif
    }
    return await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied
  }

  static let settingsURL = URL(
    string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(Env.bundleID)")!
}
