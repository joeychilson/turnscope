import Testing

@testable import Turnscope

private let command = "/Applications/Turn \"scope\".app/Contents/MacOS/Turnscope"
private func config(_ text: String) throws -> TOMLConfig { try TOMLConfig(Array(text.utf8)) }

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
  #expect(try config(original).entry == nil)
  let on = try config(original).put(command: command)
  let onText = try TOMLConfig(on)
  #expect(onText.entry?.command == command && onText.entry?.args == ["mcp"])
  #expect(try onText.put(command: command) == on)
  let off = try #require(onText.remove())
  #expect(String(decoding: off, as: UTF8.self) == original)
}

@Test func tomlWritesTheTableAfterABlankLine() throws {
  let on = try config("model = \"o3\"\n").put(command: command)
  #expect(String(decoding: on, as: UTF8.self) == #"""
    model = "o3"

    [mcp_servers.turnscope]
    command = "/Applications/Turn \"scope\".app/Contents/MacOS/Turnscope"
    args = ["mcp"]

    """#)
}

@Test func tomlReplacesAnotherCopysTable() throws {
  let other = "a = 1\n\n[mcp_servers.turnscope]\ncommand = \"/Volumes/Turnscope/Turnscope.app/Contents/MacOS/Turnscope\"\nargs = [\"mcp\"]\nenv = { X = \"1\" }\n\n[z]\nb = 2\n"
  let on = try config(other).put(command: command)
  #expect(String(decoding: on, as: UTF8.self) == "a = 1\n\n[mcp_servers.turnscope]\ncommand = \"/Applications/Turn \\\"scope\\\".app/Contents/MacOS/Turnscope\"\nargs = [\"mcp\"]\n\n[z]\nb = 2\n")
  let off = try #require(TOMLConfig(on).remove())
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
  #expect(throws: Refusal.mentioned) { try config(original) }
}

@Test(arguments: ["mcp_servers = { other = { command = \"x\" } }\n", "[[mcp_servers]]\nname = \"x\"\n"])
func tomlRefusesAnMCPServersItCantExtend(_ original: String) throws {
  #expect(throws: Refusal.unsafe("config.toml")) { try config(original).put(command: command) }
}

/// Quotes that open nothing, and a table Codex or a person has since added to or laid out again.
@Test(arguments: [
  ("# prompts use \"\"\" quotes\n", ""), ("x = \"\"\"\nsay \\\"\"\"hi\\\"\"\"\n[mcp_servers.turnscope]\n\"\"\"\"\n", ""),
  ("x = '''Python's \"\"\"\n''' # it's\n", ""), ("x = [\n  [1, 2], # ]\n  [\"]\"],\n]\n", ""),
  ("a = 1\n", "\"enabled\" = true\nenv.LANG = \"C\"\ntools = [\n  [\"limits\"],\n]\n"),
])
func tomlTakesOutATableWhateverIsAroundIt(_ before: String, _ added: String) throws {
  let on = String(decoding: try config(before).put(command: command), as: UTF8.self) + added
  for text in [on, on.replacingOccurrences(of: "[\"mcp\"]", with: "[\n  \"mcp\",\n]")] {
    #expect(try config(text).entry?.command == command && config(text).entry?.args == ["mcp"])
    #expect(try config(text).remove() == Array(before.utf8))
  }
}

/// What it can't be sure of is left alone.
@Test(arguments: ["x = \"\"\"never closed", "x = [\n  1,\n"])
func tomlLeavesWhatItCantReadAlone(_ original: String) {
  #expect(throws: Refusal.self) { try config(original) }
}
