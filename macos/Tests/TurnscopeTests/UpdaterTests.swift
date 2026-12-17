import Foundation
import Testing

@testable import Turnscope

@Test func versionsCompareNumberByNumber() {
  let v = { (s: String) in Version(s)! }
  #expect(v("0.10.0") > v("0.9.3"))
  #expect(v("0.2.0") > v("0.1.9"))
  #expect(v("1.0") == v("1.0.0"))
  #expect(!(v("1.0") < v("1.0.0")))
  #expect(v("2") > v("1.99.99"))
  for bad in ["", ".", "1..2", "v1", "1.2a", "-1", "1.", " 1"] { #expect(Version(bad) == nil, "\(bad)") }
  #expect(Version(folder: "macos-v0.2.0")?.description == "0.2.0")
  #expect(Version(folder: "macos-v0.10.0") == v("0.10.0"))
  #expect(Version(folder: "macos-0.3.1") == v("0.3.1"))
  for bad in ["macos-v0.3.0-rc1", "macos", "macos-v", "build42"] { #expect(Version(folder: bad) == nil, "\(bad)") }
}

@Test func theLatestVersionComesFromTheRedirect() {
  let github = "https://github.com/joeychilson/turnscope/releases/download/macos-v0.2.0/Turnscope.dmg"
  #expect(Updater.release(status: 302, location: github) == .init(version: Version("0.2.0")!, image: URL(string: github)!))
  #expect(
    Updater.release(status: 307, location: "/download/macos-v0.10.1/Turnscope.dmg")
      == .init(version: Version("0.10.1")!, image: URL(string: "https://turnscope.app/download/macos-v0.10.1/Turnscope.dmg")!))
  for (status, location) in [
    (200, github), (302, nil), (302, github.replacingOccurrences(of: "https", with: "http")),
    (302, "https://github.com.example.net/macos-v9.0.0/Turnscope.dmg"),
    (302, "https://example.com/macos-v9.0.0/Turnscope.dmg"),
    (302, "https://someone@github.com/macos-v9.0.0/Turnscope.dmg"),
    (302, "https://turnscope.app:8443/download/macos-v9.0.0/Turnscope.dmg"),
    (302, "https://turnscope.app/download/macos-v9.0.0/Turnscope.zip"),
    (302, "https://turnscope.app/download/latest/Turnscope.dmg"),
  ] {
    #expect(Updater.release(status: status, location: location) == nil, "\(location ?? "nil")")
  }
}

@Test func downloadsComeOnlyFromTurnscopesHosts() {
  for good in [
    "https://turnscope.app/x", "https://dl.turnscope.app/x", "https://github.com/x",
    "https://objects.githubusercontent.com/x", "https://release-assets.githubusercontent.com/x",
  ] {
    #expect(Updater.isTrusted(URL(string: good)!), "\(good)")
  }
  for bad in [
    "http://turnscope.app/x", "https://evilturnscope.app/x", "https://turnscope.app.example.com/x",
    "https://githubusercontent.com.example.com/x", "https://github.com:444/x", "https://a@turnscope.app/x",
  ] {
    #expect(!Updater.isTrusted(URL(string: bad)!), "\(bad)")
  }
}

@Test func aLocalBuildNeverUpdates() async {
  #expect(await Updater.developerTeam() == nil)
  #expect(Updater.requirement(team: "ABCDE12345").hasSuffix(#"leaf[subject.OU] = "ABCDE12345" and notarized"#))
}

@Test @MainActor func onlyAReadyUpdateOffersRestart() throws {
  let home = try TempHome()
  let store = Store(url: home.url.appending(path: "state.json"), writable: true)
  let engine = Engine(state: State(), store: store, mode: .app)
  let updates = Updates(engine: engine, place: .replaceable)
  let panel = PanelModel(engine: engine, updates: updates)
  var closes = 0
  for phase in ["downloading", "verifying", "restarting"] {
    updates.pretend(phase)
    #expect(updates.action == nil)
    #expect(panel.items(on: .settings).last == .updateAutomatically)
    updates.press(.restart) { closes += 1 }
  }
  #expect(closes == 0)
  updates.pretend("ready")
  #expect(panel.items(on: .settings).last == .update(.restart))
  updates.press(.restart) { closes += 1 }
  #expect(closes == 1)
}

@Test @MainActor func replacementWaitsForThePreviousCopyToExit() async throws {
  let home = try TempHome()
  let url = home.url.appending(path: "app.lock")
  let previous = try #require(FileLock.take(url))
  // The old app can finish quitting only after the new one gives the main actor back.
  let quit = Task { @MainActor [previous = consume previous] in
    withExtendedLifetime(previous) { #expect(FileLock.isHeld(url)) }
  }
  let replacement = await OneCopy.lock(at: url)
  await quit.value
  try withExtendedLifetime(replacement) {
    try #require(replacement != nil)
    #expect(FileLock.take(url) == nil)
  }
}

@Test func copiesThatCantBeReplacedAreRecognised() throws {
  let home = try TempHome()
  try home.write("Apps/Turnscope.app/Contents/Info.plist", "")
  let app = home.url.appending(path: "Apps/Turnscope.app")
  #expect(Updater.place(of: app) == .replaceable)
  try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: home.path + "/Apps")
  defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.path + "/Apps") }
  #expect(Updater.place(of: app) == .unwritableFolder)
  #expect(Updater.place(of: URL(fileURLWithPath: "/private/var/folders/x/AppTranslocation/1/d/Turnscope.app")) == .diskImage)
}

@Test func anythingThatIsntASignedImageIsRefusedUnopened() throws {
  let home = try TempHome()
  try home.write("Turnscope.dmg", "not a disk image")
  #expect(throws: Updater.Failure.untrusted) {
    try Updater.unpack(home.url.appending(path: "Turnscope.dmg"), meeting: "always", into: home.url, newerThan: Version("0.1.0")!)
  }
}

// MARK: Real disk images (TURNSCOPE_SLOW_TESTS=1)

private let slow = ProcessInfo.processInfo.environment["TURNSCOPE_SLOW_TESTS"] == "1"

private func run(_ arguments: String...) throws {
  let result = Subprocess.run(arguments[0], Array(arguments.dropFirst()), timeout: .seconds(60))
  guard result?.status == 0 else { throw CocoaError(.featureUnsupported) }
}

/// A disk image holding a Turnscope.app, signed as asked ("-" is ad hoc; nil leaves it unsigned).
private func makeImage(in home: TempHome, version: String = "9.9.9", minimumSystem: String = "26.0",
                       identifier: String = Env.bundleID, signImage: Bool) throws -> URL {
  let app = home.path + "/src/Turnscope.app"
  try home.write("src/Turnscope.app/Contents/Info.plist", """
    <?xml version="1.0" encoding="UTF-8"?>
    <plist version="1.0"><dict>
    <key>CFBundleIdentifier</key><string>\(identifier)</string>
    <key>CFBundleExecutable</key><string>Turnscope</string>
    <key>CFBundleShortVersionString</key><string>\(version)</string>
    <key>LSMinimumSystemVersion</key><string>\(minimumSystem)</string>
    </dict></plist>
    """)
  try FileManager.default.createDirectory(atPath: app + "/Contents/MacOS", withIntermediateDirectories: true)
  try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: app + "/Contents/MacOS/Turnscope")
  try run("/usr/bin/codesign", "-f", "-s", "-", "-i", identifier, app)
  let image = home.path + "/Turnscope.dmg"
  try run("/usr/bin/hdiutil", "create", "-quiet", "-srcfolder", home.path + "/src", "-volname", "Turnscope", "-format", "UDZO", image)
  if signImage { try run("/usr/bin/codesign", "-s", "-", image) }
  try FileManager.default.removeItem(atPath: home.path + "/src")
  return URL(fileURLWithPath: image)
}

private func nothingMounted(from home: TempHome) -> Bool {
  let info = Subprocess.run("/usr/bin/hdiutil", ["info"], timeout: .seconds(30)).map { String(decoding: $0.output, as: UTF8.self) }
  return info?.contains(home.path) == false && info?.contains(realPath(home.path) ?? home.path) == false
}

/// `hdiutil` mounts racing one another sometimes leave a volume unmounted, which the app never does: one at a time.
@Suite(.serialized, .enabled(if: slow)) struct DiskImageTests {
  @Test(arguments: [false, true])
  func unsignedAndAdHocImagesAreRefused(_ adHoc: Bool) throws {
    let home = try TempHome()
    let image = try makeImage(in: home, signImage: adHoc)
    let folder = try Updater.stagingFolder(beside: home.url.appending(path: "Turnscope.app"))
    defer { try? FileManager.default.removeItem(at: folder) }
    #expect(throws: Updater.Failure.untrusted) {
      try Updater.unpack(image, meeting: Updater.requirement(team: "ABCDE12345"), into: folder, newerThan: Version("0.1.0")!)
    }
    // An unsigned image is refused whatever the requirement.
    if !adHoc {
      #expect(throws: Updater.Failure.untrusted) {
        try Updater.unpack(image, meeting: "always", into: folder, newerThan: Version("0.1.0")!)
      }
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    #expect(nothingMounted(from: home))
  }

  @Test(arguments: [
    ("0.1.0", "26.0", Env.bundleID, Updater.Failure.notNewer),
    ("9.9.9", "99.0", Env.bundleID, .needsNewerMacOS),
    ("9.9.9", "26.0", "com.example.other", .untrusted),
  ])
  func copiesThatArentNewerOrDontFitAreRefused(_ version: String, _ minimum: String, _ id: String, _ failure: Updater.Failure)
    throws
  {
    let home = try TempHome()
    let image = try makeImage(in: home, version: version, minimumSystem: minimum, identifier: id, signImage: true)
    let folder = try Updater.stagingFolder(beside: home.url.appending(path: "Turnscope.app"))
    defer { try? FileManager.default.removeItem(at: folder) }
    #expect(throws: failure) { try Updater.unpack(image, meeting: "always", into: folder, newerThan: Version("0.1.0")!) }
    #expect(nothingMounted(from: home))
  }

  /// The whole path a real update takes, with a requirement an ad hoc signature meets standing in for Developer ID.
  @Test func aConfirmedCopyIsStagedAndSwappedIn() throws {
    let home = try TempHome()
    try home.write("Applications/Turnscope.app/Contents/Info.plist", "old")
    let installed = home.url.appending(path: "Applications/Turnscope.app")
    let image = try makeImage(in: home, signImage: true)
    let folder = try Updater.stagingFolder(beside: installed)
    let staged = try Updater.unpack(image, meeting: "always", into: folder, newerThan: Version("0.1.0")!)
    #expect(staged.version == Version("9.9.9"))
    #expect(nothingMounted(from: home))
    #expect(!FileManager.default.fileExists(atPath: image.path))
    try Updater.swap(staged, replacing: installed)
    #expect(home.read("Applications/Turnscope.app/Contents/Info.plist")?.contains("9.9.9") == true)
    #expect((try? String(contentsOf: staged.app.appending(path: "Contents/Info.plist"), encoding: .utf8)) == "old")
  }
}
