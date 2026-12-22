import AppKit
import Darwin
import Foundation
import Observation
import Security
import Sparkle

/// Keeping Turnscope current via Sparkle 2. Sparkle checks `https://turnscope.app/appcast.xml`, verifies each
/// release's EdDSA and Developer ID signatures, and handles atomic replacement and relaunch. Only a Developer ID
/// signed copy running outside its disk image (and not in an isolated `TURNSCOPE_HOME` run) starts Sparkle.
@MainActor @Observable final class Updates: NSObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
  nonisolated enum Phase: Equatable, Sendable {
    case current
    case available(String)
    case ready(String)
  }

  nonisolated enum Action: Hashable { case update, restart }

  private(set) var phase = Phase.current
  /// Whether Sparkle is active for this copy (controls the "Update automatically" switch in Settings).
  private(set) var canUpdate = false
  /// Running from a read-only disk image or App Translocation: nothing may point at this copy.
  let onDiskImage: Bool

  var action: Action? {
    switch phase {
    case .current: nil
    case .available: .update
    case .ready: .restart
    }
  }

  /// Whether the panel is on screen: an automatic update waits until it closes.
  @ObservationIgnored var panelIsOpen: () -> Bool = { false }
  @ObservationIgnored private let engine: Engine
  @ObservationIgnored private var controller: SPUStandardUpdaterController?
  /// Another appcast than the released one, in a DEBUG build.
  @ObservationIgnored private var feedURL: String?
  @ObservationIgnored private var pendingInstall: (() -> Void)?
  @ObservationIgnored private var lastProbe: Date = .distantPast

  init(engine: Engine, onDiskImage: Bool = Updates.isDiskImage(Bundle.main.bundleURL)) {
    self.engine = engine
    self.onDiskImage = onDiskImage
  }

  func start() async {
    #if DEBUG
    let environment = ProcessInfo.processInfo.environment
    if let fake = environment["TURNSCOPE_UPDATE"] { return pretend(fake) }
    feedURL = environment["TURNSCOPE_FEED_URL"]
    #endif
    if feedURL == nil {
      guard !Env.isIsolated, !onDiskImage, await Self.isDeveloperSigned() else { return }
    }
    let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: self)
    self.controller = controller
    controller.updater.automaticallyChecksForUpdates = true
    settingsChanged()
    canUpdate = true
    controller.startUpdater()
  }

  /// Probes the appcast quietly when Settings opens (at most once a minute) so an available update appears promptly.
  func checkSoon() {
    guard let updater = controller?.updater, !updater.sessionInProgress, phase == .current else { return }
    let now = Env.now()
    guard abs(now.timeIntervalSince(lastProbe)) > 60 else { return }
    lastProbe = now
    updater.checkForUpdateInformation()
  }

  func press(_ action: Action, closePanel: () -> Void) {
    guard self.action == action else { return }
    switch action {
    case .update:
      closePanel()
      NSApp.activate()
      controller?.checkForUpdates(nil)
    case .restart:
      // Closing the panel installs the ready update through the same path as clicking away.
      closePanel()
    }
  }

  /// Syncs the "Update automatically" switch to Sparkle.
  func settingsChanged() {
    controller?.updater.automaticallyDownloadsUpdates = engine.settings.updateAutomatically
  }

  /// Installs an update Sparkle already downloaded in the background once the panel is no longer on screen.
  func installIfClosed() {
    guard let install = pendingInstall, !panelIsOpen() else { return }
    pendingInstall = nil
    install()
  }

  /// Shows an update as available, or none, unless one is already waiting to restart into.
  private func found(_ version: String?) {
    if case .ready = phase { return }
    phase = version.map(Phase.available) ?? .current
  }

  private func forgetUpdate() {
    pendingInstall = nil
    phase = .current
  }

  // MARK: SPUUpdaterDelegate

  func feedURLString(for updater: SPUUpdater) -> String? { feedURL }

  func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) { found(item.displayVersionString) }

  func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: any Error) { found(nil) }

  func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice, forUpdate updateItem: SUAppcastItem,
               state: SPUUserUpdateState) {
    if choice == .skip { forgetUpdate() }
  }

  func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
               immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
    pendingInstall = immediateInstallHandler
    phase = .ready(item.displayVersionString)
    // Installed only after this has returned true to Sparkle.
    Task { installIfClosed() }
    return true
  }

  func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
    if error != nil, case .ready = phase { forgetUpdate() }
  }

  // MARK: SPUStandardUserDriverDelegate

  var supportsGentleScheduledUpdateReminders: Bool { true }

  /// Never an unsolicited window over someone's terminal: Settings shows it instead.
  func standardUserDriverShouldHandleShowingScheduledUpdate(
    _ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool
  ) -> Bool { false }

  func standardUserDriverWillHandleShowingUpdate(
    _ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState
  ) {
    if !handleShowingUpdate { found(update.displayVersionString) } else if state.userInitiated { NSApp.activate() }
  }

  func standardUserDriverWillShowModalAlert() { NSApp.activate() }

  // MARK: Environment checks

  nonisolated static func isDiskImage(_ app: URL) -> Bool {
    var volume = statfs()
    return app.path.contains("/AppTranslocation/")
      || (statfs(app.path, &volume) == 0 && volume.f_flags & UInt32(MNT_RDONLY) != 0)
  }

  private nonisolated static let developerID =
    "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
    + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"

  /// True only for a Developer ID signed release; local ad-hoc builds never check for updates.
  @concurrent nonisolated static func isDeveloperSigned() async -> Bool {
    var code: SecCode?
    var requirement: SecRequirement?
    return SecCodeCopySelf([], &code) == errSecSuccess && code != nil
      && SecRequirementCreateWithString(developerID as CFString, [], &requirement) == errSecSuccess
      && SecCodeCheckValidity(code!, [], requirement) == errSecSuccess
  }

  #if DEBUG
  /// `TURNSCOPE_UPDATE=available|ready` previews the Settings footer for captures and tests.
  func pretend(_ fake: String) {
    canUpdate = true
    switch fake {
    case "available": phase = .available("0.2.0")
    case "ready": phase = .ready("0.2.0")
    default: phase = .current
    }
  }
  #endif
}
