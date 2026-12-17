import Foundation
import Testing

@testable import Turnscope

@Test func aLocalBuildNeverUpdates() async {
  #expect(await Updates.isDeveloperSigned() == false)
}

@Test func diskImageCopiesAreRecognised() throws {
  let home = try TempHome()
  try home.write("Apps/Turnscope.app/Contents/Info.plist", "")
  let app = home.url.appending(path: "Apps/Turnscope.app")
  #expect(!Updates.isDiskImage(app))
  #expect(Updates.isDiskImage(URL(fileURLWithPath: "/private/var/folders/x/AppTranslocation/1/d/Turnscope.app")))
}

@Test @MainActor func settingsFooterMatchesUpdatePhase() throws {
  let home = try TempHome()
  let store = Store(url: home.url.appending(path: "state.json"), writable: true)
  let engine = Engine(state: State(), store: store, mode: .app)
  let updates = Updates(engine: engine, onDiskImage: false)
  let panel = PanelModel(engine: engine, updates: updates)
  var closes = 0

  #expect(updates.action == nil)
  #expect(panel.items(on: .settings).last == .copyDiagnostics)

  updates.pretend("available")
  #expect(updates.action == .update)
  #expect(panel.items(on: .settings).last == .update(.update))

  updates.pretend("ready")
  #expect(updates.action == .restart)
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
