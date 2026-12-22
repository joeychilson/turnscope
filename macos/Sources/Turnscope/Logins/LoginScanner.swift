import Darwin
import Foundation

nonisolated struct Scan: Sendable {
  var logins: [Login]
  var installed: [Agent]
}

/// Reads agents' login storage read-only and finds their sessions, every 30 s. Their files are small enough to read each
/// time; a keychain secret (which starts `security`) and OpenCode's database are read again only when they changed.
/// Isolated (`TURNSCOPE_HOME`), it reads the stand-in home's files only: no keychain, no processes, so no sessions and
/// no Antigravity.
actor LoginScanner {
  private let isolated = Env.isIsolated
  private var processes: [Int32: ProcessKind] = [:]
  private var keychain: (stamp: FileStamp?, logins: [String: (item: Keychain.Item, login: Login?, failed: Bool)])?
  /// `logins` is nil for a database without OpenCode 2's `credential` table.
  private var openCode: (stamps: [FileStamp?], logins: [Login]?)?

  func scan(retryKeychain: Bool = false) async -> Scan {
    let now = Env.now()
    if !isolated {
      processes = Processes.agents()
      await readKeychain(retry: retryKeychain, now: now)
    }
    let logins = claudeLogins(now: now) + codexLogins(now: now) + openCodeLogins(now: now) + piLogins(now: now)
    return Scan(logins: logins + antigravityLogins(), installed: installedAgents())
  }

  // MARK: Agents

  /// Lists Claude Code's items when the keychain changed, and reads the secrets of those that did. One that can't be
  /// read (a locked keychain) keeps its last login and is tried again on `retry` or the next change.
  private func readKeychain(retry: Bool, now: Date) async {
    let stamp = FileStamp(Keychain.file)
    guard retry || keychain.map({ $0.stamp != stamp }) ?? true, let items = Keychain.claudeItems() else { return }
    var logins = keychain?.logins ?? [:]
    logins = logins.filter { items[$0.key] != nil }
    for (service, item) in items where logins[service]?.item != item || logins[service]?.failed == true {
      let data = await Keychain.read(service: service, account: item.account)
      let login = data.map { AgentFiles.claude($0, source: "claude-code:\(service)", now: now) } ?? logins[service]?.login
      logins[service] = (item, login, data == nil)
    }
    keychain = (stamp, logins)
  }

  private func claudeLogins(now: Date) -> [Login] {
    var logins = Dictionary(uniqueKeysWithValues: (keychain?.logins ?? [:]).compactMap { service, entry in
      entry.login.map { (service, $0) }
    })
    for folder in AgentFiles.claudeFolders() {
      let service = Keychain.service(for: folder)
      // Where the keychain isn't used, the same JSON sits in the config folder.
      logins[service] = logins[service] ?? read(folder.appending(path: ".credentials.json"))
        .flatMap { AgentFiles.claude($0, source: "claude-code:\(service)", now: now) }
      logins[service]?.sessions = claudeSessions(in: folder)
    }
    return logins.sorted { $0.key < $1.key }.map(\.value)
  }

  private func codexLogins(now: Date) -> [Login] {
    let login = read(Env.path(".codex/auth.json")).flatMap { AgentFiles.codex($0, now: now) }
    return with(login.map { [$0] } ?? [], sessionsOf: .codex)
  }

  private func openCodeLogins(now: Date) -> [Login] {
    let folder = Env.path(".local/share/opencode"), database = folder.appending(path: "opencode.db")
    let stamps = ["", "-wal", "-shm"].map { FileStamp(URL(fileURLWithPath: database.path + $0)) }
    if stamps[0] == nil {
      openCode = nil
    } else if openCode?.stamps != stamps {
      switch OpenCodeDatabase.credentials(database) {
      case .rows(let rows):
        openCode = (stamps, rows.compactMap { row in
          var login = JSON.object(row.value).flatMap {
            AgentFiles.credential(row.integration, $0, source: "opencode:\(row.id)", agent: .opencode, now: now)
          }
          login?.active = row.active
          return login
        })
      case .noTable: openCode = (stamps, nil)
      case .busy: break  // OpenCode is writing: what was there last stays until the next scan.
      }
    }
    return with(openCode?.logins ?? authJSON(folder, .opencode, now), sessionsOf: .opencode)
  }

  private func piLogins(now: Date) -> [Login] {
    with(authJSON(Env.path(".pi/agent"), .pi, now), sessionsOf: .pi)
  }

  private func authJSON(_ folder: URL, _ agent: Agent, _ now: Date) -> [Login] {
    read(folder.appending(path: "auth.json")).map { AgentFiles.authJSON($0, agent: agent, now: now) } ?? []
  }

  /// Google AI is readable only while Antigravity runs: through the newest daemon file whose pid is a live
  /// `language_server`, or through the `agy` command when only that runs.
  private func antigravityLogins() -> [Login] {
    guard !isolated else { return [] }
    var login = Login(source: "antigravity", agent: .antigravity, provider: .google, sessions: sessions(of: .antigravity))
    let folder = Env.path(".gemini/antigravity/daemon")
    let files = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
      .filter { $0.hasSuffix(".json") }.map { folder.appending(path: $0) }
    let running = files.compactMap { file in read(file).flatMap(AgentFiles.antigravityDaemon).map { (file, $0) } }
      .filter { processes[$0.1.pid] == .languageServer }
    if let (_, daemon) = running.max(by: { FileStamp($0.0)?.modified ?? 0 < FileStamp($1.0)?.modified ?? 0 }) {
      login.secret = Secret(daemon.token, issuer: .antigravity(port: daemon.port))
      return [login]
    }
    login.agy = [Env.path(".local/bin/agy"), URL(fileURLWithPath: "/opt/homebrew/bin/agy"),
                 URL(fileURLWithPath: "/usr/local/bin/agy")].first(where: FileStamp.exists)
    return login.agy != nil && login.sessions.contains { Processes.info($0)?.name == "agy" } ? [login] : []
  }

  private func installedAgents() -> [Agent] {
    let marks: [Agent: [URL]] = [
      .claudeCode: [Env.path(".claude"), Env.path(".claude.json")],
      .codex: [Env.path(".codex")],
      .opencode: [Env.path(".config/opencode"), Env.path(".local/share/opencode"), Env.path(".opencode")],
      .pi: [Env.path(".pi/agent")],
      .antigravity: [Env.path(".gemini/antigravity"), Env.path(".gemini/antigravity-cli"),
                     Env.system("/Applications/Antigravity.app")],
    ]
    return Agent.allCases.filter { marks[$0]?.contains(where: FileStamp.exists) ?? false }
  }

  // MARK: Helpers

  /// Live Claude Code sessions on a config folder: `sessions/<pid>.json` whose pid is a Claude process (a pid used
  /// again since would be something else).
  private func claudeSessions(in folder: URL) -> [Int32] {
    guard !isolated else { return [] }
    let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.appending(path: "sessions").path)) ?? []
    return names.filter { $0.hasSuffix(".json") }.compactMap { Int32($0.dropLast(5)) }
      .filter { Processes.isClaude(path: Processes.path($0), arguments: Processes.arguments($0)) }.sorted()
  }

  private func sessions(of agent: Agent) -> [Int32] {
    processes.filter { $0.value == .session(agent) }.keys.sorted()
  }

  /// The logins with their agent's sessions; one saved but not in use has none.
  private func with(_ logins: [Login], sessionsOf agent: Agent) -> [Login] {
    let sessions = sessions(of: agent)
    return logins.map {
      var login = $0
      if login.active { login.sessions = sessions }
      return login
    }
  }

  private func read(_ file: URL) -> Data? { try? Data(contentsOf: file) }
}

nonisolated enum ProcessKind: Equatable, Sendable {
  case session(Agent)
  /// Antigravity's `language_server`: a helper that serves Google AI's numbers, not a session.
  case languageServer
}

/// This Mac's processes, read through libproc and sysctl without spawning anything.
nonisolated enum Processes {
  /// The processes that are agents, by pid. Paths and argv are read only where the name could be an agent's.
  static func agents() -> [Int32: ProcessKind] {
    var pids = [Int32](repeating: 0, count: Int(max(proc_listallpids(nil, 0), 0)) + 32)
    let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
    return pids.prefix(Int(max(count, 0))).reduce(into: [:]) { agents, pid in
      if let name = info(pid)?.name, isCandidate(name) { agents[pid] = kind(pid, name: name) }
    }
  }

  static func kind(_ pid: Int32, name: String) -> ProcessKind? {
    classify(name: name, path: path(pid), arguments: arguments(pid))
  }

  static func info(_ pid: Int32) -> (name: String, parent: Int32)? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
    let name = cString(info.pbi_name)
    return (name.isEmpty ? cString(info.pbi_comm) : name, Int32(bitPattern: info.pbi_ppid))
  }

  /// The program's path. An agent that updates itself deletes the program it's running, and libproc then has no path
  /// for it: the one it was started by stays.
  static func path(_ pid: Int32) -> String? {
    var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
    let length = buffer.withUnsafeMutableBytes { proc_pidpath(pid, $0.baseAddress, UInt32($0.count)) }
    return length > 0 ? String(decoding: buffer.prefix(Int(length)), as: UTF8.self) : started(pid)?.path
  }

  static func arguments(_ pid: Int32) -> [String] { started(pid)?.arguments ?? [] }

  /// How the process was started, from `KERN_PROCARGS2` (argc, the executable path, padding, then argv).
  private static func started(_ pid: Int32) -> (path: String, arguments: [String])? {
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
    var size = 0
    guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
    var buffer = [UInt8](repeating: 0, count: size)
    guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > 4 else { return nil }
    let argc = buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
    var index = 4
    while index < size, buffer[index] != 0 { index += 1 }
    let path = String(decoding: buffer[4..<index], as: UTF8.self)
    while index < size, buffer[index] == 0 { index += 1 }  // its padding
    var arguments: [String] = []
    while arguments.count < argc, index < size {
      let start = index
      while index < size, buffer[index] != 0 { index += 1 }
      arguments.append(String(decoding: buffer[start..<index], as: UTF8.self))
      index += 1
    }
    return (path, arguments)
  }

  static func isCandidate(_ name: String) -> Bool {
    switch name {
    case "codex", "opencode", "pi", "node", "bun", "agy", "Antigravity", "claude": true
    default: name.hasPrefix("language_server")
    }
  }

  /// Classifies a process as an agent session, Antigravity's language server, or unrelated.
  static func classify(name: String, path: String?, arguments: [String]) -> ProcessKind? {
    let executable = path.map { ($0 as NSString).lastPathComponent } ?? name
    let first = arguments.dropFirst().first
    switch executable {
    case "codex":
      let tools: Set = ["app-server", "exec-server", "mcp", "login", "logout"]
      return first.map(tools.contains) == true ? nil : .session(.codex)
    case "opencode":
      return first == "serve" ? nil : .session(.opencode)
    case "agy":
      return first == nil || first?.hasPrefix("-") == true || first == "acp" ? .session(.antigravity) : nil
    case "Antigravity":
      return .session(.antigravity)
    case "pi":
      return .session(.pi)
    case "node", "bun":
      let leading = arguments.prefix(3)
      if leading.contains(where: { $0 == "pi" || $0.hasSuffix("/pi") || $0.contains("/pi-coding-agent/") }) {
        return .session(.pi)
      }
      return isClaude(path: path, arguments: arguments) ? .session(.claudeCode) : nil
    default:
      if executable.hasPrefix("language_server"), path?.contains("Antigravity") == true { return .languageServer }
      return isClaude(path: path, arguments: arguments) ? .session(.claudeCode) : nil
    }
  }

  /// Claude Code: `claude` from Homebrew or the native installer (`…/claude/versions/<v>`), or an npm install under
  /// node or bun that renames itself to `claude`, runs through a `claude` shim, or shows its package path.
  static func isClaude(path: String?, arguments: [String]) -> Bool {
    if let path, !path.hasSuffix("/node"), !path.hasSuffix("/bun"),
      (path as NSString).lastPathComponent == "claude" || path.contains("/claude/versions/")
    {
      return true
    }
    if arguments.first == "claude" || arguments.dropFirst().first?.hasSuffix("/claude") == true { return true }
    return arguments.contains { $0.contains("/@anthropic-ai/claude-code/") }
  }

  /// This process's ancestors, nearest first, up to (not including) launchd.
  static func ancestors(of pid: Int32 = getpid()) -> [Int32] {
    var chain: [Int32] = []
    var current = info(pid)?.parent ?? 0
    while current > 1, chain.count < 64, !chain.contains(current) {
      chain.append(current)
      current = info(current)?.parent ?? 0
    }
    return chain
  }

  private static func cString<T>(_ tuple: T) -> String {
    withUnsafeBytes(of: tuple) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
  }
}
