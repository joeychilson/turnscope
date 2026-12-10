import Foundation
import Testing
@testable import Turnscope

/// The limits tool as an MCP client sees it: JSON-RPC 2.0 over stdio, one message per line.
@Suite struct MCPTests {
  static let text = "Your account in Claude Code\n  Claude Max"

  func reply(_ line: String) async -> JSONObject? {
    guard let data = await MCP.reply(to: Data(line.utf8), limits: { Self.text }) else { return nil }
    return JSON.object(data)
  }

  @Test(arguments: ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"])
  func initializeEchoesASupportedVersion(_ version: String) async throws {
    let message = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"\#(version)","#
      + #""capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#
    let result = try #require(await reply(message)?.object("result"))
    #expect(result.string("protocolVersion") == version)
    #expect(result.object("capabilities")?.object("tools") != nil)
    #expect(result.object("serverInfo")?.string("name") == "turnscope")
    #expect(result.string("instructions")?.isEmpty == false)
  }

  @Test func initializeOffersTheNewestForAnUnknownVersion() async {
    let message = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2099-01-01"}}"#
    #expect(await reply(message)?.object("result")?.string("protocolVersion") == "2025-11-25")
  }

  @Test func listsOneReadOnlyToolWithNoArguments() async throws {
    let result = try #require(await reply(#"{"jsonrpc":"2.0","id":"a","method":"tools/list"}"#)?.object("result"))
    let tools = result.objects("tools")
    #expect(tools.count == 1)
    let tool = try #require(tools.first)
    #expect(tool.string("name") == "limits")
    #expect(tool.object("inputSchema")?.string("type") == "object")
    #expect(tool.object("inputSchema")?.object("properties")?.isEmpty == true)
    #expect(tool.object("annotations")?.bool("readOnlyHint") == true)
  }

  @Test func callReturnsTheLimitsText() async throws {
    let message = #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"limits","arguments":{}}}"#
    let response = try #require(await reply(message))
    #expect(response.number("id") == 7)
    let result = try #require(response.object("result"))
    #expect(result.objects("content").first?.string("text") == Self.text)
    #expect(result.bool("isError") == false)
  }

  @Test(arguments: [
    (#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"other"}}"#, -32602),
    (#"{"jsonrpc":"2.0","id":3,"method":"resources/list"}"#, -32601),
    (#"{"jsonrpc":"2.0","id":4,"method":"initialize""#, -32700),
    ("not json at all", -32700),
    (#"{"id":5,"method":"ping"}"#, -32600),
    (#"[1,2]"#, -32600),
  ])
  func errors(_ message: String, _ code: Int) async {
    let error = await reply(message)?.object("error")
    #expect(error?.number("code") == Double(code))
  }

  @Test func parseErrorsHaveANullID() async {
    let response = await reply("{")
    #expect(response?.keys.contains("id") == true)
    #expect(response?["id"] is NSNull)
  }

  @Test func notificationsGetNoReply() async {
    #expect(await reply(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#) == nil)
    #expect(await reply(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#) == nil)
  }

  @Test func pingReplies() async {
    #expect(await reply(#"{"jsonrpc":"2.0","id":9,"method":"ping"}"#)?.object("result")?.isEmpty == true)
  }

  /// Messages end only at `\n`: line and paragraph separators and NEL inside a string, and a lone `\r`, are part of
  /// the message. (JSON only allows a raw `\r` between tokens; inside a string it arrives escaped.)
  @Test func framingSplitsOnlyAtNewline() async {
    let tricky = "\u{2028}a\u{0085}b\u{2029}c"
    let first = "{\"jsonrpc\":\"2.0\",\r\"id\":1,\"method\":\"ping\",\"params\":{\"note\":\"\(tricky)\"}}"
    let second = #"{"jsonrpc":"2.0","id":2,"method":"ping"}"#
    var buffer = Data((first + "\n\n" + second + "\r\n" + #"{"jsonrpc":"2.0","#).utf8)
    let messages = MCP.messages(&buffer)
    #expect(messages.count == 2)
    #expect(messages.first.flatMap { JSON.object($0)?.object("params")?.string("note") } == tricky)
    #expect(String(decoding: buffer, as: UTF8.self) == #"{"jsonrpc":"2.0","#)
    #expect(await MCP.reply(to: messages[0], limits: { "" }).flatMap { JSON.object($0)?.number("id") } == 1)
    #expect(await MCP.reply(to: messages[1], limits: { "" }).flatMap { JSON.object($0)?.number("id") } == 2)
  }

  @Test func footerNamesThisCopy() {
    #expect(Command.shellQuoted("/usr/local/bin/turnscope") == "/usr/local/bin/turnscope")
    #expect(Command.shellQuoted("/Users/a b/it's/turnscope") == #"'/Users/a b/it'\''s/turnscope'"#)
    #expect(Command.jsonCommand(path: "/nonexistent") == Command.shellQuoted(Env.executable.path) + " --json")
  }
}
