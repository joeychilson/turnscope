/// A TOML document read as its statements: table headers and key/value pairs, each with its full key path and where
/// its bytes are. That's enough to find, add and remove one table exactly and to compare two documents as data,
/// without a full TOML parser: values stay raw text, which a splice never touches.
nonisolated struct TOMLText {
  struct Invalid: Error {}

  enum Kind { case table, arrayTable, pair }

  struct Statement {
    var kind: Kind
    /// The full key path: the table's, plus the key for a pair.
    var path: [String]
    var start: Int
    /// Just past the header's closing bracket, or the value.
    var end: Int
    /// The end of its line, trailing comment included, before the line break.
    var lineEnd: Int
    var value: Range<Int>
    /// Every key path it defines: its own, and for an inline table each key inside.
    var defines: [[String]]
  }

  let bytes: [UInt8]
  let statements: [Statement]

  init(_ bytes: [UInt8]) throws(Invalid) {
    self.bytes = bytes
    var scanner = Scanner(b: bytes)
    statements = try scanner.document()
  }

  func string(_ s: Statement) -> String? {
    var scanner = Scanner(b: bytes, i: s.value.lowerBound)
    guard let value = try? scanner.oneLineString(), scanner.i == s.value.upperBound else { return nil }
    return value
  }

  func strings(_ s: Statement) -> [String]? {
    var scanner = Scanner(b: bytes, i: s.value.lowerBound)
    guard let value = try? scanner.stringArray(), scanner.i == s.value.upperBound else { return nil }
    return value
  }

  /// Whether two documents hold the same statements, each leaving out a run of them (Turnscope's table). Every kept
  /// statement must keep its exact text: stricter than data, and what a splice that re-encodes nothing owes.
  static func sameData(_ a: TOMLText, skipping sa: Range<Int>, _ b: TOMLText, skipping sb: Range<Int>) -> Bool {
    let x = a.statements.indices.filter { !sa.contains($0) }.map { a.statements[$0] }
    let y = b.statements.indices.filter { !sb.contains($0) }.map { b.statements[$0] }
    return x.count == y.count
      && zip(x, y).allSatisfy { p, q in
        p.kind == q.kind && p.path == q.path && a.bytes[p.start..<p.end].elementsEqual(b.bytes[q.start..<q.end])
      }
  }

  private struct Scanner {
    let b: [UInt8]
    var i = 0
    var depth = 0

    mutating func document() throws(Invalid) -> [Statement] {
      var out: [Statement] = []
      var table: [String] = []
      while true {
        skipBlank()
        guard i < b.count else { return out }
        switch b[i] {
        case 0x0A: i += 1
        case 0x0D:
          guard i + 1 < b.count, b[i + 1] == 0x0A else { throw Invalid() }
          i += 2
        case UInt8(ascii: "#"): skipComment()
        case UInt8(ascii: "["):
          let start = i
          let array = i + 1 < b.count && b[i + 1] == UInt8(ascii: "[")
          i += array ? 2 : 1
          let path = try key()
          try expect("]")
          if array { try expect("]") }
          table = path
          let end = i
          let lineEnd = try endOfLine()
          out.append(
            Statement(kind: array ? .arrayTable : .table, path: path, start: start, end: end, lineEnd: lineEnd,
                      value: end..<end, defines: [path]))
        default:
          let start = i
          let path = table + (try key())
          try expect("=")
          skipBlank()
          let valueStart = i
          let inner = try value()
          let end = i
          let lineEnd = try endOfLine()
          out.append(
            Statement(kind: .pair, path: path, start: start, end: end, lineEnd: lineEnd, value: valueStart..<end,
                      defines: [path] + inner.map { path + $0 }))
        }
      }
    }

    /// A dotted key: bare, "basic" or 'literal' parts.
    mutating func key() throws(Invalid) -> [String] {
      var parts: [String] = []
      while true {
        skipBlank()
        guard i < b.count else { throw Invalid() }
        switch b[i] {
        case UInt8(ascii: "\""), UInt8(ascii: "'"): parts.append(try oneLineString())
        default:
          let start = i
          while i < b.count, isBare(b[i]) { i += 1 }
          guard i > start else { throw Invalid() }
          parts.append(String(decoding: b[start..<i], as: UTF8.self))
        }
        skipBlank()
        guard i < b.count, b[i] == UInt8(ascii: ".") else { return parts }
        i += 1
      }
    }

    /// Steps over one value, and returns the key paths an inline table defines inside it.
    mutating func value() throws(Invalid) -> [[String]] {
      guard i < b.count else { throw Invalid() }
      depth += 1
      defer { depth -= 1 }
      guard depth < 100 else { throw Invalid() }
      switch b[i] {
      case UInt8(ascii: "\""), UInt8(ascii: "'"):
        try anyString()
        return []
      case UInt8(ascii: "["):
        i += 1
        while true {
          try skipSpace()
          if b[i] == UInt8(ascii: "]") { break }
          _ = try value()
          try skipSpace()
          if b[i] == UInt8(ascii: ",") { i += 1 } else if b[i] != UInt8(ascii: "]") { throw Invalid() }
        }
        i += 1
        return []
      case UInt8(ascii: "{"):
        i += 1
        var defined: [[String]] = []
        while true {
          try skipSpace()
          if b[i] == UInt8(ascii: "}") { break }
          let k = try key()
          try expect("=")
          skipBlank()
          defined += [k] + (try value()).map { k + $0 }
          try skipSpace()
          if b[i] == UInt8(ascii: ",") { i += 1 } else if b[i] != UInt8(ascii: "}") { throw Invalid() }
        }
        i += 1
        return defined
      default:
        // Numbers, booleans, dates and times.
        let start = i
        func word() {
          while i < b.count, ![0x20, 0x09, 0x0A, 0x0D, UInt8(ascii: "#"), UInt8(ascii: ","), UInt8(ascii: "]"),
            UInt8(ascii: "}")].contains(b[i])
          {
            i += 1
          }
        }
        word()
        guard i > start else { throw Invalid() }
        // The one space a value may hold sits between a date (`1979-05-27`) and its time.
        if i - start == 10, b[start + 4] == UInt8(ascii: "-"), i + 1 < b.count, b[i] == 0x20,
          (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(b[i + 1])
        {
          i += 1
          word()
        }
        return []
      }
    }

    mutating func anyString() throws(Invalid) {
      for quote in [UInt8(ascii: "\""), UInt8(ascii: "'")] where b[i...].starts(with: [quote, quote, quote]) {
        i += 3
        while i < b.count {
          if quote == UInt8(ascii: "\""), b[i] == UInt8(ascii: "\\") {
            i += 2
          } else if b[i...].starts(with: [quote, quote, quote]) {
            i += 3
            // Up to two quotes may sit against the closing three, and belong to the string.
            for _ in 0..<2 where i < b.count && b[i] == quote { i += 1 }
            return
          } else {
            i += 1
          }
        }
        throw Invalid()
      }
      _ = try oneLineString()
    }

    /// A "basic" string with its escapes decoded, or a 'literal' one as written.
    mutating func oneLineString() throws(Invalid) -> String {
      guard i < b.count else { throw Invalid() }
      let quote = b[i]
      guard quote == UInt8(ascii: "\"") || quote == UInt8(ascii: "'") else { throw Invalid() }
      i += 1
      var out: [UInt8] = []
      while i < b.count {
        let c = b[i]
        i += 1
        switch c {
        case quote: return String(decoding: out, as: UTF8.self)
        case 0x0A, 0x0D: throw Invalid()
        case UInt8(ascii: "\\") where quote == UInt8(ascii: "\""):
          guard i < b.count else { throw Invalid() }
          let e = b[i]
          i += 1
          switch e {
          case UInt8(ascii: "b"): out.append(0x08)
          case UInt8(ascii: "t"): out.append(0x09)
          case UInt8(ascii: "n"): out.append(0x0A)
          case UInt8(ascii: "f"): out.append(0x0C)
          case UInt8(ascii: "r"): out.append(0x0D)
          case UInt8(ascii: "e"): out.append(0x1B)
          case UInt8(ascii: "\""), UInt8(ascii: "\\"): out.append(e)
          case UInt8(ascii: "x"), UInt8(ascii: "u"), UInt8(ascii: "U"):
            let digits = e == UInt8(ascii: "x") ? 2 : e == UInt8(ascii: "u") ? 4 : 8
            guard i + digits <= b.count else { throw Invalid() }
            var value: UInt32 = 0
            for d in b[i..<i + digits] {
              guard hexValue(d) < 16 else { throw Invalid() }
              value = value << 4 | UInt32(hexValue(d))
            }
            i += digits
            guard let scalar = Unicode.Scalar(value) else { throw Invalid() }
            out += Array(String(Character(scalar)).utf8)
          default: throw Invalid()
          }
        default: out.append(c)
        }
      }
      throw Invalid()
    }

    mutating func stringArray() throws(Invalid) -> [String] {
      try expect("[")
      var out: [String] = []
      while true {
        try skipSpace()
        if b[i] == UInt8(ascii: "]") { break }
        out.append(try oneLineString())
        try skipSpace()
        if b[i] == UInt8(ascii: ",") { i += 1 } else if b[i] != UInt8(ascii: "]") { throw Invalid() }
      }
      i += 1
      return out
    }

    /// Spaces, an optional comment, then the line's end. Returns where the line's content ends.
    mutating func endOfLine() throws(Invalid) -> Int {
      skipBlank()
      if i < b.count, b[i] == UInt8(ascii: "#") { skipComment() }
      guard i == b.count || b[i] == 0x0A || (b[i] == 0x0D && i + 1 < b.count && b[i + 1] == 0x0A) else {
        throw Invalid()
      }
      return i
    }

    mutating func expect(_ c: Unicode.Scalar) throws(Invalid) {
      skipBlank()
      guard i < b.count, b[i] == UInt8(ascii: c) else { throw Invalid() }
      i += 1
    }

    mutating func skipBlank() {
      while i < b.count, b[i] == 0x20 || b[i] == 0x09 { i += 1 }
    }

    mutating func skipComment() {
      while i < b.count, b[i] != 0x0A, b[i] != 0x0D { i += 1 }
    }

    /// Whitespace, line breaks and comments, inside an array or inline table; the document must go on after them.
    mutating func skipSpace() throws(Invalid) {
      while i < b.count {
        switch b[i] {
        case 0x20, 0x09, 0x0A, 0x0D: i += 1
        case UInt8(ascii: "#"): skipComment()
        default: return
        }
      }
      throw Invalid()
    }

    func isBare(_ c: UInt8) -> Bool {
      switch c {
      case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
        UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "_"), UInt8(ascii: "-"):
        true
      default: false
      }
    }
  }
}

/// Turnscope's `[mcp_servers.turnscope]` table in Codex's config.toml, appended at the end and taken out again as
/// whole lines. Removing it is the exact inverse of adding it, and every edit is proven on the data first.
nonisolated struct TOMLEntry {
  static let header = Array("[mcp_servers.turnscope]".utf8)
  static let path = ["mcp_servers", "turnscope"]

  let command: String

  enum Refusal: Error {
    /// The file defines the turnscope server some other way: another header spelling, a dotted key, an inline table.
    case mentioned
    /// The edit would change more than Turnscope's table, or the file can't take one (`mcp_servers` isn't a table).
    case unsafe
  }

  /// Turnscope's table: its header exactly as Turnscope writes it, at a line's start, and the pairs under it.
  struct Table {
    var statements: Range<Int>
    var start: Int
    var lineEnd: Int
    var command: String?
    var args: [String]?
  }

  /// The table, nil when there's none. Refuses a file that defines the server any other way, because a second
  /// definition would break Codex's config, and a person's own one isn't Turnscope's to replace.
  func find(in text: TOMLText) throws(Refusal) -> Table? {
    let all = text.statements
    let headers = all.indices.filter { i in
      all[i].kind == .table && all[i].path == Self.path && text.bytes[all[i].start..<all[i].end].elementsEqual(Self.header)
        && (all[i].start == 0 || text.bytes[all[i].start - 1] == 0x0A)
    }
    var table: Table?
    if let h = headers.first {
      let end = all[(h + 1)...].firstIndex { $0.kind != .pair } ?? all.count
      let pairs = all[(h + 1)..<end]
      table = Table(
        statements: h..<end, start: all[h].start, lineEnd: all[end - 1].lineEnd,
        command: pairs.last { $0.path == Self.path + ["command"] }.flatMap(text.string),
        args: pairs.last { $0.path == Self.path + ["args"] }.flatMap(text.strings))
    }
    let elsewhere = all.indices.filter { !(table?.statements.contains($0) ?? false) }
    let mentions = elsewhere.contains { i in
      all[i].defines.contains { $0.count >= 2 && $0[0] == "mcp_servers" && $0[1].lowercased() == "turnscope" }
    }
    guard headers.count <= 1, !mentions else { throw .mentioned }
    return table
  }

  /// `text` with Turnscope's table at its end, or in place of another copy's.
  func put(into text: TOMLText) throws(Refusal) -> [UInt8] {
    let b = text.bytes
    let crlf = b.firstIndex(of: 0x0A).map { $0 > 0 && b[$0 - 1] == 0x0D } ?? false
    let nl: [UInt8] = crlf ? [0x0D, 0x0A] : [0x0A]
    let block = Self.header + nl + Array("command = ".utf8) + quoted(command) + nl + Array("args = [\"mcp\"]".utf8)
    let out: [UInt8]
    let old: Range<Int>
    if let table = try find(in: text) {
      out = Array(b[..<table.start]) + block + b[table.lineEnd...]
      old = table.statements
    } else {
      // `[mcp_servers.turnscope]` can't follow an `mcp_servers` that's a value or an array of tables.
      guard !text.statements.contains(where: { $0.path == ["mcp_servers"] && $0.kind != .table }) else {
        throw .unsafe
      }
      // A file that doesn't end its last line keeps not ending it, so taking the table out finds it as it was.
      out = b.isEmpty ? block + nl : b.last == 0x0A ? b + nl + block + nl : b + nl + nl + block
      old = text.statements.count..<text.statements.count
    }
    guard let new = try? TOMLText(out), let table = try find(in: new), table.statements.count == 3,
      table.command == command, table.args == ["mcp"],
      TOMLText.sameData(text, skipping: old, new, skipping: table.statements)
    else { throw .unsafe }
    return out
  }

  /// `text` without Turnscope's table, and without the blank line put before it. nil when there's no table.
  func remove(from text: TOMLText) throws(Refusal) -> [UInt8]? {
    guard let table = try find(in: text) else { return nil }
    let b = text.bytes
    var start = table.start
    var end = table.lineEnd
    end += b[end...].starts(with: [0x0D, 0x0A]) ? 2 : b[end...].first == 0x0A ? 1 : 0
    if start > 0 {
      let lineBefore = start - breakEnding(b, at: start)
      if lineBefore == 0 || breakEnding(b, at: lineBefore) > 0 { start = lineBefore }
    }
    if end == table.lineEnd { start -= breakEnding(b, at: start) }
    let out = Array(b[..<start]) + b[end...]
    guard let new = try? TOMLText(out), try find(in: new) == nil,
      TOMLText.sameData(text, skipping: table.statements, new, skipping: 0..<0)
    else { throw .unsafe }
    return out
  }

  private func breakEnding(_ b: [UInt8], at p: Int) -> Int {
    guard p > 0, b[p - 1] == 0x0A else { return 0 }
    return p > 1 && b[p - 2] == 0x0D ? 2 : 1
  }
}
