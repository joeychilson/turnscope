import Foundation
import SQLite3
import Testing

@testable import Turnscope

/// A throwaway home folder, removed when the test ends.
final class TempHome {
  let url: URL
  var path: String { url.path }

  init() throws {
    url = FileManager.default.temporaryDirectory.appending(path: "turnscope-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
  }

  deinit { try? FileManager.default.removeItem(at: url) }

  func write(_ relative: String, _ text: String, mode: Int = 0o644) throws {
    let file = url.appending(path: relative)
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
  }

  func read(_ relative: String) -> String? {
    (try? Data(contentsOf: url.appending(path: relative))).map { String(decoding: $0, as: UTF8.self) }
  }

  /// Every file, folder and link under the home folder, with its bytes and permissions.
  func snapshot() -> [String: String] {
    var out: [String: String] = [:]
    let fm = FileManager.default
    for case let relative as String in fm.enumerator(atPath: path)! {
      let full = path + "/" + relative
      let attributes = (try? fm.attributesOfItem(atPath: full)) ?? [:]
      let mode = attributes[.posixPermissions] as? Int ?? 0
      switch attributes[.type] as? FileAttributeType {
      case .typeSymbolicLink: out[relative] = "link → " + ((try? fm.destinationOfSymbolicLink(atPath: full)) ?? "")
      case .typeDirectory: out[relative] = "folder \(String(mode, radix: 8))"
      default: out[relative] = "\(String(mode, radix: 8)) " + (read(relative) ?? "")
      }
    }
    return out
  }
}

private let exe = URL(fileURLWithPath: "/Applications/Turnscope.app/Contents/MacOS/Turnscope")

@Test(arguments: [(Agent.claudeCode, 3), (.codex, 2), (.opencode, 5), (.pi, 5), (.antigravity, 5)])
func limitsToolRemovesEverythingItMade(_ agent: Agent, _ expectedMade: Int) async throws {
  let home = try TempHome()
  let tool = LimitsTool(agent, home: home.url, executable: exe)
  #expect(try await tool.status() == .off)
  let made = try await tool.turnOn(made: 0)
  #expect(made == expectedMade)
  #expect(try await tool.status() == .on)
  #expect(try await tool.turnOn(made: made) == made)
  try await tool.turnOff(made: made)
  #expect(home.snapshot().isEmpty)
  #expect(try await tool.status() == .off)
}

/// A `~/.claude.json` the size Claude Code grows it to, written the way it writes it.
private func bigClaudeConfig() -> String {
  let projects = (0..<300).map { i in
    let history = (0..<8).map { j in
      "        {\n          \"display\": \"fix the \\\"flaky\\\" test #\(j) — ünïcode ✓\",\n          \"pastedContents\": {}\n        }"
    }
    return """
        "/Users/someone/Code/project-\(i)": {
          "allowedTools": [],
          "history": [
      \(history.joined(separator: ",\n"))
          ],
          "mcpContextUris": [],
          "mcpServers": {},
          "hasTrustDialogAccepted": true,
          "lastCost": 0.\(i)
        }
      """
  }
  return """
    {
      "numStartups": 412,
      "installMethod": "native",
      "autoUpdates": false,
      "tipsHistory": {
        "new-user-warmup": 7
      },
      "projects": {
    \(projects.joined(separator: ",\n"))
      },
      "oauthAccount": {
        "emailAddress": "someone@example.com"
      },
      "mcpServers": {
        "context7": {
          "type": "stdio",
          "command": "npx",
          "args": [
            "-y",
            "@upstash/context7-mcp"
          ],
          "env": {}
        }
      }
    }
    """
}

private let fixtures: [(Agent, String, String)] = [
  (.claudeCode, ".claude.json", bigClaudeConfig()),
  (.opencode, ".config/opencode/opencode.jsonc", """
    // OpenCode settings
    {
    \t"$schema": "https://opencode.ai/config.json",
    \t"theme": "tokyonight", // dark
    \t/* servers */
    \t"mcp": {
    \t\t"servers": {
    \t\t\t"context7": {
    \t\t\t\t"type": "remote",
    \t\t\t\t"url": "https://mcp.context7.com/mcp",
    \t\t\t},
    \t\t},
    \t},
    }

    """.replacingOccurrences(of: "\n", with: "\r\n")),
  (.codex, ".codex/config.toml", """
    model = "gpt-5.1-codex" # default

    [mcp_servers.context7]
    command = "npx"
    args = ["-y", "@upstash/context7-mcp"]

    [projects."/Users/someone/Code/turnscope"]
    trust_level = "trusted"
    """),
  (.pi, ".pi/agent/mcp.json", "{\n  \"mcpServers\": {}\n}\n"),
  (.antigravity, ".gemini/antigravity/mcp_config.json", "\u{FEFF}{\"mcpServers\": {}}"),
]

@Test(arguments: fixtures)
func limitsToolReturnsRealConfigsByteForByte(_ agent: Agent, _ file: String, _ original: String) async throws {
  let home = try TempHome()
  try home.write(file, original, mode: 0o600)
  let before = home.snapshot()
  let tool = LimitsTool(agent, home: home.url, executable: exe)
  for _ in 0..<3 {
    let made = try await tool.turnOn(made: 0)
    #expect(made == 0)
    #expect(try await tool.status() == .on)
    #expect(home.snapshot().count == before.count, "nothing left beside the file")
    try await tool.turnOff(made: made)
    #expect(home.snapshot() == before)
  }
}

@Test func limitsToolReplacesAnotherCopysEntry() async throws {
  let home = try TempHome()
  let other = #"{"mcpServers": {"turnscope": {"command": "/Volumes/Turnscope/Turnscope.app/Contents/MacOS/Turnscope", "args": ["mcp"]}}}"#
  try home.write(".pi/agent/mcp.json", other)
  let tool = LimitsTool(.pi, home: home.url, executable: exe)
  #expect(try await tool.status() == .anotherCopy)
  #expect(try await tool.turnOn(made: 2) == 2)
  #expect(try await tool.status() == .on)
  try await tool.turnOff(made: 0)
  #expect(home.read(".pi/agent/mcp.json") == #"{"mcpServers": {}}"#)
}

@Test func limitsToolEditsWhatALinkedConfigPointsAt() async throws {
  let home = try TempHome()
  try home.write("dotfiles/claude.json", "{\n  \"a\": 1\n}\n")
  try FileManager.default.createSymbolicLink(atPath: home.path + "/.claude.json", withDestinationPath: "dotfiles/claude.json")
  let before = home.snapshot()
  let tool = LimitsTool(.claudeCode, home: home.url, executable: exe)
  let made = try await tool.turnOn(made: 0)
  #expect(home.read("dotfiles/claude.json")?.contains("\"turnscope\"") == true)
  #expect(home.snapshot()[".claude.json"] == before[".claude.json"])
  try await tool.turnOff(made: made)
  #expect(home.snapshot() == before)
}

@Test func limitsToolPicksOpenCodesLayout() async throws {
  let home = try TempHome()
  let tool = LimitsTool(.opencode, home: home.url, executable: exe)
  try home.write(".config/opencode/opencode.json", #"{"mcp": {"x": {"type": "local", "command": ["x"]}}}"#)
  _ = try await tool.turnOn(made: 0)
  #expect(home.read(".config/opencode/opencode.json")?.contains(#""x": {"type": "local", "command": ["x"]}, "turnscope""#) == true)

  // OpenCode 1.x has opencode.db without a `credential` table and still uses `mcp`.
  try home.write(".config/opencode/opencode.json", "{}")
  let dbPath = home.url.appending(path: ".local/share/opencode/opencode.db")
  try FileManager.default.createDirectory(at: dbPath.deletingLastPathComponent(), withIntermediateDirectories: true)
  var db: OpaquePointer?
  #expect(sqlite3_open(dbPath.path, &db) == SQLITE_OK)
  #expect(sqlite3_exec(db, "CREATE TABLE session (id TEXT);", nil, nil, nil) == SQLITE_OK)
  sqlite3_close(db)
  #expect(try await tool.turnOn(made: 0) == 1)
  #expect(home.read(".config/opencode/opencode.json")?.contains(#""servers": {"#) == false)

  // OpenCode 2's `credential` table switches the layout to `mcp.servers`.
  try home.write(".config/opencode/opencode.json", "{}")
  #expect(sqlite3_open(dbPath.path, &db) == SQLITE_OK)
  #expect(sqlite3_exec(db, "CREATE TABLE credential (id TEXT, integration_id TEXT, value TEXT, active INTEGER);", nil, nil, nil) == SQLITE_OK)
  sqlite3_close(db)
  #expect(try await tool.turnOn(made: 0) == 2)
  #expect(home.read(".config/opencode/opencode.json")?.contains(#""servers": {"#) == true)
}

@Test(arguments: [
  (Agent.claudeCode, ".claude.json", "{\"a\": ", LimitsToolFailure.unreadable(file: ".claude.json")),
  (.pi, ".pi/agent/mcp.json", "{\"mcpServers\": [1]}", .unsafe(file: "mcp.json")),
  (.codex, ".codex/config.toml", "[mcp_servers]\nturnscope = { command = \"x\" }\n", .mentioned),
])
func limitsToolRefusalsChangeNothing(_ agent: Agent, _ file: String, _ original: String, _ failure: LimitsToolFailure)
  async throws
{
  let home = try TempHome()
  try home.write(file, original)
  let before = home.snapshot()
  let tool = LimitsTool(agent, home: home.url, executable: exe)
  await #expect(throws: failure) { try await tool.turnOn(made: 0) }
  try? await tool.turnOff(made: 3)
  #expect(home.snapshot() == before)
}

@Test func fileEditNeverWritesOverAFileThatChanged() throws {
  let home = try TempHome()
  try home.write("config.json", "agent's newer text")
  let before = home.snapshot()
  let path = home.path + "/config.json"
  #expect(try FileEdit.replace(path, with: Array("edit".utf8), expected: Array("what was read".utf8)) == false)
  #expect(try FileEdit.replace(path, with: Array("edit".utf8), expected: nil) == false)
  #expect(try FileEdit.remove(path, expected: Array("what was read".utf8)) == false)
  #expect(home.snapshot() == before)
}
