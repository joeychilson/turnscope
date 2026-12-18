import AppKit
import Darwin
import Foundation
import Observation
import Security
import Sparkle

/// Keeping Turnscope current via Sparkle 2. Sparkle checks `https://turnscope.app/appcast.xml`, verifies each
/// release's EdDSA and Developer ID signatures, and handles atomic replacement and relaunch. Only a Developer ID
/// signed copy running outside its disk image (and not in an isolated `TURNSCOPE_HOME` run) starts Sparkle.
@MainActor @Observable final class Updates {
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
  @ObservationIgnored private var delegate: SparkleDelegate?
  @ObservationIgnored private var pendingInstall: (() -> Void)?
  @ObservationIgnored private var lastProbe: Date = .distantPast

  init(engine: Engine, onDiskImage: Bool = Updates.isDiskImage(Bundle.main.bundleURL)) {
    self.engine = engine
    self.onDiskImage = onDiskImage
  }

  func start() async {
    #if DEBUG
    if let fake = ProcessInfo.processInfo.environment["TURNSCOPE_UPDATE"] {
      pretend(fake)
      return
    }
    #endif
    #if DEBUG
    let customFeed = ProcessInfo.processInfo.environment["TURNSCOPE_FEED_URL"]
    let eligible = customFeed != nil || (!Env.isIsolated && Env.fixedNow == nil && !onDiskImage
      && Self.hasFeedConfiguration())
    guard eligible else { return }
    if customFeed == nil, !(await Self.isDeveloperSigned()) { return }
    #else
    let customFeed: String? = nil
    guard !Env.isIsolated, !onDiskImage, Self.hasFeedConfiguration(), await Self.isDeveloperSigned() else { return }
    #endif

    let delegate = SparkleDelegate(updates: self, feedURL: customFeed)
    let controller = SPUStandardUpdaterController(
      startingUpdater: false, updaterDelegate: delegate, userDriverDelegate: delegate)
    controller.updater.automaticallyChecksForUpdates = true
    controller.updater.automaticallyDownloadsUpdates = engine.settings.updateAutomatically
    self.delegate = delegate
    self.controller = controller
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
    guard let updater = controller?.updater else { return }
    updater.automaticallyChecksForUpdates = true
    updater.automaticallyDownloadsUpdates = engine.settings.updateAutomatically
  }

  /// Installs an update Sparkle already downloaded in the background once the panel is no longer on screen.
  func installIfClosed() {
    guard let install = pendingInstall, !panelIsOpen() else { return }
    pendingInstall = nil
    install()
  }

  // MARK: Sparkle callbacks

  fileprivate func didFindUpdate(version: String) {
    if case .ready = phase { return }
    phase = .available(version)
  }

  fileprivate func didNotFindUpdate() {
    if case .ready = phase { return }
    phase = .current
  }

  fileprivate func willInstallOnQuit(version: String, install: @escaping () -> Void) -> Bool {
    pendingInstall = install
    phase = .ready(version)
    if !panelIsOpen() {
      // Return true to Sparkle before invoking the immediate installation block.
      Task { @MainActor [weak self] in self?.installIfClosed() }
    }
    return true
  }

  fileprivate func didFinishUpdateCycle(error: (any Error)?) {
    guard error != nil, case .ready = phase else { return }
    pendingInstall = nil
    phase = .current
  }

  fileprivate func didSkipUpdate() {
    pendingInstall = nil
    phase = .current
  }

  // MARK: Environment checks

  nonisolated static func isDiskImage(_ app: URL) -> Bool {
    var volume = statfs()
    return app.path.contains("/AppTranslocation/")
      || (statfs(app.path, &volume) == 0 && volume.f_flags & UInt32(MNT_RDONLY) != 0)
  }

  private nonisolated static func hasFeedConfiguration() -> Bool {
    guard let feed = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String, !feed.isEmpty,
      let key = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String, !key.isEmpty
    else { return false }
    return true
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

@MainActor private final class SparkleDelegate: NSObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
  private weak var updates: Updates?
  private let feedURL: String?

  init(updates: Updates, feedURL: String?) {
    self.updates = updates
    self.feedURL = feedURL
  }

  // MARK: SPUUpdaterDelegate

  func feedURLString(for updater: SPUUpdater) -> String? { feedURL }

  func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
    updates?.didFindUpdate(version: item.displayVersionString)
  }

  func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: any Error) {
    updates?.didNotFindUpdate()
  }

  func updater(_ updater: SPUUpdater, userDidMake choice: SPUUserUpdateChoice, forUpdate updateItem: SUAppcastItem,
               state: SPUUserUpdateState) {
    if choice == .skip { updates?.didSkipUpdate() }
  }

  func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
               immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
    updates?.willInstallOnQuit(version: item.displayVersionString, install: immediateInstallHandler) ?? false
  }

  func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
    updates?.didFinishUpdateCycle(error: error)
  }

  // MARK: SPUStandardUserDriverDelegate

  var supportsGentleScheduledUpdateReminders: Bool { true }

  func standardUserDriverShouldHandleShowingScheduledUpdate(
    _ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool
  ) -> Bool {
    // Never pop an unsolicited modal over someone's terminal; Settings shows it gently instead.
    false
  }

  func standardUserDriverWillHandleShowingUpdate(
    _ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState
  ) {
    if !handleShowingUpdate {
      updates?.didFindUpdate(version: update.displayVersionString)
    } else if state.userInitiated {
      NSApp.activate()
    }
  }

  func standardUserDriverWillShowModalAlert() {
    NSApp.activate()
  }
}
