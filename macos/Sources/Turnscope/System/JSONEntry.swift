import Foundation

/// A JSON or JSONC document read in place. Every value keeps its byte range, its key's and its trailing comma's, so an
/// edit can splice text in or out without re-encoding a byte around it. Accepts JSON plus `//` and `/* */` comments,
/// trailing commas and a UTF-8 byte order mark: everything an agent's config file may hold.
nonisolated struct JSONText {
  struct Invalid: Error {}

  enum Kind: UInt8 { case object, array, string, number, literal }

  /// One value, in document order. A container's children follow it, up to `next`.
  struct Node {
    var kind: Kind
    var start: Int
    var end = 0
    /// The opening quote of this value's key when it's an object member, else -1.
    var keyStart = -1
    var keyEnd = -1
    /// The comma after this value inside its container, else -1.
    var comma = -1
    var next = 0
    var parent: Int
  }

  let bytes: [UInt8]
  /// Where the document starts, after a byte order mark.
  let bodyStart: Int
  private(set) var nodes: [Node] = []

  /// The top-level value; nil when the document is blank (whitespace only).
  var root: Int? { nodes.isEmpty ? nil : 0 }

  init(_ bytes: [UInt8]) throws(Invalid) {
    self.bytes = bytes
    bodyStart = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
    if bytes[bodyStart...].allSatisfy(Self.isSpace) { return }
    var parser = Parser(i: bodyStart)
    try bytes.withUnsafeBufferPointer { (b) throws(Invalid) in try parser.document(b) }
    nodes = parser.nodes
  }

  static func isSpace(_ c: UInt8) -> Bool { c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D }

  // MARK: Reading

  func children(of n: Int) -> [Int] {
    var out: [Int] = []
    var c = n + 1
    while c < nodes[n].next {
      out.append(c)
      c = nodes[c].next
    }
    return out
  }

  /// The member named `name`, the last one when a key repeats (as JavaScript reads it).
  func member(_ name: String, of object: Int) -> Int? {
    guard nodes[object].kind == .object else { return nil }
    return children(of: object).last { key(of: $0) == name }
  }

  func key(of n: Int) -> String? {
    let node = nodes[n]
    return node.keyStart < 0 ? nil : Self.decode(bytes[node.keyStart..<node.keyEnd])
  }

  func string(_ n: Int) -> String? {
    nodes[n].kind == .string ? Self.decode(bytes[nodes[n].start..<nodes[n].end]) : nil
  }

  func strings(_ n: Int) -> [String]? {
    guard nodes[n].kind == .array else { return nil }
    let items = children(of: n), out = items.compactMap(string)
    return out.count == items.count ? out : nil
  }

  /// A quoted JSON string's value; the parser already checked its escapes. nil for a lone surrogate, which no name
  /// Turnscope looks for can hold.
  static func decode(_ quoted: ArraySlice<UInt8>) -> String? {
    let body = quoted.dropFirst().dropLast()
    guard body.contains(UInt8(ascii: "\\")) else { return String(decoding: body, as: UTF8.self) }
    return try? JSONDecoder().decode(String.self, from: Data(quoted))
  }

  // MARK: Comparing

  /// Whether two documents hold the same data, each leaving out one member (Turnscope's entry, or a section made for
  /// it). Values must also keep their exact text: stricter than data, and what a splice that re-encodes nothing owes.
  static func sameData(_ a: JSONText, skipping sa: Int?, _ b: JSONText, skipping sb: Int?) -> Bool {
    guard let ra = a.root, let rb = b.root else { return a.root == nil && b.root == nil }
    return same(a, ra, sa ?? -1, b, rb, sb ?? -1)
  }

  private static func same(_ a: JSONText, _ i: Int, _ sa: Int, _ b: JSONText, _ j: Int, _ sb: Int) -> Bool {
    let x = a.nodes[i], y = b.nodes[j]
    guard x.kind == y.kind else { return false }
    guard x.kind == .object || x.kind == .array else {
      return a.bytes[x.start..<x.end].elementsEqual(b.bytes[y.start..<y.end])
    }
    var ci = i + 1, cj = j + 1
    while true {
      if ci == sa { ci = a.nodes[ci].next }
      if cj == sb { cj = b.nodes[cj].next }
      let doneA = ci >= x.next, doneB = cj >= y.next
      if doneA || doneB { return doneA && doneB }
      let p = a.nodes[ci], q = b.nodes[cj]
      if x.kind == .object, !a.bytes[p.keyStart..<p.keyEnd].elementsEqual(b.bytes[q.keyStart..<q.keyEnd]) {
        return false
      }
      guard same(a, ci, sa, b, cj, sb) else { return false }
      ci = p.next
      cj = q.next
    }
  }

  // MARK: Parsing

  private struct Parser {
    var i: Int
    var nodes: [Node] = []
    var depth = 0

    mutating func document(_ b: UnsafeBufferPointer<UInt8>) throws(Invalid) {
      try skip(b)
      _ = try value(b, parent: -1)
      try skip(b)
      guard i == b.count else { throw Invalid() }
    }

    mutating func skip(_ b: UnsafeBufferPointer<UInt8>) throws(Invalid) {
      while i < b.count {
        switch b[i] {
        case 0x20, 0x09, 0x0A, 0x0D: i += 1
        case UInt8(ascii: "/"):
          guard i + 1 < b.count else { throw Invalid() }
          if b[i + 1] == UInt8(ascii: "/") {
            i += 2
            while i < b.count, b[i] != 0x0A, b[i] != 0x0D { i += 1 }
          } else if b[i + 1] == UInt8(ascii: "*") {
            i += 2
            while true {
              guard i + 1 < b.count else { throw Invalid() }
              if b[i] == UInt8(ascii: "*"), b[i + 1] == UInt8(ascii: "/") { break }
              i += 1
            }
            i += 2
          } else {
            throw Invalid()
          }
        default: return
        }
      }
    }

    mutating func value(_ b: UnsafeBufferPointer<UInt8>, parent: Int) throws(Invalid) -> Int {
      guard i < b.count else { throw Invalid() }
      let index = nodes.count
      switch b[i] {
      case UInt8(ascii: "{"):
        nodes.append(Node(kind: .object, start: i, parent: parent))
        try container(b, index, close: UInt8(ascii: "}"))
      case UInt8(ascii: "["):
        nodes.append(Node(kind: .array, start: i, parent: parent))
        try container(b, index, close: UInt8(ascii: "]"))
      case UInt8(ascii: "\""):
        nodes.append(Node(kind: .string, start: i, parent: parent))
        try string(b)
      case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"):
        nodes.append(Node(kind: .number, start: i, parent: parent))
        try number(b)
      default:
        nodes.append(Node(kind: .literal, start: i, parent: parent))
        try literal(b)
      }
      nodes[index].end = i
      nodes[index].next = nodes.count
      return index
    }

    mutating func container(_ b: UnsafeBufferPointer<UInt8>, _ index: Int, close: UInt8) throws(Invalid) {
      depth += 1
      // Configs nest a few levels; a deeper file is refused rather than risking the stack.
      guard depth <= 200 else { throw Invalid() }
      let members = close == UInt8(ascii: "}")
      i += 1
      try skip(b)
      guard i < b.count else { throw Invalid() }
      while b[i] != close {
        var keyStart = -1, keyEnd = -1
        if members {
          guard b[i] == UInt8(ascii: "\"") else { throw Invalid() }
          keyStart = i
          try string(b)
          keyEnd = i
          try skip(b)
          guard i < b.count, b[i] == UInt8(ascii: ":") else { throw Invalid() }
          i += 1
          try skip(b)
        }
        let child = try value(b, parent: index)
        nodes[child].keyStart = keyStart
        nodes[child].keyEnd = keyEnd
        try skip(b)
        guard i < b.count else { throw Invalid() }
        if b[i] == UInt8(ascii: ",") {
          nodes[child].comma = i
          i += 1
          try skip(b)
          guard i < b.count else { throw Invalid() }
        } else if b[i] != close {
          throw Invalid()
        }
      }
      i += 1
      depth -= 1
    }

    mutating func string(_ b: UnsafeBufferPointer<UInt8>) throws(Invalid) {
      i += 1
      while i < b.count {
        switch b[i] {
        case UInt8(ascii: "\""):
          i += 1
          return
        case UInt8(ascii: "\\"):
          guard i + 1 < b.count else { throw Invalid() }
          switch b[i + 1] {
          case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"), UInt8(ascii: "b"), UInt8(ascii: "f"),
            UInt8(ascii: "n"), UInt8(ascii: "r"), UInt8(ascii: "t"):
            i += 2
          case UInt8(ascii: "u"):
            guard i + 6 <= b.count, (2..<6).allSatisfy({ hexValue(b[i + $0]) < 16 }) else { throw Invalid() }
            i += 6
          default: throw Invalid()
          }
        case 0..<0x20: throw Invalid()
        default: i += 1
        }
      }
      throw Invalid()
    }

    mutating func number(_ b: UnsafeBufferPointer<UInt8>) throws(Invalid) {
      func isDigit(_ at: Int) -> Bool { at < b.count && (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(b[at]) }
      if b[i] == UInt8(ascii: "-") { i += 1 }
      guard isDigit(i) else { throw Invalid() }
      if b[i] == UInt8(ascii: "0") { i += 1 } else { while isDigit(i) { i += 1 } }
      if i < b.count, b[i] == UInt8(ascii: ".") {
        i += 1
        guard isDigit(i) else { throw Invalid() }
        while isDigit(i) { i += 1 }
      }
      if i < b.count, b[i] == UInt8(ascii: "e") || b[i] == UInt8(ascii: "E") {
        i += 1
        if i < b.count, b[i] == UInt8(ascii: "+") || b[i] == UInt8(ascii: "-") { i += 1 }
        guard isDigit(i) else { throw Invalid() }
        while isDigit(i) { i += 1 }
      }
    }

    mutating func literal(_ b: UnsafeBufferPointer<UInt8>) throws(Invalid) {
      for word in ["true", "false", "null"] where b[i...].starts(with: word.utf8) {
        i += word.utf8.count
        return
      }
      throw Invalid()
    }
  }
}

/// A hex digit's value, or 16 for anything else.
nonisolated func hexValue(_ c: UInt8) -> UInt8 {
  switch c {
  case UInt8(ascii: "0")...UInt8(ascii: "9"): c - UInt8(ascii: "0")
  case UInt8(ascii: "a")...UInt8(ascii: "f"): c - UInt8(ascii: "a") + 10
  case UInt8(ascii: "A")...UInt8(ascii: "F"): c - UInt8(ascii: "A") + 10
  default: 16
  }
}

/// A value Turnscope writes into a JSON config: its entry, and the sections made to hold it.
nonisolated enum JSONValue {
  case string(String)
  case array([JSONValue])
  case object([(String, JSONValue)])

  static func nested(_ path: some BidirectionalCollection<String>, _ value: JSONValue) -> JSONValue {
    path.reversed().reduce(value) { .object([($1, $0)]) }
  }
}

/// Turnscope's entry in a JSON or JSONC config, spliced in and out as text in the file's own layout. Removing it is the
/// exact inverse of adding it, and every edit is proven on the data before it's handed back.
nonisolated struct JSONEntry {
  /// The keys down to the entry, the entry's own name last: `["mcpServers", "turnscope"]`.
  let path: [String]
  let value: JSONValue

  /// The edit would change more than Turnscope's entry, or the file isn't shaped for one (a section isn't an object).
  struct Unsafe: Error {}

  var sections: ArraySlice<String> { path.dropLast() }

  func find(in text: JSONText) -> Int? {
    guard var node = text.root else { return nil }
    for key in path {
      guard let next = text.member(key, of: node) else { return nil }
      node = next
    }
    return node
  }

  // MARK: Putting it in

  /// `text` with `value` at the entry's place, replacing an entry already there, and how many levels the edit made:
  /// the document itself (when the file was blank), then each missing section.
  func put(into text: JSONText) throws(Unsafe) -> (bytes: [UInt8], made: Int) {
    let b = text.bytes
    let layout = Layout(text)
    guard let root = text.root else {
      // A blank file gets the whole document where its text starts; its whitespace stays after it.
      let doc = render(.nested(path, value), indent: [], pretty: true, layout)
      let out = Array(b[..<text.bodyStart]) + doc + b[text.bodyStart...]
      guard let new = try? JSONText(out), let r = new.root, new.nodes[r].start == text.bodyStart,
        new.nodes[r].end == text.bodyStart + doc.count, matches(new, r, .nested(path, value))
      else { throw Unsafe() }
      return (out, sections.count + 1)
    }
    guard text.nodes[root].kind == .object else { throw Unsafe() }
    var container = root
    var depth = 0
    while depth < path.count, let next = text.member(path[depth], of: container) {
      container = next
      depth += 1
      if depth < path.count, text.nodes[container].kind != .object { throw Unsafe() }
    }
    if depth == path.count {
      let entry = container
      let indent = indentBefore(b, text.nodes[entry].keyStart)
      let pretty = indent != nil && isPretty(text.nodes[entry].parent, text)
      let rendered = render(value, indent: indent ?? [], pretty: pretty, layout)
      let out = splice(b, [(text.nodes[entry].start, text.nodes[entry].end, rendered)])
      guard let new = try? JSONText(out), let e = find(in: new),
        JSONText.sameData(text, skipping: entry, new, skipping: e), matches(new, e, value)
      else { throw Unsafe() }
      return (out, 0)
    }
    let chain = path[depth...]
    let memberValue = JSONValue.nested(chain.dropFirst(), value)
    let out = splice(b, insertion(key: chain.first!, value: memberValue, into: container, of: text, layout))
    guard let new = try? JSONText(out), var added = new.root else { throw Unsafe() }
    for key in path[...depth] {
      guard let next = new.member(key, of: added) else { throw Unsafe() }
      added = next
    }
    guard JSONText.sameData(text, skipping: nil, new, skipping: added), matches(new, added, memberValue) else {
      throw Unsafe()
    }
    return (out, chain.count - 1)
  }

  /// Where and how a new last member goes into object `c`, written the way the object's neighbours are.
  private func insertion(key: String, value: JSONValue, into c: Int, of text: JSONText, _ layout: Layout)
    -> [(Int, Int, [UInt8])]
  {
    let b = text.bytes
    let object = text.nodes[c]
    let closingIndent = lineIndent(b, object.start)
    guard let last = text.children(of: c).last.map({ text.nodes[$0] }) else {
      // An empty object inside one written on a single line stays on that line.
      if object.parent >= 0, !isPretty(object.parent, text) {
        return [(object.start + 1, object.start + 1, memberText(key, value, indent: [], pretty: false, layout))]
      }
      let indent = closingIndent + layout.unit
      let member = memberText(key, value, indent: indent, pretty: true, layout)
      let at = trailerEnd(b, from: object.start + 1).at
      let rest = b[at..<object.end - 1]
      let nl = layout.lineBreak
      if rest.isEmpty { return [(at, at, nl + indent + member + nl + closingIndent)] }
      // `{}` and a two-line empty object would both come out as the same text; a blank line tells them apart, so
      // turning it off returns each exactly.
      if isBreak(rest, then: closingIndent) { return [(at, at, nl + nl + indent + member)] }
      return [(at, at, nl + indent + member)]
    }
    if isPretty(c, text) {
      let indent = indentBefore(b, last.keyStart) ?? closingIndent + layout.unit
      let member = memberText(key, value, indent: indent, pretty: true, layout)
      if last.comma >= 0 {
        let at = trailerEnd(b, from: last.comma + 1).at
        return [(at, at, layout.lineBreak + indent + member + [UInt8(ascii: ",")])]
      }
      let at = trailerEnd(b, from: last.end).at
      return [(last.end, last.end, [UInt8(ascii: ",")]), (at, at, layout.lineBreak + indent + member)]
    }
    let member = memberText(key, value, indent: [], pretty: false, layout)
    if last.comma >= 0 { return [(last.comma + 1, last.comma + 1, layout.space + member + [UInt8(ascii: ",")])] }
    return [(last.end, last.end, [UInt8(ascii: ",")] + layout.space + member)]
  }

  // MARK: Taking it out

  /// `text` without the entry, and without each section and the document that `made` says were made for it, as long as
  /// nothing else has moved into them since. nil when there's no entry.
  func remove(from text: JSONText, made: Int) throws(Unsafe) -> [UInt8]? {
    guard let entry = find(in: text), let root = text.root else { return nil }
    let b = text.bytes
    var target = entry
    var climbed = 0
    while climbed < min(made, sections.count), isOnlyMember(target, of: text.nodes[target].parent, in: text) {
      target = text.nodes[target].parent
      climbed += 1
    }
    if climbed == sections.count, made > sections.count, isOnlyMember(target, of: root, in: text),
      b[text.bodyStart..<text.nodes[root].start].allSatisfy(JSONText.isSpace),
      b[text.nodes[root].end...].allSatisfy(JSONText.isSpace)
    {
      return splice(b, [(text.nodes[root].start, text.nodes[root].end, [])])
    }
    let out = splice(b, cut(target, of: text))
    guard let new = try? JSONText(out), JSONText.sameData(text, skipping: target, new, skipping: nil) else {
      throw Unsafe()
    }
    return out
  }

  /// Whether `m` is all object `c` holds: no other member, and no comment a person may have written beside it.
  private func isOnlyMember(_ m: Int, of c: Int, in text: JSONText) -> Bool {
    let b = text.bytes, node = text.nodes[m], object = text.nodes[c]
    guard object.next == node.next, c + 1 == m else { return false }
    let after = node.comma >= 0 ? node.comma + 1 : node.end
    return b[object.start + 1..<node.keyStart].allSatisfy(JSONText.isSpace)
      && b[node.end..<max(node.end, node.comma)].allSatisfy(JSONText.isSpace)
      && b[after..<object.end - 1].allSatisfy(JSONText.isSpace)
  }

  /// The edits that take member `m` out of its object: its text, one comma and the whitespace that set it apart. Never
  /// a comment, and never the line break that ends one.
  private func cut(_ m: Int, of text: JSONText) -> [(Int, Int, [UInt8])] {
    let b = text.bytes, node = text.nodes[m], object = text.nodes[node.parent]
    let siblings = text.children(of: node.parent)
    let prev = siblings.firstIndex(of: m).flatMap { $0 > 0 ? text.nodes[siblings[$0 - 1]] : nil }
    let boundary = prev.map { $0.comma + 1 } ?? object.start + 1
    var (lead, afterLineComment) = leadingCut(b, boundary..<node.keyStart)
    var end = node.end
    var edits: [(Int, Int, [UInt8])] = []
    if node.comma >= 0 {
      if b[node.end..<node.comma].allSatisfy(JSONText.isSpace) {
        end = node.comma + 1
      } else {
        edits.append((node.comma, node.comma + 1, []))
      }
    } else if let prev {
      edits.append((prev.comma, prev.comma + 1, []))
    } else if b[lead..<node.keyStart].filter({ $0 == 0x0A }).count == 1,
      isBreak(b[end..<object.end - 1], then: lineIndent(b, object.start))
    {
      // The object's only member, laid out on its own line: closing up again gives back `{}`.
      end = object.end - 1
    }
    if afterLineComment, end == b.count || (b[end] != 0x0A && b[end] != 0x0D) {
      lead += b[lead] == 0x0D && lead + 1 < b.count && b[lead + 1] == 0x0A ? 2 : 1
    }
    edits.append((lead, end, []))
    return edits.sorted { $0.0 < $1.0 }
  }

  /// Where a member's cut starts within the gap before its key: after the last comment, and, when the member sits on
  /// a line of its own, at the end of the line before it.
  private func leadingCut(_ b: [UInt8], _ gap: Range<Int>) -> (at: Int, afterLineComment: Bool) {
    var p = gap.lowerBound
    var last = (at: gap.lowerBound, afterLineComment: false)
    while p < gap.upperBound {
      if b[p] == UInt8(ascii: "/"), b[p + 1] == UInt8(ascii: "/") {
        while p < gap.upperBound, b[p] != 0x0A, b[p] != 0x0D { p += 1 }
        last = (p, true)
      } else if b[p] == UInt8(ascii: "/"), b[p + 1] == UInt8(ascii: "*") {
        p += 2
        while !(b[p] == UInt8(ascii: "*") && b[p + 1] == UInt8(ascii: "/")) { p += 1 }
        p += 2
        last = (p, false)
      } else {
        p += 1
      }
    }
    guard b[gap].contains(0x0A) else { return last }
    let trailer = trailerEnd(b, from: gap.lowerBound)
    return trailer.at > last.at ? trailer : last
  }

  // MARK: Text

  private func matches(_ text: JSONText, _ n: Int, _ value: JSONValue) -> Bool {
    switch value {
    case .string(let s): return text.string(n) == s
    case .array(let items):
      let kids = text.children(of: n)
      return text.nodes[n].kind == .array && kids.count == items.count
        && zip(kids, items).allSatisfy { matches(text, $0, $1) }
    case .object(let members):
      let kids = text.children(of: n)
      return text.nodes[n].kind == .object && kids.count == members.count
        && zip(kids, members).allSatisfy { text.key(of: $0) == $1.0 && matches(text, $0, $1.1) }
    }
  }

  private func memberText(_ key: String, _ value: JSONValue, indent: [UInt8], pretty: Bool, _ layout: Layout)
    -> [UInt8]
  {
    quoted(key) + layout.colon + render(value, indent: indent, pretty: pretty, layout)
  }

  /// Objects one member a line when `pretty`; arrays always on one line, as people write `["mcp"]`.
  private func render(_ value: JSONValue, indent: [UInt8], pretty: Bool, _ layout: Layout) -> [UInt8] {
    switch value {
    case .string(let s): return quoted(s)
    case .array(let items):
      let parts = items.map { render($0, indent: [], pretty: false, layout) }
      return [UInt8(ascii: "[")] + Array(parts.joined(separator: [UInt8(ascii: ",")] + layout.space))
        + [UInt8(ascii: "]")]
    case .object(let members):
      guard pretty else {
        let parts = members.map { memberText($0.0, $0.1, indent: [], pretty: false, layout) }
        return [UInt8(ascii: "{")] + Array(parts.joined(separator: [UInt8(ascii: ",")] + layout.space))
          + [UInt8(ascii: "}")]
      }
      let inner = indent + layout.unit
      let parts = members.map { inner + memberText($0.0, $0.1, indent: inner, pretty: true, layout) }
      return [UInt8(ascii: "{")] + layout.lineBreak
        + Array(parts.joined(separator: [UInt8(ascii: ",")] + layout.lineBreak))
        + layout.lineBreak + indent + [UInt8(ascii: "}")]
    }
  }

  private func splice(_ b: [UInt8], _ edits: [(Int, Int, [UInt8])]) -> [UInt8] {
    var out: [UInt8] = []
    out.reserveCapacity(b.count + edits.reduce(0) { $0 + $1.2.count })
    var at = 0
    for (from, to, text) in edits {
      out += b[at..<from]
      out += text
      at = to
    }
    out += b[at...]
    return out
  }
}

/// How a document is written, learned from it so an insertion looks like its neighbours.
private nonisolated struct Layout {
  var lineBreak: [UInt8] = [0x0A]
  var unit: [UInt8] = [0x20, 0x20]
  var colon: [UInt8] = Array(": ".utf8)
  /// After a comma between members on one line.
  var space: [UInt8] { colon.last == 0x20 ? [0x20] : [] }

  init(_ text: JSONText) {
    let b = text.bytes
    if let nl = b.firstIndex(of: 0x0A), nl > 0, b[nl - 1] == 0x0D { lineBreak = [0x0D, 0x0A] }
    if let first = text.nodes.first(where: { $0.keyStart >= 0 }) {
      let between = b[first.keyEnd..<first.start]
      if between.allSatisfy({ $0 == UInt8(ascii: ":") || $0 == 0x20 || $0 == 0x09 }) { colon = Array(between) }
    }
    if let root = text.root, let first = text.children(of: root).first,
      let indent = indentBefore(b, text.nodes[first].keyStart), !indent.isEmpty
    {
      unit = indent.first == 0x09 ? [0x09] : indent
    } else if let line = indentedLine(b) {
      unit = line.first == 0x09 ? [0x09] : line
    }
  }

  /// The indentation of the first indented line holding something, the likeliest one level deep.
  private func indentedLine(_ b: [UInt8]) -> [UInt8]? {
    var p = 0
    while let nl = b[p...].firstIndex(of: 0x0A) {
      p = nl + 1
      let indent = b[p...].prefix { $0 == 0x20 || $0 == 0x09 }
      if !indent.isEmpty, p + indent.count < b.count, !JSONText.isSpace(b[p + indent.count]) { return Array(indent) }
    }
    return nil
  }
}

/// Whether object `c` has its members on lines of their own, rather than on its opening brace's line.
private nonisolated func isPretty(_ c: Int, _ text: JSONText) -> Bool {
  let object = text.nodes[c]
  let upTo = c + 1 < object.next ? text.nodes[c + 1].keyStart : object.end
  return text.bytes[object.start..<upTo].contains(0x0A)
}

private nonisolated func lineIndent(_ b: [UInt8], _ p: Int) -> [UInt8] {
  var start = p
  while start > 0, b[start - 1] != 0x0A { start -= 1 }
  return Array(b[start...].prefix { $0 == 0x20 || $0 == 0x09 })
}

/// The whitespace before `p` on its line, when nothing else comes before it there.
private nonisolated func indentBefore(_ b: [UInt8], _ p: Int) -> [UInt8]? {
  var start = p
  while start > 0, b[start - 1] == 0x20 || b[start - 1] == 0x09 { start -= 1 }
  return start == 0 || b[start - 1] == 0x0A ? Array(b[start..<p]) : nil
}

private nonisolated func isBreak(_ text: ArraySlice<UInt8>, then indent: [UInt8]) -> Bool {
  if text.starts(with: [0x0D, 0x0A]) { return text.dropFirst(2).elementsEqual(indent) }
  return text.first == 0x0A && text.dropFirst().elementsEqual(indent)
}

/// The end of what trails `p` on its line: spaces, and comments that don't run onto the next line. Stops at the line
/// break, or at anything else.
private nonisolated func trailerEnd(_ b: [UInt8], from p: Int) -> (at: Int, afterLineComment: Bool) {
  var p = p
  while p < b.count {
    switch b[p] {
    case 0x20, 0x09: p += 1
    case UInt8(ascii: "/") where p + 1 < b.count && b[p + 1] == UInt8(ascii: "/"):
      while p < b.count, b[p] != 0x0A, b[p] != 0x0D { p += 1 }
      return (p, true)
    case UInt8(ascii: "/") where p + 1 < b.count && b[p + 1] == UInt8(ascii: "*"):
      var q = p + 2
      while q + 1 < b.count, !(b[q] == UInt8(ascii: "*") && b[q + 1] == UInt8(ascii: "/")) { q += 1 }
      if b[p..<q].contains(0x0A) || b[p..<q].contains(0x0D) { return (p, false) }
      p = q + 2
    default: return (p, false)
    }
  }
  return (p, false)
}

/// A string as JSON and TOML both read it: `\"`, `\\`, `\n`, `\t`, and `\u00xx` for any other control character.
nonisolated func quoted(_ s: String) -> [UInt8] {
  var out: [UInt8] = [UInt8(ascii: "\"")]
  for c in s.utf8 {
    switch c {
    case UInt8(ascii: "\""), UInt8(ascii: "\\"): out += [UInt8(ascii: "\\"), c]
    case 0x0A: out += Array("\\n".utf8)
    case 0x09: out += Array("\\t".utf8)
    case 0..<0x20, 0x7F: out += Array("\\u00".utf8) + [c >> 4, c & 0xF].map { $0 < 10 ? 0x30 + $0 : 0x57 + $0 }
    default: out.append(c)
    }
  }
  out.append(UInt8(ascii: "\""))
  return out
}
