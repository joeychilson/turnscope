import AppKit
import Darwin
import Foundation
import Observation
import Security

/// Keeping Turnscope current. Asks turnscope.app which version is latest once a day (hourly after a failure, and at
/// once when Settings opens). With a newer one it either only says so, or, when this copy updates itself ("Update
/// automatically" on, in a folder it can replace), downloads and stages it in the background, swaps it in while the
/// panel is closed, and hands over to the new copy. Update in Settings does the same on request. Only a copy its
/// developer signed ever asks.
@MainActor @Observable final class Updates {
  nonisolated enum Phase: Equatable, Sendable {
    case current
    case available(Version)
    case downloading(Version)
    case verifying(Version)
    case ready(Version)
    case restarting
    case failed(Version)
  }

  nonisolated enum Action: Hashable { case update, download, restart }

  private(set) var phase = Phase.current
  private(set) var team: String?
  /// Only a replaceable copy updates itself, and nothing may point at a disk image's copy.
  let place: Updater.Place

  var action: Action? {
    switch phase {
    case .available: place == .replaceable ? .update : .download
    case .failed: .download
    case .ready: .restart
    case .current, .downloading, .verifying, .restarting: nil
    }
  }

  /// Whether the panel is on screen: nothing is swapped in under the person's eyes.
  @ObservationIgnored var panelIsOpen: () -> Bool = { false }
  /// Starts the copy just swapped in and quits; false when it couldn't start, and this copy carries on.
  @ObservationIgnored var handOver: () async -> Bool = { false }
  @ObservationIgnored private let engine: Engine
  @ObservationIgnored private let app = Bundle.main.bundleURL
  @ObservationIgnored private var release: Updater.Release?
  @ObservationIgnored private var staged: Updater.Staged?
  /// Update was pressed before the release it names was known.
  @ObservationIgnored private var wanted = false
  @ObservationIgnored private var asked = false
  @ObservationIgnored private var sleeper: Task<Void, Never>?

  static let current = Version(Env.version)!

  init(engine: Engine, place: Updater.Place) {
    self.engine = engine
    self.place = place
  }

  func start() async {
    #if DEBUG
    if let fake = ProcessInfo.processInfo.environment["TURNSCOPE_UPDATE"] {
      pretend(fake)
      guard fake == "check" else { return }
    }
    #endif
    if team == nil { team = await Updater.developerTeam() }
    guard team != nil else { return }
    if let latest = engine.state.updateCheck.latest.flatMap(Version.init), latest > Self.current {
      phase = .available(latest)
      asked = true
    }
    while !Task.isCancelled {
      if asked || Env.now() >= nextCheck {
        asked = false
        await check()
      }
      await sleep(until: nextCheck)
    }
  }

  func checkSoon() {
    guard team != nil else { return }
    let check = engine.state.updateCheck
    let last = max(check.checkedAt ?? .distantPast, check.failedAt ?? .distantPast)
    guard abs(Env.now().timeIntervalSince(last)) > 60 else { return }
    asked = true
    sleeper?.cancel()
  }

  func press(_ action: Action, closePanel: () -> Void) {
    guard self.action == action else { return }
    switch action {
    case .update:
      wanted = true
      update()
    case .download:
      NSWorkspace.shared.open(Updater.latestURL)
    case .restart:
      // Closing the panel installs the verified copy through the same path as clicking away.
      closePanel()
    }
  }

  /// "Update automatically" was turned on: an update waiting for it starts.
  func settingsChanged() {
    if case .available = phase, updatesItself { update() }
  }

  // MARK: Steps

  private var updatesItself: Bool { engine.settings.updateAutomatically && place == .replaceable }

  /// A day after the last answer, an hour after a failure. A time recorded in the future (a clock set back) counts as
  /// now.
  private var nextCheck: Date {
    let check = engine.state.updateCheck, now = Env.now()
    if let failed = check.failedAt, failed >= check.checkedAt ?? .distantPast { return min(failed, now) + 3600 }
    return min(check.checkedAt ?? .distantPast, now) + 86400
  }

  private func check() async {
    let now = Env.now()
    do throws(Updater.Failure) {
      let release = try await Updater.latest()
      engine.update { $0.updateCheck = UpdateCheck(checkedAt: now, latest: release.version.description) }
      found(release)
    } catch {
      debugLog("update check: \(error)")
      engine.update { $0.updateCheck.failedAt = now }
    }
  }

  private func found(_ release: Updater.Release) {
    // A fresh check while Settings is open must not replace an update already in progress.
    switch phase {
    case .downloading, .verifying, .ready, .restarting: return
    case .current, .available, .failed: break
    }
    guard release.version > Self.current else {
      phase = .current
      return
    }
    self.release = release
    phase = .available(release.version)
    if wanted || updatesItself { update() }
  }

  private func update() {
    guard case .available = phase, let release, let team else { return }
    phase = .downloading(release.version)
    Task {
      do throws(Updater.Failure) {
        let verified = try await Updater.stage(release, team: team, replacing: app) {
          self.phase = .verifying(release.version)
        }
        staged = verified
        phase = .ready(verified.version)
      } catch {
        debugLog("update to \(release.version): \(error)")
        phase = .failed(release.version)
        return
      }
      installIfClosed()
    }
  }

  /// Swaps a staged update in, unless the panel is on screen (it calls this as it closes).
  func installIfClosed() {
    guard let staged, !panelIsOpen() else { return }
    self.staged = nil
    phase = .restarting
    Task {
      do throws(Updater.Failure) {
        try await Updater.install(staged, replacing: app)
      } catch {
        phase = .failed(staged.version)
        return
      }
      if await !handOver() { phase = .failed(staged.version) }
    }
  }

  private func sleep(until date: Date) async {
    let seconds = max(date.timeIntervalSince(Env.now()), 1)
    let sleeper = Task { _ = try? await Task.sleep(for: .seconds(seconds), tolerance: .seconds(60)) }
    self.sleeper = sleeper
    await sleeper.value
  }

  #if DEBUG
  /// `TURNSCOPE_UPDATE` shows the named phase for 0.2.0 for captures; `check` asks
  /// turnscope.app for real. Either way as if a developer had signed this copy, whose team no real release matches.
  func pretend(_ fake: String) {
    team = "DEBUG"
    let next = Version("0.2.0")!
    switch fake {
    case "available": phase = .available(next)
    case "downloading": phase = .downloading(next)
    case "verifying": phase = .verifying(next)
    case "ready": phase = .ready(next)
    case "restarting": phase = .restarting
    case "failed": phase = .failed(next)
    default: break
    }
  }
  #endif
}

/// Updates from turnscope.app: which version is latest, then downloading a newer copy, having macOS confirm it was
/// signed by this copy's developer, staging it beside the installed copy, and swapping it in. Anything refused leaves
/// nothing behind. When to check, stage and install is the app's to decide; every step here blocks, off the main actor.
nonisolated enum Updater {
  static let latestURL = URL(string: "https://turnscope.app/download/macos")!

  struct Release: Sendable, Equatable {
    let version: Version
    let image: URL
  }

  struct Staged: Sendable {
    let version: Version
    let app: URL
    /// The temporary folder holding it, removed by `install`.
    let folder: URL
  }

  enum Failure: Error, Sendable, Equatable {
    case unreachable
    /// A host that isn't Turnscope's, or a signature that isn't this copy's developer's.
    case untrusted
    case tooLarge
    case notNewer
    case needsNewerMacOS
    case failed
  }

  enum Place: Sendable, Equatable {
    case replaceable
    /// A read-only volume, which is its disk image, or App Translocation. Nothing may point at such a copy either.
    case diskImage
    case unwritableFolder
  }

  static let maxImageSize = 32 << 20

  // MARK: Checking

  /// The latest release, from where turnscope.app's download redirects, without following it. Sends no login,
  /// cookie or identifier.
  @concurrent static func latest() async throws(Failure) -> Release {
    var request = URLRequest(url: latestURL)
    request.httpMethod = "HEAD"
    let response: URLResponse
    do { (_, response) = try await session.data(for: request, delegate: NoRedirects()) } catch {
      throw .unreachable
    }
    guard let http = response as? HTTPURLResponse,
      let release = release(status: http.statusCode, location: http.value(forHTTPHeaderField: "Location"))
    else { throw .unreachable }
    return release
  }

  /// The release a redirect names: `…/<folder>/Turnscope.dmg` on turnscope.app or github.com.
  static func release(status: Int, location: String?) -> Release? {
    guard (300..<400).contains(status), let location,
      let url = URL(string: location, relativeTo: latestURL)?.absoluteURL, url.scheme == "https",
      url.user == nil, url.port == nil, ["turnscope.app", "github.com"].contains(url.host()?.lowercased()),
      url.lastPathComponent == "Turnscope.dmg",
      let version = Version(folder: url.deletingLastPathComponent().lastPathComponent)
    else { return nil }
    return Release(version: version, image: url)
  }

  /// Whether a download may come from `url`: HTTPS from turnscope.app, its subdomains, github.com, or GitHub's file
  /// hosts.
  static func isTrusted(_ url: URL) -> Bool {
    guard url.scheme == "https", url.user == nil, url.port == nil || url.port == 443,
      let host = url.host()?.lowercased()
    else { return false }
    return host == "turnscope.app" || host.hasSuffix(".turnscope.app") || host == "github.com"
      || host.hasSuffix(".githubusercontent.com")
  }

  // MARK: Signatures

  private static let developerID =
    "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
    + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"

  /// What a disk image must meet: a notarized Developer ID signature from `team`. A copy inside must also be Turnscope.
  static func requirement(team: String) -> String {
    developerID + " and certificate leaf[subject.OU] = \"\(team)\" and notarized"
  }

  /// The Developer ID team that signed this running copy; nil for a local build, which never updates.
  @concurrent static func developerTeam() async -> String? {
    var code: SecCode?
    var requirement: SecRequirement?
    var staticCode: SecStaticCode?
    var info: CFDictionary?
    guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
      SecRequirementCreateWithString(developerID as CFString, [], &requirement) == errSecSuccess,
      SecCodeCheckValidity(code, [], requirement) == errSecSuccess,
      SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
      SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
        == errSecSuccess
    else { return nil }
    return (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
  }

  private static func meets(_ url: URL, _ requirement: String) -> Bool {
    var code: SecStaticCode?
    var compiled: SecRequirement?
    let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
    return SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess && code != nil
      && SecRequirementCreateWithString(requirement as CFString, [], &compiled) == errSecSuccess
      && SecStaticCodeCheckValidityWithErrors(code!, flags, compiled, nil) == errSecSuccess
  }

  // MARK: Where this copy runs

  static func place(of app: URL) -> Place {
    var volume = statfs()
    if app.path.contains("/AppTranslocation/")
      || (statfs(app.path, &volume) == 0 && volume.f_flags & UInt32(MNT_RDONLY) != 0)
    {
      return .diskImage
    }
    // Swapping moves the copy's own folder, which takes write access to it and to the folder holding it.
    return access(app.deletingLastPathComponent().path, W_OK) == 0 && access(app.path, W_OK) == 0
      ? .replaceable : .unwritableFolder
  }

  // MARK: Staging and installing

  @concurrent static func stage(_ release: Release, team: String, replacing installed: URL,
                                verifying: @MainActor @Sendable () -> Void) async throws(Failure) -> Staged
  {
    let folder = try stagingFolder(beside: installed)
    do throws(Failure) {
      let image = folder.appending(path: "Turnscope.dmg")
      try await download(release.image, to: image)
      await verifying()
      return try unpack(image, meeting: requirement(team: team), into: folder, newerThan: Version(Env.version)!)
    } catch {
      try? FileManager.default.removeItem(at: folder)
      throw error
    }
  }

  /// Swaps the staged copy in for `installed` in one step, then removes the old one. The running copy carries on from
  /// memory until it hands over to the new one.
  @concurrent static func install(_ staged: Staged, replacing installed: URL) async throws(Failure) {
    defer { try? FileManager.default.removeItem(at: staged.folder) }
    // The staged copy may have waited days in a temporary folder that macOS cleans: confirm it's still whole.
    guard let team = await developerTeam(), meets(staged.app, appRequirement(requirement(team: team))) else {
      throw .untrusted
    }
    try swap(staged, replacing: installed)
  }

  /// A new temporary folder on `installed`'s volume, so the swap is a rename.
  static func stagingFolder(beside installed: URL) throws(Failure) -> URL {
    do {
      return try FileManager.default.url(
        for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: installed, create: true)
    } catch {
      throw .failed
    }
  }

  /// Confirms the disk image, copies Turnscope out of it into `folder`, and confirms the copy: the same signature,
  /// Turnscope's identifier, a newer version, and no newer macOS needed. The image is deleted once copied out of; on a
  /// refusal, `folder` is left to the caller.
  static func unpack(_ image: URL, meeting requirement: String, into folder: URL, newerThan current: Version)
    throws(Failure) -> Staged
  {
    // macOS confirms the image before anything reads what's inside it.
    guard meets(image, requirement) else { throw .untrusted }
    guard let mount = attach(image, under: folder) else { throw .failed }
    let app = folder.appending(path: "Turnscope.app")
    var copied = false
    do {
      let source = mount.appending(path: "Turnscope.app")
      let kind = try FileManager.default.attributesOfItem(atPath: source.path)[.type] as? FileAttributeType
      if kind == .typeDirectory {
        try FileManager.default.copyItem(at: source, to: app)
        copied = true
      }
    } catch {}
    detach(mount)
    try? FileManager.default.removeItem(at: image)
    guard copied else { throw .failed }
    guard meets(app, appRequirement(requirement)) else { throw .untrusted }
    let info = NSDictionary(contentsOf: app.appending(path: "Contents/Info.plist")) as? [String: Any]
    guard let version = (info?["CFBundleShortVersionString"] as? String).flatMap(Version.init) else { throw .failed }
    guard version > current else { throw .notNewer }
    let os = ProcessInfo.processInfo.operatingSystemVersion
    let minimum = (info?["LSMinimumSystemVersion"] as? String).flatMap(Version.init) ?? Version("0")!
    guard minimum <= Version("\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)")! else {
      throw .needsNewerMacOS
    }
    return Staged(version: version, app: app, folder: folder)
  }

  /// The swap itself, one `renamex_np` with `RENAME_SWAP`: `installed` is never missing, even for a moment.
  static func swap(_ staged: Staged, replacing installed: URL) throws(Failure) {
    guard renamex_np(staged.app.path, installed.path, UInt32(RENAME_SWAP)) == 0 else { throw .failed }
  }

  private static func appRequirement(_ requirement: String) -> String {
    requirement + " and identifier \"\(Env.bundleID)\""
  }

  // MARK: Downloading

  private static let session = Request.privateSession(timeout: 30, resource: 600)

  private static func download(_ url: URL, to file: URL) async throws(Failure) {
    guard isTrusted(url) else { throw .untrusted }
    var data = Data()
    do {
      let (bytes, response) = try await session.bytes(from: url, delegate: TrustedRedirects())
      guard let http = response as? HTTPURLResponse else { throw Failure.unreachable }
      // A redirect left unfollowed went somewhere untrusted.
      if (300..<400).contains(http.statusCode) { throw Failure.untrusted }
      guard http.statusCode == 200, let final = http.url, isTrusted(final) else { throw Failure.unreachable }
      guard http.expectedContentLength <= maxImageSize else { throw Failure.tooLarge }
      data.reserveCapacity(max(0, Int(http.expectedContentLength)))
      for try await byte in bytes {
        data.append(byte)
        if data.count > maxImageSize { throw Failure.tooLarge }
      }
    } catch let failure as Failure {
      throw failure
    } catch {
      throw .unreachable
    }
    do { try data.write(to: file) } catch { throw .failed }
  }

  // MARK: Disk images

  /// Mounts the image read-only, hidden from Finder and not opened, under `folder`. Anything short of exactly one
  /// mounted volume lets go of the image again.
  private static func attach(_ image: URL, under folder: URL) -> URL? {
    let result = Subprocess.run(
      "/usr/bin/hdiutil",
      ["attach", "-readonly", "-nobrowse", "-noautoopen", "-mountrandom", folder.path, "-plist", image.path],
      timeout: .seconds(120))
    let entities = result.flatMap { try? PropertyListSerialization.propertyList(from: Data($0.output), format: nil) }
      .flatMap { ($0 as? [String: Any])?["system-entities"] as? [[String: Any]] }
    let mounts = entities?.compactMap { $0["mount-point"] as? String } ?? []
    guard result?.status == 0, mounts.count == 1 else {
      detachAll(of: image)
      return nil
    }
    return URL(fileURLWithPath: mounts[0])
  }

  private static func detach(_ mount: URL) {
    for arguments in [["detach", mount.path], ["detach", "-force", mount.path]] {
      if Subprocess.run("/usr/bin/hdiutil", arguments, timeout: .seconds(60))?.status == 0 { return }
    }
  }

  /// Lets go of every disk attached from `image`, mounted or not, as `hdiutil info` lists them.
  private static func detachAll(of image: URL) {
    let info = Subprocess.run("/usr/bin/hdiutil", ["info", "-plist"], timeout: .seconds(30))
      .flatMap { try? PropertyListSerialization.propertyList(from: Data($0.output), format: nil) as? [String: Any] }
    let path = realPath(image.path)
    for attached in info?["images"] as? [[String: Any]] ?? []
    where (attached["image-path"] as? String).flatMap(realPath) == path {
      let disks = (attached["system-entities"] as? [[String: Any]] ?? []).compactMap { $0["dev-entry"] as? String }
      // The whole disk, not a partition (`/dev/disk7`, not `/dev/disk7s1`), takes the rest with it.
      if let disk = disks.first(where: { !$0.dropFirst("/dev/disk".count).contains("s") }) {
        detach(URL(fileURLWithPath: disk))
      }
    }
  }
}

private nonisolated final class TrustedRedirects: NSObject, URLSessionTaskDelegate, Sendable {
  // The completion-handler form: Swift 6.3 crashes emitting the async form's Objective-C thunk.
  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(request.url.map(Updater.isTrusted) == true ? request : nil)
  }
}

/// A release's version, compared number by number: 0.10.0 is newer than 0.9.3, and 1.0 is 1.0.0.
nonisolated struct Version: Comparable, Sendable, CustomStringConvertible {
  let numbers: [Int]

  init?(_ text: some StringProtocol) {
    var numbers: [Int] = []
    for part in text.split(separator: ".", omittingEmptySubsequences: false) {
      guard !part.isEmpty, part.utf8.allSatisfy({ (0x30...0x39).contains($0) }), let n = Int(part) else { return nil }
      numbers.append(n)
    }
    self.numbers = numbers
  }

  /// The version a release folder's name ends with: `macos-v0.2.0` is 0.2.0. It must start the name or follow `v` or
  /// `-`, so `macos-v0.3.0-rc1` is no version rather than version 1.
  init?(folder: String) {
    let tail = folder.reversed().prefix { $0 == "." || ("0"..."9").contains($0) }
    let before = folder.dropLast(tail.count).last
    guard before == nil || before == "v" || before == "-" else { return nil }
    self.init(String(tail.reversed()).trimmingCharacters(in: CharacterSet(charactersIn: ".")))
  }

  var description: String { numbers.map(String.init).joined(separator: ".") }

  static func < (a: Version, b: Version) -> Bool {
    for i in 0..<max(a.numbers.count, b.numbers.count) {
      let x = a.number(i), y = b.number(i)
      if x != y { return x < y }
    }
    return false
  }

  static func == (a: Version, b: Version) -> Bool { !(a < b) && !(b < a) }

  private func number(_ i: Int) -> Int { i < numbers.count ? numbers[i] : 0 }
}
