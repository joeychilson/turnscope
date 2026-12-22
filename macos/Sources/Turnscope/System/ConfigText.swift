import Foundation

/// Why Turnscope left a file or link as it was, in words that fit under a row in Settings.
nonisolated struct Refusal: Error, Equatable {
  let message: String

  static func unreadable(_ file: String) -> Refusal { Refusal(message: "Couldn't read \(file)") }
  static func unwritable(_ file: String) -> Refusal { Refusal(message: "Couldn't write \(file)") }
  /// The edit would change more than Turnscope's entry, or the file has no place for one.
  static func unsafe(_ file: String) -> Refusal { Refusal(message: "Couldn't safely change \(file)") }
  static func keptChanging(_ file: String) -> Refusal { Refusal(message: "\(file) kept changing — try again") }
  static let mentioned = Refusal(message: "config.toml already mentions Turnscope")
}

/// A string as JSON and TOML both read it.
nonisolated func quoted(_ text: String) -> String {
  let data = try? JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed, .withoutEscapingSlashes])
  return String(decoding: data ?? Data(), as: UTF8.self)
}

private nonisolated func isSpace(_ c: UInt8) -> Bool { c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D }

private nonisolated func lineBreak(of bytes: [UInt8]) -> String {
  bytes.firstIndex(of: 0x0A).map { $0 > 0 && bytes[$0 - 1] == 0x0D } == true ? "\r\n" : "\n"
}

/// An agent's JSON or JSONC config, with Turnscope's entry spliced in and out as text, so no other byte changes and
/// taking it out is the exact inverse of putting it in. Foundation reads the data and proves every edit on it; the
/// scanning here only finds where things are, in text Foundation has already accepted.
nonisolated struct JSONConfig {
  /// The entry's members, in order: each a string or a list of strings.
  typealias Entry = [(key: String, value: any Sendable)]

  private let bytes: [UInt8]
  private let file: String
  let data: JSONObject
  /// Where the text starts, after a byte order mark.
  private let start: Int
  private var isBlank: Bool { bytes[start...].allSatisfy(isSpace) }

  init(_ bytes: [UInt8], file: String) throws {
    self.bytes = bytes
    self.file = file
    start = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
    if bytes[start...].allSatisfy(isSpace) {
      data = [:]
    } else {
      guard let any = Self.read(bytes[start...]) else { throw Refusal.unreadable(file) }
      guard let object = any as? JSONObject else { throw Refusal.unsafe(file) }
      data = object
    }
  }

  /// Foundation refuses two escapes JavaScript writes: NUL, and half an emoji from text cut in the middle of one. It
  /// then reads a copy with those swapped out; the edit is still made to the file's own bytes.
  private static func read(_ bytes: ArraySlice<UInt8>) -> Any? {
    func json(_ bytes: some Sequence<UInt8>) -> Any? {
      try? JSONSerialization.jsonObject(with: Data(bytes), options: .json5Allowed)
    }
    if let any = json(bytes) { return any }
    var copy = Array(bytes)
    for i in copy.indices.dropLast(5) where copy[i] == UInt8(ascii: "\\") && copy[i + 1] == UInt8(ascii: "u") {
      guard let code = UInt16(String(decoding: copy[i + 2..<i + 6], as: UTF8.self), radix: 16) else { continue }
      if code == 0 || (0xD800...0xDFFF).contains(code) { copy.replaceSubrange(i + 2..<i + 6, with: "fffd".utf8) }
    }
    return json(copy)
  }

  func value(at path: [String]) -> Any? {
    path.dropLast().reduce(data as JSONObject?) { $0?.object($1) }?[path.last!]
  }

  // MARK: Putting it in

  /// The text with `entry` at `path`, replacing one already there, and how many levels that made: each missing
  /// section, then the document when the file was blank.
  func put(_ entry: Entry, at path: [String]) throws -> (bytes: [UInt8], made: Int) {
    let edits: [Edit]
    var made = 0
    if isBlank {
      let style = Style(lineBreak: lineBreak(of: bytes))
      edits = [Edit(start..<start, style.object([style.member(path[...], entry, "  ")], ""))]
      made = path.count
    } else {
      let levels = try levels(path)
      let style = style(levels), object = levels.last!, keys = path[(levels.count - 1)...]
      let pretty = isPretty(levels[...])
      if let old = object.next {
        let text = Style.entry(entry, style, pretty ? indent(at: old.key.lowerBound) : nil)
        edits = [Edit(old.value, text)]
      } else {
        edits = insertion(keys, entry, into: object, pretty: pretty, style)
        made = keys.count - 1
      }
    }
    let value = Dictionary(uniqueKeysWithValues: entry.map { ($0.key, $0.value) })
    return (try proven(edits, Self.setting(value, at: path[...], in: data)), made)
  }

  /// The entry goes last in its object, written the way its neighbours are.
  private func insertion(_ keys: ArraySlice<String>, _ entry: Entry, into object: Object, pretty: Bool, _ style: Style)
    -> [Edit]
  {
    let nl = style.lineBreak, outer = indent(at: object.open), close = object.close
    let spaceStart = bytes[..<close].lastIndex { !isSpace($0) }! + 1
    guard let last = object.members.last else {
      guard pretty else { return [Edit(object.open + 1, style.member(keys, entry, nil))] }
      let text = nl + outer + style.unit + style.member(keys, entry, outer + style.unit)
      let rest = String(decoding: bytes[spaceStart..<close], as: UTF8.self)
      if !rest.utf8.contains(0x0A) { return [Edit(close, text + nl + outer)] }
      // `{}` and an empty object over two lines would come out as the same text; a blank line tells them apart.
      return [Edit(spaceStart, rest == nl + outer ? nl + text : text)]
    }
    let inner = pretty ? indent(at: last.key.lowerBound) : nil
    let text = (inner.map { nl + $0 } ?? style.space) + style.member(keys, entry, inner)
    // On one line it goes before any comment there, which could be a `//`.
    if let comma = last.comma { return [Edit(pretty ? spaceStart : comma + 1, text + ",")] }
    return [Edit(last.value.upperBound, ","), Edit(pretty ? spaceStart : last.value.upperBound, text)]
  }

  // MARK: Taking it out

  /// The text without the entry, and without each section and the document that `made` says were made for it, as long
  /// as nothing else has moved into them since. Nil when there's no entry.
  func remove(_ path: [String], made: Int) throws -> [UInt8]? {
    guard !isBlank else { return nil }
    var levels = try levels(path)
    guard levels.count == path.count, var member = levels.last?.next else { return nil }
    var left = made
    while left > 0, let object = levels.last, holdsOnly(member, object) {
      left -= 1
      guard levels.count > 1 else {
        // Nothing but the document made for the entry: what's left is the blank file it was.
        let around = bytes[start..<object.open] + bytes[(object.close + 1)...]
        if around.allSatisfy(isSpace) { return splice([Edit(object.open..<object.close + 1, "")]) }
        break
      }
      levels.removeLast()
      member = levels.last!.next!
    }
    let object = levels.last!, index = object.members.firstIndex { $0.key == member.key }!
    // From the end of the line before it, or else from whatever comes before it on its own line.
    let spaceStart = bytes[..<member.key.lowerBound].lastIndex { !isSpace($0) }! + 1
    let space = spaceStart..<member.key.lowerBound
    var from = bytes[space].firstIndex { $0 == 0x0A } ?? spaceStart
    if from > spaceStart, bytes[from] == 0x0A, bytes[from - 1] == 0x0D { from -= 1 }
    let expected = Self.setting(nil, at: path[..<levels.count], in: data)
    /// Without the member from `from`, and without its comma, or else the one before it.
    func without(from: Int) throws -> [UInt8] {
      let cut = Edit(from..<member.value.upperBound, "")
      if let comma = member.comma { return try proven([cut, Edit(comma..<comma + 1, "")], expected) }
      guard index > 0 else { return try proven([cut], expected) }
      let comma = object.members[index - 1].comma!
      return try proven([Edit(comma..<comma + 1, ""), cut], expected)
    }
    // Alone on its own line, closing up again gives back `{}` (unless that puts the brace in a `//` comment).
    let tail = String(decoding: bytes[member.value.upperBound..<object.close], as: UTF8.self)
    if index == 0, member.comma == nil, bytes[space].count(where: { $0 == 0x0A }) == 1,
      tail == lineBreak(of: bytes) + indent(at: object.open),
      let closed = try? proven([Edit(from..<object.close, "")], expected)
    {
      return closed
    }
    // Under a `//` comment, the line break stays when something follows on the member's own line.
    return try (try? without(from: from)) ?? without(from: member.key.lowerBound)
  }

  /// Whether the member is all its object holds, with no comment a person may have written beside it.
  private func holdsOnly(_ member: Member, _ object: Object) -> Bool {
    object.members.count == 1 && bytes[object.open + 1..<member.key.lowerBound].allSatisfy(isSpace)
      && bytes[member.value.upperBound..<object.close].allSatisfy { isSpace($0) || $0 == UInt8(ascii: ",") }
  }

  // MARK: Proof

  private struct Edit {
    var range: Range<Int>
    var text: String
    init(_ range: Range<Int>, _ text: String) { (self.range, self.text) = (range, text) }
    init(_ at: Int, _ text: String) { self.init(at..<at, text) }
  }

  private func splice(_ edits: [Edit]) -> [UInt8] {
    var out = bytes
    for edit in edits.reversed() { out.replaceSubrange(edit.range, with: edit.text.utf8) }
    return out
  }

  /// The edited text, only if it reads as exactly the data it should.
  private func proven(_ edits: [Edit], _ expected: JSONObject) throws -> [UInt8] {
    let out = splice(edits)
    guard let new = try? JSONConfig(out, file: file), NSDictionary(dictionary: new.data).isEqual(to: expected) else {
      throw Refusal.unsafe(file)
    }
    return out
  }

  private static func setting(_ value: Any?, at path: ArraySlice<String>, in object: JSONObject) -> JSONObject {
    var object = object
    let key = path.first!
    object[key] = path.count == 1 ? value : setting(value, at: path.dropFirst(), in: object.object(key) ?? [:])
    return object
  }

  // MARK: Finding things in the text

  private struct Member {
    var key: Range<Int>
    var value: Range<Int>
    var comma: Int?
  }

  private struct Object {
    var open: Int
    var members: [Member] = []
    var close = 0
    /// The member on the way to the entry, or the entry itself.
    var next: Member?
  }

  /// The objects from the root down to the one holding the entry, or to the last that's there.
  private func levels(_ path: [String]) throws -> [Object] {
    var levels: [Object] = []
    var at = afterSpace(start)
    for key in path {
      guard bytes[at] == UInt8(ascii: "{") else { throw Refusal.unsafe(file) }
      var object = try object(at: at)
      object.next = object.members.last { bytes[$0.key].elementsEqual("\"\(key)\"".utf8) }
      levels.append(object)
      guard let next = object.next else { break }
      at = next.value.lowerBound
    }
    return levels
  }

  private func object(at open: Int) throws -> Object {
    var object = Object(open: open)
    var i = afterSpace(open + 1)
    while bytes[i] != UInt8(ascii: "}") {
      // Foundation takes unquoted keys too, which no agent does.
      guard bytes[i] == UInt8(ascii: "\"") else { throw Refusal.unsafe(file) }
      let key = i..<afterValue(i)
      let value = afterSpace(afterSpace(key.upperBound) + 1)
      var member = Member(key: key, value: value..<afterValue(value))
      i = afterSpace(member.value.upperBound)
      if bytes[i] == UInt8(ascii: ",") {
        member.comma = i
        i = afterSpace(i + 1)
      }
      object.members.append(member)
    }
    object.close = i
    return object
  }

  /// Past whitespace and comments.
  private func afterSpace(_ start: Int) -> Int {
    var i = start
    while i < bytes.count {
      if isSpace(bytes[i]) {
        i += 1
      } else if bytes[i...].starts(with: "//".utf8) {
        while i < bytes.count, bytes[i] != 0x0A, bytes[i] != 0x0D { i += 1 }
      } else if bytes[i...].starts(with: "/*".utf8) {
        i += 2
        while !bytes[i...].starts(with: "*/".utf8) { i += 1 }
        i += 2
      } else {
        break
      }
    }
    return i
  }

  private func afterValue(_ start: Int) -> Int {
    var i = start, depth = 0
    repeat {
      let c = bytes[i]
      switch c {
      case UInt8(ascii: "\""), UInt8(ascii: "'"):
        i += 1
        while bytes[i] != c { i += bytes[i] == UInt8(ascii: "\\") ? 2 : 1 }
        i += 1
      case UInt8(ascii: "{"), UInt8(ascii: "["): (i, depth) = (i + 1, depth + 1)
      case UInt8(ascii: "}"), UInt8(ascii: "]"): (i, depth) = (i + 1, depth - 1)
      default:
        let next = afterSpace(i)
        if next > i { i = next } else {
          // A comma or colon, or a number or word up to what ends it.
          repeat { i += 1 } while !isSpace(bytes[i]) && !",:{}[]\"'/".utf8.contains(bytes[i])
        }
      }
    } while depth > 0
    return i
  }

  // MARK: The file's own style

  private struct Style {
    var lineBreak = "\n"
    var unit = "  "
    var colon = ": "
    /// After a comma between members on one line.
    var space: String { colon.hasSuffix(" ") ? " " : "" }

    /// `"key": {…}` down through the sections still missing to the entry; on one line without an `indent`.
    func member(_ keys: ArraySlice<String>, _ entry: Entry, _ indent: String?) -> String {
      let inner = indent.map { $0 + unit }
      let value = keys.count == 1
        ? Self.entry(entry, self, indent) : object([member(keys.dropFirst(), entry, inner)], indent)
      return quoted(keys.first!) + colon + value
    }

    static func entry(_ entry: Entry, _ style: Style, _ indent: String?) -> String {
      style.object(entry.map { key, value in
        let list = (value as? [String]).map { "[" + $0.map(quoted).joined(separator: "," + style.space) + "]" }
        return quoted(key) + style.colon + (list ?? quoted(value as? String ?? ""))
      }, indent)
    }

    func object(_ members: [String], _ indent: String?) -> String {
      guard let indent else { return "{" + members.joined(separator: "," + space) + "}" }
      return "{" + lineBreak + members.map { indent + unit + $0 }.joined(separator: "," + lineBreak) + lineBreak
        + indent + "}"
    }
  }

  private func style(_ levels: [Object]) -> Style {
    var style = Style(lineBreak: lineBreak(of: bytes))
    guard let first = levels[0].members.first else { return style }
    let colon = bytes[first.key.upperBound..<first.value.lowerBound]
    if colon.allSatisfy({ $0 == UInt8(ascii: ":") || $0 == 0x20 || $0 == 0x09 }) {
      style.colon = String(decoding: colon, as: UTF8.self)
    }
    let root = indent(at: first.key.lowerBound)
    if levels.contains(where: { $0.members.first.map { indent(at: $0.key.lowerBound).hasPrefix("\t") } ?? false }) {
      style.unit = "\t"
    } else if isPretty(levels[..<1]), !root.isEmpty {
      style.unit = root
    }
    return style
  }

  /// Whether the last object has its members on lines of their own; an empty one follows the object around it.
  private func isPretty(_ levels: ArraySlice<Object>) -> Bool {
    guard let object = levels.last else { return true }
    guard let first = object.members.first else { return isPretty(levels.dropLast()) }
    return bytes[object.open..<first.key.lowerBound].contains(0x0A)
  }

  /// The whitespace its line starts with.
  private func indent(at i: Int) -> String {
    let line = bytes[..<i].lastIndex(of: 0x0A).map { $0 + 1 } ?? start
    return String(decoding: bytes[line...].prefix { $0 == 0x20 || $0 == 0x09 }, as: UTF8.self)
  }
}

/// Codex's config.toml, with Turnscope's `[mcp_servers.turnscope]` table added at the end and taken out again as whole
/// lines. Read a statement at a time (a header, or a pair and every line its value runs over), which is enough to find
/// the table and any other definition of the same server.
nonisolated struct TOMLConfig {
  private static let header = "[mcp_servers.turnscope]"

  private let bytes: [UInt8]
  /// From the table's header to the end of its last pair.
  private var table: Range<Int>?
  private var pairs: JSONObject = [:]
  /// False when `mcp_servers` is a value or a list, which a table can't be added to.
  private var takesTables = true

  var entry: (command: String?, args: [String]?)? {
    table.map { _ in (pairs["command"] as? String, pairs["args"] as? [String]) }
  }

  /// Refuses a file that defines the server any other way: a second definition would break Codex's config, and a
  /// person's own one isn't Turnscope's to replace.
  init(_ bytes: [UInt8]) throws {
    self.bytes = bytes
    var section = "", inTable = false
    var open = Open(), start = 0
    for line in bytes.split(separator: 0x0A, omittingEmptySubsequences: false) {
      if !open.isOpen { start = line.startIndex }
      open.read(line)
      if open.isOpen { continue }
      let end = line.last == 0x0D ? line.endIndex - 1 : line.endIndex
      let text = String(decoding: bytes[start..<end], as: UTF8.self)
      // Keys may be quoted and spaced any way: compared without either.
      let bare = text.filter { !" \t\"'".contains($0) }.lowercased()
      if bare.isEmpty || bare.hasPrefix("#") { continue }
      if bare.hasPrefix("[") {
        inTable = text.hasPrefix(Self.header) && (bare == Self.header || bare.hasPrefix(Self.header + "#"))
        if inTable, table == nil {
          table = start..<end
          continue
        }
        section = bare.drop { $0 == "[" }.prefix { $0 != "]" } + "."
        if section.hasPrefix("mcp_servers.turnscope.") { throw Refusal.mentioned }
        if bare.hasPrefix("[[mcp_servers]]") { takesTables = false }
      } else if inTable {
        table = table!.lowerBound..<end
        if let pair = text.wholeMatch(of: /\s*"?([\w-]+)"?\s*=\s*("(?:[^"\\]|\\.)*"|'[^']*'|\[[^#]*\])\s*(?:#.*)?/) {
          pairs[String(pair.1)] = try? JSONSerialization.jsonObject(
            with: Data(pair.2.utf8), options: [.json5Allowed, .fragmentsAllowed])
        }
      } else {
        let full = section + bare
        if full.contains(/^mcp_servers(\.turnscope[.=]|=[\s\S]*[{,]turnscope[.=])/) { throw Refusal.mentioned }
        if full.hasPrefix("mcp_servers=") { takesTables = false }
      }
    }
    guard !open.isOpen else { throw Refusal.unreadable("config.toml") }
  }

  /// What the lines read so far leave open: brackets, or a multi-line string.
  private struct Open {
    private var depth = 0
    private var quotes: [UInt8]?
    var isOpen: Bool { depth > 0 || quotes != nil }

    mutating func read(_ line: ArraySlice<UInt8>) {
      var rest = line
      while let c = rest.first {
        if let quotes {
          if c == UInt8(ascii: "\\"), quotes[0] == UInt8(ascii: "\"") {
            rest = rest.dropFirst(2)
          } else if rest.starts(with: quotes) {
            // A multi-line string can end in quotes of its own.
            rest = quotes.count == 3 ? rest.drop { $0 == c } : rest.dropFirst()
            self.quotes = nil
          } else {
            rest = rest.dropFirst()
          }
          continue
        }
        switch c {
        case UInt8(ascii: "#"): return
        case UInt8(ascii: "\""), UInt8(ascii: "'"):
          let three = [c, c, c]
          quotes = rest.starts(with: three) ? three : [c]
          rest = rest.dropFirst(quotes!.count)
          continue
        case UInt8(ascii: "["), UInt8(ascii: "{"): depth += 1
        case UInt8(ascii: "]"), UInt8(ascii: "}"): depth = max(depth - 1, 0)
        default: break
        }
        rest = rest.dropFirst()
      }
      // A string in single quotes ends with its line, even one left unclosed.
      if quotes?.count == 1 { quotes = nil }
    }
  }

  /// The text with the table at its end, or in place of another copy's.
  func put(command: String) throws -> [UInt8] {
    let nl = lineBreak(of: bytes)
    let block = [Self.header, "command = \(quoted(command))", "args = [\"mcp\"]"].joined(separator: nl)
    var out = bytes
    if let table {
      out.replaceSubrange(table, with: block.utf8)
      return out
    }
    guard takesTables else { throw Refusal.unsafe("config.toml") }
    // A file that doesn't end its last line keeps not ending it, so taking the table out finds it as it was.
    let text = bytes.isEmpty ? block + nl : bytes.last == 0x0A ? nl + block + nl : nl + nl + block
    return out + text.utf8
  }

  /// The text without the table and the blank line put before it. Nil when there's no table.
  func remove() -> [UInt8]? {
    guard var cut = table else { return nil }
    let after = bytes[cut.upperBound...]
    let ending = after.starts(with: [0x0D, 0x0A]) ? 2 : after.first == 0x0A ? 1 : 0
    let lineBefore = cut.lowerBound - lineBreakEnding(at: cut.lowerBound)
    var from = lineBefore == 0 || lineBreakEnding(at: lineBefore) > 0 ? lineBefore : cut.lowerBound
    if ending == 0 { from -= lineBreakEnding(at: from) }
    cut = from..<cut.upperBound + ending
    return Array(bytes[..<cut.lowerBound] + bytes[cut.upperBound...])
  }

  private func lineBreakEnding(at i: Int) -> Int {
    guard i > 0, bytes[i - 1] == 0x0A else { return 0 }
    return i > 1 && bytes[i - 2] == 0x0D ? 2 : 1
  }
}
