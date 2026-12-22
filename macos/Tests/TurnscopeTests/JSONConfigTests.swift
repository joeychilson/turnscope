import Foundation
import Testing

@testable import Turnscope

/// Randomized JSON and JSONC configs, written the many ways people and agents write them.
struct DocumentGenerator {
  var rng: SplitMix
  let nl: String
  let unit: String
  let colon: String
  let comments: Bool
  let trailingCommas: Bool

  init(seed: UInt64) {
    var rng = SplitMix(seed: seed)
    nl = rng.pick(["\n", "\n", "\r\n"])
    unit = rng.pick(["  ", "  ", "    ", "\t"])
    colon = rng.pick([": ", ": ", ":", " : "])
    comments = rng.chance(0.5)
    trailingCommas = comments && rng.chance(0.5)
    self.rng = rng
  }

  mutating func scalar() -> String {
    rng.pick([
      "0", "-12.5e3", "1E+2", "true", "false", "null", "\"text\"", "\"esc \\\" \\\\ \\/ \\u00e9 \\ud83d\\ude00 \\n\"",
      "\"ünï ✓\"", "\"/Users/someone/turnscope\"", "\"\"",
    ])
  }

  mutating func value(indent: String, depth: Int) -> String {
    switch depth > 2 ? 0 : rng.below(6) {
    case 0, 1, 2: return scalar()
    case 3:
      let items = (0..<rng.below(3)).map { _ in value(indent: indent + unit, depth: depth + 1) }
      return "[" + items.joined(separator: ", ") + "]"
    default:
      let members = (0..<rng.below(3)).map { ("k\(depth)_\($0)", value(indent: indent + unit, depth: depth + 1)) }
      return object(members, indent: indent)
    }
  }

  mutating func object(_ members: [(String, String)], indent: String) -> String {
    let inner = indent + unit
    if members.isEmpty {
      var shapes = ["{}", "{}", "{ }", "{" + nl + indent + "}", "{" + nl + "}", "{" + nl + nl + indent + "}"]
      if comments { shapes += ["{ /* none */ }", "{ // none" + nl + indent + "}", "{" + nl + inner + "// none" + nl + indent + "}"] }
      return rng.pick(shapes)
    }
    let trailing = trailingCommas && rng.chance(0.6)
    if rng.chance(0.15) {
      let sep = rng.pick([", ", ","])
      var text = "{" + members.map { "\"\($0.0)\"" + colon + $0.1 }.joined(separator: sep)
      if trailing { text += "," }
      if comments, rng.chance(0.3) { text += " /* inline */" }
      return text + "}"
    }
    var text = "{"
    if comments, rng.chance(0.2) { text += rng.pick([" // opening", " /* opening */"]) }
    for (i, (key, value)) in members.enumerated() {
      text += nl
      if rng.chance(0.1) { text += nl }
      if comments, rng.chance(0.2) { text += inner + rng.pick(["// about \(key)", "/* about */"]) + nl }
      text += inner + "\"\(key)\"" + colon + value
      if i < members.count - 1 || trailing { text += "," }
      if comments, rng.chance(0.2) { text += rng.pick([" // after", " /* after */", "  // spaced"]) }
      if rng.chance(0.1) { text += "  " }
    }
    if comments, rng.chance(0.15) { text += nl + inner + "// closing" }
    return text + nl + indent + "}"
  }

  /// The object at the head of `sections`, holding the rest of them (each maybe missing) and other servers.
  mutating func container(_ sections: ArraySlice<String>, indent: String, depth: Int) -> String {
    var members: [(String, String)] = (0..<rng.below(3)).map { i in
      ("other\(depth)_\(i)", rng.chance(0.5) ? value(indent: indent + unit, depth: 1) : #"{"command": "x", "args": ["y"]}"#)
    }
    if let first = sections.first {
      if rng.chance(0.8) {
        members.insert((first, container(sections.dropFirst(), indent: indent + unit, depth: depth + 1)), at: rng.below(members.count + 1))
      }
    } else if rng.chance(0.25) {
      let other = object(
        [("command", "\"/Volumes/Turnscope/Turnscope.app/Contents/MacOS/Turnscope\""), ("args", "[\"mcp\"]")],
        indent: indent + unit)
      members.insert(("turnscope", other), at: rng.below(members.count + 1))
    }
    return object(members, indent: indent)
  }

  mutating func document(_ path: [String]) -> String {
    if rng.chance(0.04) { return rng.pick(["", nl, "  " + nl + nl, "\u{FEFF}" + nl]) }
    var text = rng.chance(0.1) ? "\u{FEFF}" : ""
    text += container(path.dropLast()[...], indent: "", depth: 0)
    if rng.chance(0.7) { text += nl }
    if comments, rng.chance(0.1) { text += "// the end" + nl }
    return text
  }
}

struct SplitMix: RandomNumberGenerator {
  var state: UInt64
  init(seed: UInt64) { state = seed }
  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
  mutating func below(_ n: Int) -> Int { n == 0 ? 0 : Int(next() % UInt64(n)) }
  mutating func chance(_ p: Double) -> Bool { Double(next() % 10_000) < p * 10_000 }
  mutating func pick<T>(_ items: [T]) -> T { items[below(items.count)] }
}

/// The document as data, read by Foundation's own JSON5 parser: an independent judge of what a splice changed.
private func data(_ bytes: [UInt8]) -> NSMutableDictionary? {
  var body = Data(bytes)
  if body.starts(with: [0xEF, 0xBB, 0xBF]) { body = body.dropFirst(3) }
  if body.allSatisfy({ [0x20, 0x09, 0x0A, 0x0D].contains($0) }) { return [:] }
  return try? JSONSerialization.jsonObject(with: body, options: [.json5Allowed, .mutableContainers]) as? NSMutableDictionary
}

/// Takes the entry out of `doc`, then each of the `made` sections that it leaves empty.
private func strip(_ doc: NSMutableDictionary, _ path: [String], made: Int) {
  var chain: [NSMutableDictionary] = [doc]
  for key in path.dropLast() {
    guard let next = chain.last?[key] as? NSMutableDictionary else { return }
    chain.append(next)
  }
  chain.last?.removeObject(forKey: path.last!)
  for level in 0..<min(made, path.count - 1) {
    let holder = chain[chain.count - 2 - level]
    let key = path[path.count - 2 - level]
    guard (holder[key] as? NSDictionary)?.count == 0 else { return }
    holder.removeObject(forKey: key)
  }
}

private func config(_ text: String) throws -> JSONConfig { try JSONConfig(Array(text.utf8), file: "x.json") }

private let shapes: [(path: [String], entry: JSONConfig.Entry)] = [
  (["mcpServers", "turnscope"], [("type", "stdio"), ("command", "/Applications/Turnscope.app/Contents/MacOS/Turnscope"), ("args", ["mcp"])]),
  (["mcp", "servers", "turnscope"], [("type", "local"), ("command", ["/Apps/Türn \"scope\".app/Turnscope", "mcp"])]),
  (["mcp", "turnscope"], [("type", "local"), ("command", ["/x/Turnscope", "mcp"])]),
]

@Test func spliceRoundTripsRandomDocuments() throws {
  for seed in UInt64(1)...1500 {
    let (path, entry) = shapes[Int(seed) % shapes.count]
    var gen = DocumentGenerator(seed: seed)
    let original = Array(gen.document(path).utf8)
    let text = try #require(try? JSONConfig(original, file: ""), "seed \(seed): generated an unreadable document")
    let before = try #require(data(original), "seed \(seed): Foundation can't read the generated document")
    let had = text.value(at: path) != nil

    let (on, made) = try #require(try? text.put(entry, at: path), "seed \(seed): refused to add")
    let onText = try #require(try? JSONConfig(on, file: ""), "seed \(seed): added text doesn't parse")
    let after = try #require(data(on), "seed \(seed): Foundation can't read the result")
    #expect(onText.value(at: path) != nil, "seed \(seed)")
    strip(after, path, made: made)
    strip(before, path, made: 0)
    #expect(after == before, "seed \(seed): more than the entry changed")

    let off = try #require(try? onText.remove(path, made: made), "seed \(seed): refused to remove")
    if had {
      #expect(data(off) == before, "seed \(seed): removing another copy's entry changed more")
    } else {
      #expect(off == original, "seed \(seed): off didn't return the original bytes")
    }
  }
}

private let server: JSONConfig.Entry = [("command", "/t"), ("args", ["mcp"])]

@Test func spliceWritesInTheFilesOwnLayout() throws {
  func on(_ s: String) throws -> String {
    String(decoding: try config(s).put(server, at: ["mcpServers", "turnscope"]).bytes, as: UTF8.self)
  }
  #expect(try on("{\n  \"mcpServers\": {}\n}\n") == """
    {
      "mcpServers": {
        "turnscope": {
          "command": "/t",
          "args": ["mcp"]
        }
      }
    }

    """)
  #expect(try on("{\r\n\t\"a\": 1, // one\r\n}") == "{\r\n\t\"a\": 1, // one\r\n\t\"mcpServers\": {\r\n\t\t\"turnscope\": {\r\n\t\t\t\"command\": \"/t\",\r\n\t\t\t\"args\": [\"mcp\"]\r\n\t\t}\r\n\t},\r\n}")
  #expect(try on("{\"mcpServers\":{\"a\":{}}}") == #"{"mcpServers":{"a":{},"turnscope":{"command":"/t","args":["mcp"]}}}"#)
  #expect(try on("") == "{\n  \"mcpServers\": {\n    \"turnscope\": {\n      \"command\": \"/t\",\n      \"args\": [\"mcp\"]\n    }\n  }\n}")
}

@Test func spliceRefusesFilesNotShapedForAnEntry() throws {
  for doc in ["[]", "{\"mcpServers\": []}", "{\"mcpServers\": null}", "\"text\"", "{mcpServers: {}}"] {
    #expect(throws: Refusal.self) { try config(doc).put(server, at: ["mcpServers", "turnscope"]) }
  }
  for doc in ["{", "{\"a\": 1,,}", "{\"a\": 01}", "// only a comment", "{\"a\": \"\u{01}\"}", "{} {}", "{/* open"] {
    #expect(throws: Refusal.unreadable("x.json")) { try config(doc) }
  }
}

@Test func removeKeepsWhatOthersAddedToMadeSections() throws {
  let path = ["mcp", "servers", "turnscope"]
  let (on, made) = try config("{\n  \"theme\": \"dark\"\n}\n").put(server, at: path)
  #expect(made == 2)
  // Someone added a server beside Turnscope's in the section Turnscope made: the section stays.
  let edited = String(decoding: on, as: UTF8.self).replacingOccurrences(of: "\"servers\": {", with: "\"servers\": {\n      \"mine\": 1,")
  let off = try #require(try config(edited).remove(path, made: made))
  #expect(String(decoding: off, as: UTF8.self) == "{\n  \"theme\": \"dark\",\n  \"mcp\": {\n    \"servers\": {\n      \"mine\": 1\n    }\n  }\n}\n")
}

/// JavaScript writes half an emoji and NUL as escapes Foundation refuses, and a `//` can share the entry's line.
@Test(arguments: [
  #"{"history": ["cut \ud83d", "a\u0000b", "\\ud83d"], "mcpServers": {}}"#,
  "{ \"theme\": \"x\" // c\n}\n", "{ \"theme\": \"x\", // c\n}\n", "{\"mcpServers\": {\"a\": {} // c\n}}",
])
func spliceRoundTripsWhatFoundationOrACommentWouldSpoil(_ original: String) throws {
  let path = ["mcpServers", "turnscope"]
  let (on, made) = try config(original).put(server, at: path)
  let text = try JSONConfig(on, file: "x.json")
  #expect(text.value(at: path) != nil)
  #expect(try text.remove(path, made: made).map { String(decoding: $0, as: UTF8.self) } == original)
}

@Test func spliceKeepsTheLineBreakThatEndsAComment() throws {
  let text = try config("{ \"a\": 1,\n  // mine\n  \"turnscope\": {} }")
  #expect(try text.remove(["turnscope"], made: 0).map { String(decoding: $0, as: UTF8.self) } == "{ \"a\": 1\n  // mine\n   }")
}
