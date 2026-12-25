import Foundation
import Testing

@testable import Turnscope

private let exe = URL(fileURLWithPath: "/Applications/Turnscope.app/Contents/MacOS/Turnscope")

/// A copy of Turnscope at `folder`, as far as its bundle says.
private func makeCopy(in home: TempHome, _ folder: String, id: String = Env.bundleID) throws -> String {
  try home.write("\(folder)/Turnscope.app/Contents/MacOS/Turnscope", "#!/bin/sh\n", mode: 0o755)
  try home.write("\(folder)/Turnscope.app/Contents/Info.plist", """
    <?xml version="1.0" encoding="UTF-8"?>
    <plist version="1.0"><dict><key>CFBundleIdentifier</key><string>\(id)</string></dict></plist>
    """)
  return home.path + "/\(folder)/Turnscope.app/Contents/MacOS/Turnscope"
}

private func link(_ home: TempHome, to target: String) throws {
  try FileManager.default.createDirectory(atPath: home.path + "/.local/bin", withIntermediateDirectories: true)
  try FileManager.default.createSymbolicLink(atPath: home.path + "/.local/bin/turnscope", withDestinationPath: target)
}

@Test func installNeverReplacesAnything() async throws {
  let home = try TempHome()
  let command = CommandLink(home: home.url, executable: exe, shell: "/bin/zsh")
  try home.write(".local/bin/turnscope", "someone's own script")
  await #expect(throws: Refusal.taken) { try await command.install() }
  await #expect(throws: Refusal.taken) { try await command.replace() }
  #expect(home.read(".local/bin/turnscope") == "someone's own script")

  try FileManager.default.removeItem(atPath: command.link)
  try link(home, to: "/usr/bin/true")
  await #expect(throws: Refusal.taken) { try await command.install() }
  await #expect(throws: Refusal.taken) { try await command.replace() }
  #expect(try FileManager.default.destinationOfSymbolicLink(atPath: command.link) == "/usr/bin/true")
}

@Test func installLinksThisCopyOnce() async throws {
  let home = try TempHome()
  let command = CommandLink(home: home.url, executable: exe, shell: "/bin/zsh")
  try await command.install()
  try await command.install()
  #expect(try FileManager.default.destinationOfSymbolicLink(atPath: command.link) == exe.path)
}

@Test(arguments: ["Old", "/Volumes/Turnscope 0.1.0/Turnscope.app/Contents/MacOS/Turnscope"])
func replaceSwapsOnlyALinkToAnotherCopy(_ other: String) async throws {
  let home = try TempHome()
  let command = CommandLink(home: home.url, executable: exe, shell: "/bin/zsh")
  // Another copy that's there, or one since deleted (its disk image ejected).
  try link(home, to: other.hasPrefix("/") ? other : try makeCopy(in: home, other))
  await #expect(throws: Refusal.taken) { try await command.install() }
  try await command.replace()
  #expect(try FileManager.default.destinationOfSymbolicLink(atPath: command.link) == exe.path)
  #expect(try FileManager.default.contentsOfDirectory(atPath: home.path + "/.local/bin") == ["turnscope"])
}

@Test func replaceLeavesOtherProgramsAlone() async throws {
  let home = try TempHome()
  let command = CommandLink(home: home.url, executable: exe, shell: "/bin/zsh")
  let lookalike = try makeCopy(in: home, "Other", id: "com.example.other")
  try link(home, to: lookalike)
  await #expect(throws: Refusal.taken) { try await command.replace() }
  #expect(try FileManager.default.destinationOfSymbolicLink(atPath: command.link) == lookalike)
}

@Test(arguments: [
  ("/bin/zsh", ".zprofile", nil as String?),
  ("/bin/zsh", ".zprofile", "export EDITOR=vim"),
  ("/bin/zsh", ".zprofile", "export EDITOR=vim\n"),
  ("/bin/bash", ".bash_profile", nil),
  ("/opt/homebrew/bin/fish", ".config/fish/config.fish", "set -g fish_greeting\r\n"),
])
func addToPathAppendsOnceKeepingEveryByte(_ shell: String, _ file: String, _ original: String?) async throws {
  let home = try TempHome()
  if let original { try home.write(file, original, mode: 0o600) }
  let command = CommandLink(home: home.url, executable: exe, shell: shell)
  try command.addToPath()
  try command.addToPath()
  let line = shell.hasSuffix("fish") ? "fish_add_path ~/.local/bin" : #"export PATH="$HOME/.local/bin:$PATH""#
  let gap = original.map { $0.utf8.last == 0x0A ? "\n" : "\n\n" } ?? ""
  #expect(home.read(file) == (original ?? "") + gap + "# Added by Turnscope\n" + line + "\n")
  if original != nil { #expect(home.snapshot()[file]?.hasPrefix("600 ") == true) }
}

@Test func addToPathUsesTheProfileBashReads() async throws {
  let home = try TempHome()
  try home.write(".profile", "umask 022\n")
  try CommandLink(home: home.url, executable: exe, shell: "/bin/bash").addToPath()
  #expect(home.read(".bash_profile") == nil)
  #expect(home.read(".profile")?.hasPrefix("umask 022\n\n# Added by Turnscope\n") == true)
}

@Test func addToPathLeavesAFileThatMentionsLocalBin() async throws {
  let home = try TempHome()
  try home.write(".zprofile", "path+=(~/.local/bin)")
  let before = home.snapshot()
  let command = CommandLink(home: home.url, executable: exe, shell: "/bin/zsh")
  try command.addToPath()
  #expect(home.snapshot() == before)
  #expect(throws: Refusal.unknownShell("tcsh")) {
    try CommandLink(home: home.url, executable: exe, shell: "/bin/tcsh").addToPath()
  }
}

/// The whole flow, asking a real zsh login shell that reads only the throwaway home's startup files.
@Test func statusFollowsTheLoginShell() async throws {
  let home = try TempHome()
  let program = try makeCopy(in: home, "Apps")
  let command = CommandLink(home: home.url, executable: URL(fileURLWithPath: program), shell: "/bin/zsh")
  #expect(await command.status() == .notInstalled)
  try await command.install()
  #expect(await command.status() == .onPath(command.link))
  // Linked by an earlier version, which left the PATH to a second button.
  try FileManager.default.removeItem(atPath: home.path + "/.zprofile")
  #expect(await command.status() == .notInstalled)
  try await command.install()
  #expect(await command.status() == .onPath(command.link))
}
