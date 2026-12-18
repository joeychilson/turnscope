import Darwin
import Foundation

/// The `turnscope` command: `turnscope`, `--json`, `diag`, `mcp`, `--version`, `--help`.
enum Command {
  static let help = """
    turnscope — what's left on your AI coding subscriptions

    Usage:
      turnscope            every account's limits, as the panel shows them
      turnscope --json     the same as JSON, for scripts
      turnscope diag       diagnostics for a bug report (no logins, emails or keys)
      turnscope mcp        the limits tool: an MCP server over stdio
      turnscope --version  the version
      turnscope --help     this help
    """

  static func run(_ arguments: [String]) async -> Int32 {
    switch arguments {
    case []:
      let (snapshot, _, _) = await snapshot()
      print(Wording.current.report(snapshot))
    case ["--json"]:
      let (snapshot, _, appRunning) = await snapshot()
      guard let data = try? JSONOutput.data(snapshot, appRunning: appRunning) else { return 1 }
      try? FileHandle.standardOutput.write(contentsOf: data + Data("\n".utf8))
    case ["diag"]:
      let appRunning = FileLock.isHeld(FileLock.app)
      let (state, store) = Store.load(setAside: false)
      print(Diagnostics.text(state, at: Env.now(), appRunning: appRunning, fileStatus: store.fileStatus))
    case ["mcp"]:
      await MCP.serve {
        let (snapshot, state, _) = await snapshot()
        let caller = Caller.find(in: state)
        return Wording.current.limitsTool(
          snapshot, caller: caller?.agent, own: caller?.accounts ?? [], command: jsonCommand())
      }
    case ["--version"]:
      print("turnscope \(Env.version)")
    case ["--help"], ["-h"]:
      print(help)
    #if DEBUG
    case _ where arguments.first == "debug-sample" && arguments.count <= 2:
      guard let variant = SampleState.Variant(rawValue: arguments.dropFirst().first ?? "full") else { fallthrough }
      return SampleState.write(variant)
    #endif
    default:
      FileHandle.standardError.write(Data((help + "\n").utf8))
      return 2
    }
    return 0
  }

  /// What the command and the limits tool show. While the app runs, its saved readings (no provider is asked);
  /// otherwise one refresh pass, one command at a time: the rest wait for it and reuse its readings.
  static func snapshot() async -> (Snapshot, State, appRunning: Bool) {
    if FileLock.isHeld(FileLock.app) || Env.fixedNow != nil {
      let (state, _) = Store.load(setAside: false)
      return (Snapshot(of: state, at: Env.now()), state, FileLock.isHeld(FileLock.app))
    }
    let lock = await FileLock.wait(FileLock.refresh)
    let (state, store) = Store.load()
    let engine = Engine(state: state, store: store, mode: .command)
    await engine.refreshOnce()
    // The app may have started meanwhile: its own state wins.
    if !FileLock.isHeld(FileLock.app) { engine.flush() }
    withExtendedLifetime(lock) {}
    return (engine.snapshot, engine.state, false)
  }

  /// How the limits tool tells an agent to run `turnscope --json`: the bare name when the caller's PATH finds this
  /// copy first, else the full path quoted for a shell.
  nonisolated static func jsonCommand(path: String? = ProcessInfo.processInfo.environment["PATH"]) -> String {
    let first = (path ?? "").split(separator: ":").lazy
      .map { URL(fileURLWithPath: String($0)).appending(path: "turnscope") }
      .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    if first?.resolvingSymlinksInPath() == Env.executable { return "turnscope --json" }
    return shellQuoted(Env.executable.path) + " --json"
  }

  nonisolated static func shellQuoted(_ text: String) -> String {
    let plain = text.unicodeScalars.allSatisfy {
      CharacterSet.alphanumerics.contains($0) || "/._-+".unicodeScalars.contains($0)
    }
    return plain ? text : "'" + text.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
  }
}

/// `turnscope mcp`: an MCP server over stdio with one read-only tool, `limits`, which takes no arguments.
/// Messages are JSON-RPC 2.0, one per line, ending only at `\n`: a JSON string may hold U+2028, U+0085 or a lone
/// `\r`, which a general line reader would split on.
nonisolated enum MCP {
  /// Newest first; any other version asked for gets the newest.
  static let versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

  static let instructions = "Call limits before long work to see how much is left on this agent's subscription and "
    + "what else is ready."

  static var tool: [String: Any] { [
    "name": "limits",
    "title": "Subscription limits",
    "description": "What's left on the AI coding subscriptions on this Mac: your own account first (percent left, "
      + "when it resets, and when it runs out at the current pace), then every other account and whether it's "
      + "ready. Read-only. Check it before long work.",
    "inputSchema": ["type": "object", "properties": [String: Any](), "additionalProperties": false],
    "annotations": ["readOnlyHint": true, "idempotentHint": true, "openWorldHint": false],
  ] }

  static func serve(limits: () async -> String) async {
    var buffer = Data()
    while let chunk = await readChunk() {
      buffer.append(chunk)
      // Only a chunk with a `\n` ends a message; rescanning the buffer for every chunk is quadratic on a long line.
      guard chunk.contains(0x0A) else { continue }
      for message in messages(&buffer) {
        if var reply = await reply(to: message, limits: limits) {
          reply.append(0x0A)
          try? FileHandle.standardOutput.write(contentsOf: reply)
        }
      }
    }
  }

  static func messages(_ buffer: inout Data) -> [Data] {
    var messages: [Data] = []
    while let end = buffer.firstIndex(of: 0x0A) {
      let line = buffer[buffer.startIndex..<end]
      buffer = Data(buffer[(end + 1)...])
      if line.contains(where: { $0 != 0x20 && $0 != 0x09 && $0 != 0x0D }) { messages.append(Data(line)) }
    }
    return messages
  }

  /// The reply to one message, or nil for a notification (which never gets one).
  static func reply(to message: Data, limits: () async -> String) async -> Data? {
    guard let object = try? JSONSerialization.jsonObject(with: message) else {
      return encode(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error"]])
    }
    guard let request = object as? [String: Any], request["jsonrpc"] as? String == "2.0",
      let method = request["method"] as? String
    else {
      return failure(validID((object as? [String: Any])?["id"]) ?? NSNull(), -32600, "Invalid request")
    }
    guard let rawID = request["id"] else { return nil }
    guard let id = validID(rawID) else { return failure(NSNull(), -32600, "Invalid request") }
    let params = request["params"] as? [String: Any] ?? [:]
    switch method {
    case "initialize":
      let asked = params["protocolVersion"] as? String
      return success(id, [
        "protocolVersion": asked.flatMap { versions.contains($0) ? $0 : nil } ?? versions[0],
        "capabilities": ["tools": [String: Any]()],
        "serverInfo": ["name": "turnscope", "title": "Turnscope", "version": Env.version],
        "instructions": instructions,
      ])
    case "ping":
      return success(id, [:])
    case "tools/list":
      return success(id, ["tools": [tool]])
    case "tools/call":
      guard let name = params["name"] as? String, name == "limits" else {
        return failure(id, -32602, "Unknown tool: \((params["name"] as? String) ?? "none")")
      }
      return success(id, ["content": [["type": "text", "text": await limits()]], "isError": false])
    default:
      return failure(id, -32601, "Method not found: \(method)")
    }
  }

  /// A request id is a string or a number, never a boolean.
  private static func validID(_ id: Any?) -> Any? { id is String || JSON.number(id) != nil ? id : nil }

  private static func success(_ id: Any, _ result: [String: Any]) -> Data? {
    encode(["jsonrpc": "2.0", "id": id, "result": result])
  }

  private static func failure(_ id: Any, _ code: Int, _ message: String) -> Data? {
    encode(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
  }

  private static func encode(_ object: [String: Any]) -> Data? {
    try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
  }

  @concurrent private static func readChunk() async -> Data? {
    var bytes = [UInt8](repeating: 0, count: 65536)
    while true {
      let count = Darwin.read(STDIN_FILENO, &bytes, bytes.count)
      if count > 0 { return Data(bytes.prefix(count)) }
      if count < 0, errno == EINTR { continue }
      return nil
    }
  }
}

/// Which agent started the limits tool, and so whose account is "yours": found by walking up this process's
/// parents. For Claude Code, the config folder whose `sessions/<pid>.json` names that parent says which login it is.
nonisolated enum Caller {
  struct Found: Equatable {
    var agent: Agent
    var accounts: [String]
  }

  static func find(in state: State, ancestors: [Int32] = Processes.ancestors()) -> Found? {
    for pid in ancestors {
      // While the app runs, its saved sessions name the exact login.
      let holding = state.logins.values.filter { $0.sessions.contains(pid) }
      if let agent = holding.first?.agent {
        return Found(agent: agent, accounts: unique(holding.map(\.accountID)))
      }
      guard let info = Processes.info(pid),
        let kind = Processes.classify(name: info.name, path: Processes.path(pid), arguments: Processes.arguments(pid))
      else { continue }
      let agent: Agent = switch kind {
      case .session(let agent): agent
      case .languageServer: .antigravity
      }
      let sources: [String]
      if agent == .claudeCode {
        sources = ["claude-code:" + Keychain.service(for: claudeFolder(of: pid))]
      } else {
        sources = state.logins.filter { $0.value.agent == agent && $0.value.active && $0.value.present }.map(\.key)
      }
      return Found(agent: agent, accounts: unique(sources.sorted().compactMap { state.logins[$0]?.accountID }))
    }
    return nil
  }

  /// The config folder holding the session: `~/.claude` or a `~/.claude-*` folder with `sessions/<pid>.json`, else the
  /// one this process inherited in `CLAUDE_CONFIG_DIR`, else `~/.claude`.
  static func claudeFolder(of pid: Int32) -> URL {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: Env.home.path)) ?? []
    let folders = names.filter { $0 == ".claude" || $0.hasPrefix(".claude-") }.sorted().map { Env.path($0) }
    if let folder = folders.first(where: { FileStamp.exists($0.appending(path: "sessions/\(pid).json")) }) {
      return folder
    }
    if let configured = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !configured.isEmpty, !Env.isIsolated {
      return URL(fileURLWithPath: (configured as NSString).expandingTildeInPath)
    }
    return Env.path(".claude")
  }

  private static func unique(_ ids: [String]) -> [String] {
    var seen: Set<String> = []
    return ids.filter { seen.insert($0).inserted }
  }
}
