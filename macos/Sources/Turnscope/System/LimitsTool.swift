import Darwin
import Foundation

nonisolated enum LimitsToolStatus: Sendable, Equatable {
  case on
  /// Turnscope's entry runs some other copy of Turnscope; turning it on replaces that entry.
  case anotherCopy
  case off
}

/// The limits tool in one agent's config: whether it's on, and turning it on and off.
///
/// Every edit is spliced into the file as text, written whole beside the file and renamed over it; when the agent
/// rewrote the file meanwhile, it starts over from what's there. Turning it off returns the file to what it was before
/// it was turned on, given the `made` count turning it on returned: how many levels it created, counted from the
/// inside: the sections holding the entry, the document, the file, then its folders.
nonisolated struct LimitsTool: Sendable {
  let agent: Agent
  private let home: String
  private let executable: String

  init(_ agent: Agent, home: URL = Env.home, executable: URL = Env.executable) {
    self.agent = agent
    self.home = home.path
    self.executable = executable.path
  }

  @concurrent func status() async throws -> LimitsToolStatus { try status(of: FileEdit.read(configPath)) }

  /// Turns the tool on, replacing another copy's entry. Returns the `made` count to remember for turning it off:
  /// `made` itself when there already was an entry.
  @concurrent func turnOn(made: Int) async throws -> Int {
    try await retrying { path, old in
      let current = try status(of: old)
      if current == .on { return made }
      let (bytes, inside) = try put(into: old)
      let missing = folders(of: path).filter { !FileManager.default.fileExists(atPath: $0) }
      do {
        try FileManager.default.createDirectory(
          atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
      } catch { throw Refusal.unwritable(name(path)) }
      guard try FileEdit.replace(path, with: bytes, expected: old) else { return nil }
      return current == .anotherCopy ? made : inside + (old == nil ? 1 + missing.count : 0)
    }
  }

  /// Turns the tool off, taking out Turnscope's entry, and each section, the file and its folders as far as `made`
  /// says turning it on created them and nothing else has moved in since.
  @concurrent func turnOff(made: Int) async throws {
    try await retrying { path, old in
      guard let old, let (bytes, inside) = try remove(from: old, made: made) else { return () }
      guard made > inside, bytes.allSatisfy({ [0x20, 0x09, 0x0A, 0x0D].contains($0) }) else {
        return try FileEdit.replace(path, with: bytes, expected: old) ? () : nil
      }
      guard try FileEdit.remove(path, expected: old) else { return nil }
      // Innermost first; one that something else has moved into stays, and so do those around it.
      _ = folders(of: path).prefix(made - inside - 1).allSatisfy { rmdir($0) == 0 }
      return ()
    }
  }

  /// Reads the config and tries `edit` on it, again when the agent changed the file meanwhile (nil): long enough to
  /// ride out a burst of its own writes.
  private func retrying<T>(_ edit: (_ path: String, _ old: [UInt8]?) throws -> T?) async throws -> T {
    let path = configPath
    for _ in 0..<10 {
      if let done = try edit(path, FileEdit.read(path)) { return done }
      try? await Task.sleep(for: .milliseconds(100))
    }
    throw Refusal.keptChanging(name(path))
  }

  // MARK: The agents' configs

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
  private func name(_ path: String) -> String { (path as NSString).lastPathComponent }

  /// The first file, unless only the second is there.
  private func either(_ first: String, or second: String) -> String {
    let there = [first, second].map { (try? FileManager.default.attributesOfItem(atPath: at($0))) != nil }
    return at(!there[0] && there[1] ? second : first)
  }

  /// The config's folders inside the home folder, innermost first.
  private func folders(of path: String) -> [String] {
    sequence(first: (path as NSString).deletingLastPathComponent) { ($0 as NSString).deletingLastPathComponent }
      .prefix { $0.count > home.count }.map(\.self)
  }

  private var entry: JSONConfig.Entry {
    switch agent {
    case .claudeCode: [("type", "stdio"), ("command", executable), ("args", ["mcp"])]
    case .opencode: [("type", "local"), ("command", [executable, "mcp"])]
    default: [("command", executable), ("args", ["mcp"])]
    }
  }

  /// OpenCode 2 keeps servers in `mcp.servers`; earlier versions directly in `mcp`, each entry carrying a `type`.
  private func entryPath(in data: JSONObject) -> [String] {
    guard agent == .opencode else { return ["mcpServers", "turnscope"] }
    let mcp = data.object("mcp") ?? [:]
    let nested = mcp["servers"] != nil
      || !mcp.keys.contains { mcp.object($0)?["type"] != nil }
        && OpenCodeDatabase.hasCredentialTable(URL(fileURLWithPath: at(".local/share/opencode/opencode.db")))
    return nested ? ["mcp", "servers", "turnscope"] : ["mcp", "turnscope"]
  }

  // MARK: Edits

  /// A missing file reads as a blank one.
  private func json(_ bytes: [UInt8]?) throws -> (JSONConfig, path: [String]) {
    let config = try JSONConfig(bytes ?? [0x0A], file: name(configPath))
    return (config, entryPath(in: config.data))
  }

  private func status(of bytes: [UInt8]?) throws -> LimitsToolStatus {
    guard let bytes else { return .off }
    let command: [String?]
    if agent == .codex {
      guard let entry = try TOMLConfig(bytes).entry else { return .off }
      command = [entry.command] + (entry.args ?? [])
    } else {
      let (config, path) = try json(bytes)
      guard let value = config.value(at: path) else { return .off }
      let entry = value as? JSONObject ?? [:]
      command = entry["command"] as? [String] ?? [entry.string("command")] + (entry["args"] as? [String] ?? [])
    }
    guard command.count == 2, command[1] == "mcp", let program = command[0] else { return .anotherCopy }
    return sameFile(program, executable) ? .on : .anotherCopy
  }

  /// The new text, and how many levels inside the file it made.
  private func put(into bytes: [UInt8]?) throws -> ([UInt8], made: Int) {
    if agent == .codex { return (try TOMLConfig(bytes ?? []).put(command: executable), 0) }
    let (config, path) = try json(bytes)
    return try config.put(entry, at: path)
  }

  /// The new text, and how many levels inside the file Turnscope's entry can have made; nil when there's no entry.
  private func remove(from bytes: [UInt8], made: Int) throws -> ([UInt8], inside: Int)? {
    if agent == .codex { return try TOMLConfig(bytes).remove().map { ($0, 0) } }
    let (config, path) = try json(bytes)
    return try config.remove(path, made: made).map { ($0, path.count) }
  }
}

/// Reading and replacing other programs' files whole, so they never see half an edit and an edit never lands on a
/// version of the file it wasn't made from. A path that's a link is followed, so a person's dotfile links survive.
nonisolated enum FileEdit {
  /// Nil when there's no file. A link to nothing isn't "no file": a new file can't take its place.
  static func read(_ path: String) throws -> [UInt8]? {
    if let data = try? Data(contentsOf: URL(fileURLWithPath: path)) { return Array(data) }
    var info = stat()
    guard lstat(path, &info) != 0, errno == ENOENT else { throw Refusal.unreadable((path as NSString).lastPathComponent) }
    return nil
  }

  /// Writes `bytes` to a new file beside `path`, with `path`'s permissions, and renames it over `path`, unless `path`
  /// no longer holds `expected` (nil: no file). Returns false, having changed nothing, when it changed meanwhile.
  static func replace(_ path: String, with bytes: [UInt8], expected: [UInt8]?) throws -> Bool {
    let url = URL(fileURLWithPath: realPath(path) ?? path)
    let temp = url.deletingLastPathComponent().appending(path: ".\(url.lastPathComponent).turnscope-\(UUID().uuidString)")
    defer { unlink(temp.path) }
    var info = stat()
    let mode = stat(url.path, &info) == 0 ? info.st_mode & 0o7777 : nil
    // Created with the file's own permissions, never open to others even for a moment.
    let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode ?? 0o666)
    guard fd >= 0 else { throw Refusal.unwritable(url.lastPathComponent) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    do {
      if let mode { fchmod(fd, mode) }
      try handle.write(contentsOf: bytes)
      try handle.synchronize()
    } catch { throw Refusal.unwritable(url.lastPathComponent) }
    guard (try? read(url.path)) == .some(expected) else { return false }
    // A file that wasn't there must not be there yet either.
    guard renamex_np(temp.path, url.path, expected == nil ? UInt32(RENAME_EXCL) : 0) == 0 else {
      if errno == EEXIST { return false }
      throw Refusal.unwritable(url.lastPathComponent)
    }
    return true
  }

  /// Removes the file unless it no longer holds `expected`. Returns false, having changed nothing, when it changed.
  static func remove(_ path: String, expected: [UInt8]) throws -> Bool {
    let path = realPath(path) ?? path
    guard (try? read(path)) == .some(expected) else { return false }
    guard unlink(path) == 0 else { throw Refusal.unwritable((path as NSString).lastPathComponent) }
    return true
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
