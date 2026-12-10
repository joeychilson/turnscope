import Testing

@testable import Turnscope

private let entry = TOMLEntry(command: "/Applications/Turn \"scope\".app/Contents/MacOS/Turnscope")

/// A realistic Codex config: other servers, trusted projects whose paths say "turnscope", comments, multi-line values.
private let codexConfig = #"""
  # Codex settings
  model = "gpt-5.1-codex"
  model_reasoning_effort = "high"
  notify = [
    "terminal-notifier", # a comment inside
    "-title", 'Codex',
  ]
  instructions = """
  Be brief.
  [not.a.table]
  """
  started = 1979-05-27 07:32:00Z

  [mcp_servers.context7]
  command = "npx"
  args = ["-y", "@upstash/context7-mcp"]
  env = { KEY = "value", nested = { deep = true } }

  [mcp_servers.limits]
  command = "/Applications/Turnscope.app/Contents/MacOS/Turnscope"

  [projects."/Users/someone/Code/turnscope"]
  trust_level = "trusted"

  [projects."/Users/someone/Code/turnscope-v2"]
  trust_level = "trusted" # turnscope

  [[profiles.list]]
  name = 'turnscope'
  """#

@Test(arguments: [
  "", "\n", "model = \"o3\"\n", "model = \"o3\"", "model = \"o3\"\r\n\r\n[x]\r\ny = 1\r\n", "a = 1 # no newline",
  "\n\n", codexConfig, codexConfig + "\n", codexConfig.replacingOccurrences(of: "\n", with: "\r\n"),
])
func tomlAddThenRemoveIsByteIdentical(_ original: String) throws {
  let text = try TOMLText(Array(original.utf8))
  #expect(try entry.find(in: text) == nil)
  let on = try entry.put(into: text)
  let onText = try TOMLText(on)
  let table = try #require(try entry.find(in: onText))
  #expect(table.command == entry.command && table.args == ["mcp"])
  #expect(try entry.put(into: onText) == on)
  let off = try #require(try entry.remove(from: onText))
  #expect(String(decoding: off, as: UTF8.self) == original)
}

@Test func tomlWritesTheTableAfterABlankLine() throws {
  let on = try entry.put(into: TOMLText(Array("model = \"o3\"\n".utf8)))
  #expect(String(decoding: on, as: UTF8.self) == #"""
    model = "o3"

    [mcp_servers.turnscope]
    command = "/Applications/Turn \"scope\".app/Contents/MacOS/Turnscope"
    args = ["mcp"]

    """#)
}

@Test func tomlReplacesAnotherCopysTable() throws {
  let other = "a = 1\n\n[mcp_servers.turnscope]\ncommand = \"/Volumes/Turnscope/Turnscope.app/Contents/MacOS/Turnscope\"\nargs = [\"mcp\"]\nenv = { X = \"1\" }\n\n[z]\nb = 2\n"
  let on = try entry.put(into: TOMLText(Array(other.utf8)))
  #expect(String(decoding: on, as: UTF8.self) == "a = 1\n\n[mcp_servers.turnscope]\ncommand = \"/Applications/Turn \\\"scope\\\".app/Contents/MacOS/Turnscope\"\nargs = [\"mcp\"]\n\n[z]\nb = 2\n")
  let off = try #require(try entry.remove(from: TOMLText(on)))
  #expect(String(decoding: off, as: UTF8.self) == "a = 1\n\n[z]\nb = 2\n")
}

@Test(arguments: [
  "[mcp_servers.\"turnscope\"]\ncommand = \"x\"\n",
  "[ mcp_servers.turnscope ]\ncommand = \"x\"\n",
  "  [mcp_servers.turnscope]\ncommand = \"x\"\n",
  "[mcp_servers . 'turnscope']\n",
  "[mcp_servers.Turnscope]\ncommand = \"x\"\n",
  "[mcp_servers]\nturnscope = { command = \"x\" }\n",
  "[mcp_servers]\nturnscope.command = \"x\"\n",
  "mcp_servers.turnscope.command = \"x\"\n",
  "mcp_servers = { turnscope = { command = \"x\" } }\n",
  "[mcp_servers.turnscope.env]\nX = \"1\"\n",
  "[mcp_servers.turnscope]\ncommand = \"x\"\n\n[mcp_servers.turnscope]\nargs = []\n",
])
func tomlRefusesAnotherDefinitionOfTheServer(_ original: String) throws {
  let text = try TOMLText(Array(original.utf8))
  #expect(throws: TOMLEntry.Refusal.mentioned) { try entry.put(into: text) }
  #expect(throws: TOMLEntry.Refusal.mentioned) { try entry.remove(from: text) }
}

@Test(arguments: ["mcp_servers = { other = { command = \"x\" } }\n", "[[mcp_servers]]\nname = \"x\"\n"])
func tomlRefusesAnMCPServersItCantExtend(_ original: String) throws {
  #expect(throws: TOMLEntry.Refusal.unsafe) { try entry.put(into: TOMLText(Array(original.utf8))) }
}

@Test(arguments: ["a = ", "[a", "a = \"open", "a = [1, 2", "x = \"\"\"never closed", "a = 1 b = 2", "= 1"])
func tomlReadsOnlyWellFormedFiles(_ original: String) {
  #expect(throws: TOMLText.Invalid.self) { try TOMLText(Array(original.utf8)) }
}
