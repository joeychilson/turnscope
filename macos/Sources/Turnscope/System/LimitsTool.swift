import Darwin
import Foundation

nonisolated enum LimitsToolStatus: Sendable, Equatable {
  case on
  /// Turnscope's entry runs some other copy of Turnscope; turning it on replaces that entry.
  case anotherCopy
  case off
}

/// Why the limits tool couldn't be read, turned on or turned off. `message` fits under the agent's switch.
nonisolated enum LimitsToolFailure: Error, Sendable, Equatable {
  case unreadable(file: String)
  case unwritable(file: String)
  /// The edit would have changed more than Turnscope's entry, or the file has no place for one.
  case unsafe(file: String)
  /// Codex's config.toml defines the turnscope server some other way.
  case mentioned
  case keptChanging(file: String)

  var message: String {
    switch self {
    case .unreadable(let file): "Couldn't read \(file)"
    case .unwritable(let file): "Couldn't write \(file)"
    case .unsafe(let file): "Couldn't safely change \(file)"
    case .mentioned: "config.toml already mentions Turnscope"
    case .keptChanging(let file): "\(file) kept changing — try again"
    }
  }
}

/// The limits tool in one agent's config: whether it's on, and turning it on and off.
///
/// Every edit is spliced into the file as text, proven on the data, written whole beside the file and renamed over it,
/// then read back; when the agent rewrote the file meanwhile, it starts over from what's there. Turning it off returns
/// the file to what it was before it was turned on, given the `made` count turning it on returned: how many levels it
/// created, counted from the inside: the sections holding the entry, the document, the file, then its folders.
nonisolated struct LimitsTool: Sendable {
  let agent: Agent
  private let home: String
  private let executable: String

  init(_ agent: Agent, home: URL = Env.home, executable: URL = Env.executable) {
    self.agent = agent
    self.home = home.path
    self.executable = executable.path
  }

  @concurrent func status() async throws(LimitsToolFailure) -> LimitsToolStatus {
    let path = configPath
    return try read(path).map { (old) throws(LimitsToolFailure) in try status(of: old, path) } ?? .off
  }

  /// Turns the tool on, replacing another copy's entry. Returns the `made` count to remember for turning it off:
  /// `made` itself when there already was an entry.
  @concurrent func turnOn(made: Int) async throws(LimitsToolFailure) -> Int {
    var outer = 0
    for attempt in 0..<Self.attempts {
      await pause(attempt)
      let path = configPath
      let old = try read(path)
      let current = try old.map { (old) throws(LimitsToolFailure) in try status(of: old, path) } ?? .off
      if current == .on { return made }
      let (bytes, inside) = try put(into: old, path)
      let missing = old == nil ? Array(folders(of: path).drop(while: exists)) : []
      try makeFolders(missing, path)
      let written: Bool
      do throws(LimitsToolFailure) {
        written = try write(path, bytes, expected: old)
      } catch {
        removeFolders(missing)
        throw error
      }
      guard written else {
        removeFolders(missing)
        continue
      }
      // A file this call created and the agent then rewrote is still one this call made.
      outer = max(outer, old == nil ? missing.count + 1 : 0)
      if try read(path) == bytes { return current == .anotherCopy ? made : inside + outer }
    }
    throw .keptChanging(file: Self.name(configPath))
  }

  /// Turns the tool off, taking out Turnscope's entry, and each section, the file and its folders as far as `made`
  /// says turning it on created them and nothing else has moved in since.
  @concurrent func turnOff(made: Int) async throws(LimitsToolFailure) {
    for attempt in 0..<Self.attempts {
      await pause(attempt)
      let path = configPath
      guard let old = try read(path), let removal = try remove(from: old, made: made, path) else { return }
      let (bytes, inside) = removal
      if made > inside, bytes.allSatisfy(JSONText.isSpace) {
        let removed: Bool
        do { removed = try FileEdit.remove(path, expected: old) } catch { throw .unwritable(file: Self.name(path)) }
        guard removed, try read(path) == nil else { continue }
        removeFolders(Array(folders(of: path).suffix(made - inside - 1)))
        return
      }
      guard try write(path, bytes, expected: old) else { continue }
      if try read(path) == bytes { return }
    }
    throw .keptChanging(file: Self.name(configPath))
  }

  // MARK: The agents' configs

  /// Enough to ride out a burst of an agent's own writes: about 1.3 s of pauses in all.
  private static let attempts = 8

  private var configPath: String {
    switch agent {
    case .claudeCode: at(".claude.json")
    case .codex: at(".codex/config.toml")
    case .opencode: either(".config/opencode/opencode.json", or: ".config/opencode/opencode.jsonc")
    case .pi: at(".pi/agent/mcp.json")
    case .antigravity: either(".gemini/config/mcp_config.json", or: ".gemini/antigravity/mcp_config.json")
    }
  }

  private func at(_ relative: String) -> String { home + "/" + relative }

  /// The first file, unless only the second is there.
  private func either(_ first: String, or second: String) -> String {
    !exists(at(first)) && exists(at(second)) ? at(second) : at(first)
  }

  private func exists(_ path: String) -> Bool {
    var info = stat()
    return lstat(path, &info) == 0
  }

  private func jsonEntry(for text: JSONText) -> JSONEntry {
    let exe = JSONValue.string(executable), mcp = JSONValue.string("mcp")
    switch agent {
    case .claudeCode:
      return JSONEntry(
        path: ["mcpServers", "turnscope"],
        value: .object([("type", .string("stdio")), ("command", exe), ("args", .array([mcp]))]))
    case .opencode:
      return JSONEntry(
        path: openCodeSections(text) + ["turnscope"],
        value: .object([("type", .string("local")), ("command", .array([exe, mcp]))]))
    default:
      return JSONEntry(path: ["mcpServers", "turnscope"], value: .object([("command", exe), ("args", .array([mcp]))]))
    }
  }

  /// OpenCode 2 keeps servers in `mcp.servers`; earlier versions directly in `mcp`, each entry carrying a `type`.
  private func openCodeSections(_ text: JSONText) -> [String] {
    if let root = text.root, let mcp = text.member("mcp", of: root) {
      if text.member("servers", of: mcp) != nil { return ["mcp", "servers"] }
      if text.nodes[mcp].kind == .object,
        text.children(of: mcp).contains(where: { text.member("type", of: $0) != nil })
      {
        return ["mcp"]
      }
    }
    return OpenCodeDatabase.hasCredentialTable(URL(fileURLWithPath: at(".local/share/opencode/opencode.db")))
      ? ["mcp", "servers"] : ["mcp"]
  }

  private func runsThisCopy(_ text: JSONText, _ entry: Int) -> Bool {
    let command: String?
    if agent == .opencode {
      let parts = text.member("command", of: entry).flatMap(text.strings)
      command = parts?.count == 2 && parts?[1] == "mcp" ? parts?[0] : nil
    } else {
      let args = text.member("args", of: entry).flatMap(text.strings)
      command = args == ["mcp"] ? text.member("command", of: entry).flatMap(text.string) : nil
    }
    return command.map { sameFile($0, executable) } ?? false
  }

  // MARK: Edits

  private func status(of old: [UInt8], _ path: String) throws(LimitsToolFailure) -> LimitsToolStatus {
    if agent == .codex {
      guard let table = try codex(old, path, { try $0.find(in: $1) }) else { return .off }
      return table.args == ["mcp"] && table.command.map { sameFile($0, executable) } == true ? .on : .anotherCopy
    }
    let text = try json(old, path)
    guard let entry = jsonEntry(for: text).find(in: text) else { return .off }
    return runsThisCopy(text, entry) ? .on : .anotherCopy
  }

  /// The new text, and how many levels inside the file it made. A missing file reads as a blank one.
  private func put(into old: [UInt8]?, _ path: String) throws(LimitsToolFailure) -> ([UInt8], Int) {
    if agent == .codex { return (try codex(old ?? [], path) { try $0.put(into: $1) }, 0) }
    let text = try json(old ?? [0x0A], path)
    do { return try jsonEntry(for: text).put(into: text) } catch { throw .unsafe(file: Self.name(path)) }
  }

  /// The new text, and how many levels inside the file Turnscope's entry can have made; nil when there's no entry.
  private func remove(from old: [UInt8], made: Int, _ path: String) throws(LimitsToolFailure) -> ([UInt8], Int)? {
    if agent == .codex { return try codex(old, path) { try $0.remove(from: $1) }.map { ($0, 0) } }
    let text = try json(old, path)
    let entry = jsonEntry(for: text)
    let inside = entry.sections.count + 1
    do { return try entry.remove(from: text, made: min(made, inside)).map { ($0, inside) } } catch {
      throw .unsafe(file: Self.name(path))
    }
  }

  /// Codex's config.toml, through Turnscope's table in it.
  private func codex<T>(
    _ old: [UInt8], _ path: String, _ edit: (TOMLEntry, TOMLText) throws -> T
  ) throws(LimitsToolFailure) -> T {
    let text: TOMLText
    do { text = try TOMLText(old) } catch { throw .unreadable(file: Self.name(path)) }
    do { return try edit(TOMLEntry(command: executable), text) } catch {
      throw error as? TOMLEntry.Refusal == .mentioned ? .mentioned : .unsafe(file: Self.name(path))
    }
  }

  private func json(_ bytes: [UInt8], _ path: String) throws(LimitsToolFailure) -> JSONText {
    do { return try JSONText(bytes) } catch { throw .unreadable(file: Self.name(path)) }
  }

  // MARK: Files

  private func read(_ path: String) throws(LimitsToolFailure) -> [UInt8]? {
    do { return try FileEdit.read(path) } catch { throw .unreadable(file: Self.name(path)) }
  }

  private func write(_ path: String, _ bytes: [UInt8], expected: [UInt8]?) throws(LimitsToolFailure) -> Bool {
    do { return try FileEdit.replace(path, with: bytes, expected: expected) } catch {
      throw .unwritable(file: Self.name(path))
    }
  }

  private func folders(of path: String) -> [String] {
    var out: [String] = []
    var folder = (path as NSString).deletingLastPathComponent
    while folder.count > home.count, folder.hasPrefix(home + "/") {
      out.insert(folder, at: 0)
      folder = (folder as NSString).deletingLastPathComponent
    }
    return out
  }

  private func makeFolders(_ folders: [String], _ path: String) throws(LimitsToolFailure) {
    for (i, folder) in folders.enumerated() {
      guard mkdir(folder, 0o755) == 0 else {
        removeFolders(Array(folders[..<i]))
        throw .unwritable(file: Self.name(path))
      }
    }
  }

  /// Removes each folder, innermost first, stopping at the first one something else has moved into.
  private func removeFolders(_ folders: [String]) {
    for folder in folders.reversed() {
      guard rmdir(folder) == 0 else { return }
    }
  }

  /// 20, 40, 80, 160 ms, then 320 ms between attempts.
  private func pause(_ attempt: Int) async {
    if attempt > 0 { try? await Task.sleep(for: .milliseconds(20 << min(attempt - 1, 4))) }
  }

  private static func name(_ path: String) -> String { (path as NSString).lastPathComponent }
}

/// Reading and replacing other programs' files whole, so they never see half an edit and an edit never lands on a
/// version of the file it wasn't made from. A path that's a link is followed, so a person's dotfile links survive.
nonisolated enum FileEdit {
  enum Failure: Error { case unreadable, unwritable }

  /// Larger than any config or startup file; a bigger one isn't read at all.
  static let maxSize = 64 << 20

  static func read(_ path: String) throws(Failure) -> [UInt8]? {
    let fd = open(path, O_RDONLY | O_CLOEXEC)
    guard fd >= 0 else {
      // A link to nothing isn't "no file": a new file can't take its place.
      var link = stat()
      if errno == ENOENT, lstat(path, &link) != 0 { return nil }
      throw .unreadable
    }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= maxSize else { throw .unreadable }
    var bytes: [UInt8] = []
    bytes.reserveCapacity(Int(info.st_size))
    var chunk = [UInt8](repeating: 0, count: 1 << 16)
    while true {
      let n = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
      if n < 0, errno == EINTR { continue }
      guard n >= 0 else { throw .unreadable }
      if n == 0 { return bytes }
      bytes += chunk[..<n]
      guard bytes.count <= maxSize else { throw .unreadable }
    }
  }

  /// Writes `bytes` to a new file beside `path`, with `path`'s permissions, and renames it over `path`, unless `path`
  /// no longer holds `expected` (nil: no file). Returns false, having changed nothing, when it changed meanwhile.
  static func replace(_ path: String, with bytes: [UInt8], expected: [UInt8]?) throws(Failure) -> Bool {
    let path = realPath(path) ?? path
    var info = stat()
    let mode: mode_t? = stat(path, &info) == 0 ? info.st_mode & 0o7777 : nil
    let (temp, fd) = try create(beside: path, mode: mode ?? 0o666)
    var ok = mode.map { fchmod(fd, $0) == 0 } ?? true
    ok = ok && bytes.withUnsafeBytes { all in
      var done = 0
      while done < all.count {
        let n = write(fd, all.baseAddress! + done, all.count - done)
        if n < 0, errno == EINTR { continue }
        guard n > 0 else { return false }
        done += n
      }
      return true
    }
    ok = fsync(fd) == 0 && ok
    close(fd)
    guard ok else {
      unlink(temp)
      throw .unwritable
    }
    guard (try? read(path)) == expected else {
      unlink(temp)
      return false
    }
    // A file that wasn't there must not be there yet either: renaming without RENAME_EXCL would replace one that
    // appeared since.
    if (expected == nil ? renamex_np(temp, path, UInt32(RENAME_EXCL)) : rename(temp, path)) != 0 {
      let lost = errno == EEXIST
      unlink(temp)
      if lost { return false }
      throw .unwritable
    }
    return true
  }

  /// Removes the file unless it no longer holds `expected`. Returns false, having changed nothing, when it changed.
  static func remove(_ path: String, expected: [UInt8]) throws(Failure) -> Bool {
    let path = realPath(path) ?? path
    guard (try? read(path)) == expected else { return false }
    guard unlink(path) == 0 else { throw .unwritable }
    return true
  }

  /// A new, empty file in `path`'s folder, named so no other program mistakes it for its own.
  private static func create(beside path: String, mode: mode_t) throws(Failure) -> (String, Int32) {
    let slash = path.lastIndex(of: "/").map { path.index(after: $0) } ?? path.startIndex
    let prefix = String(path[..<slash]) + "." + path[slash...] + ".turnscope-"
    for _ in 0..<8 {
      let temp = prefix + String(UInt32.random(in: .min ... .max), radix: 16)
      let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode)
      if fd >= 0 { return (temp, fd) }
      guard errno == EEXIST else { break }
    }
    throw .unwritable
  }
}

nonisolated func realPath(_ path: String) -> String? {
  guard let resolved = realpath(path, nil) else { return nil }
  defer { free(resolved) }
  return String(cString: resolved)
}

/// Whether two paths are the same file, or links to it (this copy's executable, in an agent's config or on PATH).
nonisolated func sameFile(_ path: String, _ other: String) -> Bool {
  path == other || realPath(path).map { $0 == realPath(other) } ?? false
}
