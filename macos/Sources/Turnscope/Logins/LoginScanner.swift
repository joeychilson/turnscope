import Darwin
import Foundation

nonisolated struct Scan: Sendable {
  var logins: [Login]
  var installed: [Agent]
}

/// Reads agents' login storage read-only and finds their sessions. Cheap enough to run every 30 s forever: a file, the
/// OpenCode database or the keychain is re-read only when its stamp changed (a keychain secret only when its item
/// changed), and a process's path and argv only when its pid is new. Isolated (`TURNSCOPE_HOME`), it reads the
/// stand-in home's files only: no keychain, no processes, so no sessions and no Antigravity.
actor LoginScanner {
  private let isolated = Env.isIsolated
  private var processes = ProcessTable()
  private var files: [String: (stamps: [FileStamp?], logins: [Login])] = [:]
  private var sessionFolders: [String: (stamp: FileStamp?, pids: [Int32])] = [:]
  private var homeStamp: FileStamp?
  private var claudeFolders: [URL] = []
  private var keychainStamp: FileStamp?
  private var keychainItems: [String: Keychain.Item] = [:]
  private var keychainItemsDirty = true
  private var keychainLogins: [String: (item: Keychain.Item, login: Login?, readFailed: Bool)] = [:]
  private var openCodeDB: (stamps: [FileStamp?], hasTable: Bool, logins: [Login])?
  private var daemonFolderStamp: FileStamp?
  private var daemons: [String: (stamp: FileStamp?, daemon: (pid: Int32, port: Int, token: String)?)] = [:]

  func scan(retryKeychain: Bool = false) async -> Scan {
    let now = Env.now()
    if !isolated { processes.refresh() }
    var logins = await claudeLogins(now: now, retryKeychain: retryKeychain)
    logins += codexLogins(now: now)
    logins += openCodeLogins(now: now)
    logins += piLogins(now: now)
    logins += antigravityLogins()
    return Scan(logins: logins, installed: installedAgents())
  }

  // MARK: Agents

  private func claudeLogins(now: Date, retryKeychain: Bool) async -> [Login] {
    let homeNow = FileStamp(Env.home)
    if homeNow != homeStamp {
      homeStamp = homeNow
      let names = (try? FileManager.default.contentsOfDirectory(atPath: Env.home.path)) ?? []
      claudeFolders = names.filter { $0 == ".claude" || $0.hasPrefix(".claude-") }.sorted()
        .map { Env.path($0) }.filter { FileStamp.exists($0.appending(path: ".")) }
    }
    let folders = Dictionary(claudeFolders.map { (Keychain.service(for: $0), $0) }, uniquingKeysWith: { a, _ in a })

    var logins: [Login] = []
    if !isolated {
      let stamp = FileStamp(Keychain.file)
      let shouldRetry = retryKeychain || stamp != keychainStamp
      if shouldRetry || keychainItemsDirty {
        keychainStamp = stamp
        if let items = Keychain.claudeItems() {
          keychainItems = items
          keychainItemsDirty = false
          keychainLogins = keychainLogins.filter { items[$0.key] != nil }
        } else {
          keychainItemsDirty = true
        }
      }
      for (service, item) in keychainItems.sorted(by: { $0.key < $1.key }) {
        let entry = keychainLogins[service]
        if entry == nil || entry?.item != item || (entry?.readFailed == true && shouldRetry) {
          if let data = await Keychain.read(service: service, account: item.account) {
            keychainLogins[service] = (item, AgentFiles.claude(data, source: "claude-code:\(service)", now: now), false)
          } else {
            // Keep any previously valid login on transient failure (e.g. locked keychain) and retry on unlock/change.
            keychainLogins[service] = (item, entry?.login, true)
          }
        }
        if let login = keychainLogins[service]?.login { logins.append(login) }
      }
    }
    // Where the keychain isn't used, the same JSON sits in the config folder.
    for (service, folder) in folders.sorted(by: { $0.key < $1.key })
    where !logins.contains(where: { $0.source == "claude-code:\(service)" }) {
      let file = folder.appending(path: ".credentials.json")
      logins += cached(file) {
        read(file).flatMap { AgentFiles.claude($0, source: "claude-code:\(service)", now: now) }.map { [$0] } ?? []
      }
    }
    for index in logins.indices {
      let service = String(logins[index].source.dropFirst("claude-code:".count))
      if let folder = folders[service] { logins[index].sessions = claudeSessions(in: folder) }
    }
    return logins
  }

  private func codexLogins(now: Date) -> [Login] {
    let file = Env.path(".codex/auth.json")
    return cached(file) { read(file).flatMap { AgentFiles.codex($0, now: now) }.map { [$0] } ?? [] }
      .map { with($0, sessions: processes.sessions(of: .codex)) }
  }

  private func openCodeLogins(now: Date) -> [Login] {
    let folder = Env.path(".local/share/opencode")
    let database = folder.appending(path: "opencode.db")
    let authFile = folder.appending(path: "auth.json")
    let logins: [Login]
    if FileStamp.exists(database) {
      let stamps = [database, URL(fileURLWithPath: database.path + "-wal"), URL(fileURLWithPath: database.path + "-shm")]
        .map(FileStamp.init)
      if let hit = openCodeDB, hit.stamps == stamps {
        logins = hit.hasTable
          ? hit.logins
          : cached(authFile) { read(authFile).map { AgentFiles.authJSON($0, agent: .opencode, now: now) } ?? [] }
      } else {
        switch OpenCodeDatabase.credentials(database) {
        case .rows(let rows):
          let parsed: [Login] = rows.compactMap { row in
            JSON.object(row.value).flatMap {
              var login = AgentFiles.credential(row.integration, $0, source: "opencode:\(row.id)", agent: .opencode, now: now)
              login?.active = row.active
              return login
            }
          }
          openCodeDB = (stamps, true, parsed)
          logins = parsed
        case .noTable:
          openCodeDB = (stamps, false, [])
          logins = cached(authFile) { read(authFile).map { AgentFiles.authJSON($0, agent: .opencode, now: now) } ?? [] }
        case .busy:
          // Transient SQLite lock: keep previously known logins and do not cache the stamps so the next scan retries.
          logins = openCodeDB?.hasTable == true
            ? (openCodeDB?.logins ?? [])
            : cached(authFile) { read(authFile).map { AgentFiles.authJSON($0, agent: .opencode, now: now) } ?? [] }
        }
      }
    } else {
      openCodeDB = nil
      logins = cached(authFile) { read(authFile).map { AgentFiles.authJSON($0, agent: .opencode, now: now) } ?? [] }
    }
    let sessions = processes.sessions(of: .opencode)
    return logins.map { $0.active ? with($0, sessions: sessions) : $0 }
  }

  private func piLogins(now: Date) -> [Login] {
    let file = Env.path(".pi/agent/auth.json")
    return cached(file) { read(file).map { AgentFiles.authJSON($0, agent: .pi, now: now) } ?? [] }
      .map { with($0, sessions: processes.sessions(of: .pi)) }
  }

  /// Google AI is readable only while Antigravity runs: through the newest daemon file whose pid is a live
  /// `language_server`, or through the `agy` command when only that runs.
  private func antigravityLogins() -> [Login] {
    guard !isolated else { return [] }
    let sessions = processes.sessions(of: .antigravity)
    let folder = Env.path(".gemini/antigravity/daemon")
    let folderStamp = FileStamp(folder)
    if folderStamp != daemonFolderStamp {
      daemonFolderStamp = folderStamp
      let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
      let files = Set(names.filter { $0.hasSuffix(".json") }.map { folder.appending(path: $0).path })
      daemons = files.reduce(into: [:]) { $0[$1] = daemons[$1] ?? (nil, nil) }
    }
    for path in daemons.keys {
      let stamp = FileStamp(URL(fileURLWithPath: path))
      if daemons[path]?.stamp != stamp {
        daemons[path] = (stamp, read(URL(fileURLWithPath: path)).flatMap(AgentFiles.antigravityDaemon))
      }
    }
    let newestFirst = daemons.sorted { ($0.value.stamp?.modified ?? 0) > ($1.value.stamp?.modified ?? 0) }
    for (_, entry) in newestFirst {
      guard let daemon = entry.daemon, processes.entries[daemon.pid]?.kind == .languageServer else { continue }
      let secret = Secret(daemon.token, issuer: .antigravity(port: daemon.port))
      return [Login(source: "antigravity", agent: .antigravity, provider: .google, secret: secret, sessions: sessions)]
    }
    let agyRunning = sessions.contains { processes.entries[$0].map { $0.name == "agy" } ?? false }
    let command = ["~/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
      .map { $0.hasPrefix("~/") ? Env.path(String($0.dropFirst(2))) : URL(fileURLWithPath: $0) }
      .first(where: FileStamp.exists)
    guard agyRunning, let command else { return [] }
    return [Login(source: "antigravity", agent: .antigravity, provider: .google, sessions: sessions, agy: command)]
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

  /// Live Claude Code sessions on a config folder: `sessions/<pid>.json` whose pid is a Claude process.
  private func claudeSessions(in folder: URL) -> [Int32] {
    guard !isolated else { return [] }
    let directory = folder.appending(path: "sessions")
    let stamp = FileStamp(directory)
    if sessionFolders[directory.path]?.stamp != stamp {
      let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
      let pids = names.compactMap { name -> Int32? in
        guard name.hasSuffix(".json") else { return nil }
        return Int32(name.dropLast(5))
      }
      sessionFolders[directory.path] = (stamp, pids.sorted())
    }
    return (sessionFolders[directory.path]?.pids ?? []).filter { processes.isClaude($0) }
  }

  private func cached(_ file: URL, also companions: [URL] = [], read: () -> [Login]) -> [Login] {
    let stamps = ([file] + companions).map(FileStamp.init)
    if let hit = files[file.path], hit.stamps == stamps { return hit.logins }
    let logins = stamps[0] == nil ? [] : read()
    files[file.path] = (stamps, logins)
    return logins
  }

  private func read(_ file: URL) -> Data? { try? Data(contentsOf: file) }

  private func with(_ login: Login, sessions: [Int32]) -> Login {
    var login = login
    login.sessions = sessions
    return login
  }
}

nonisolated enum ProcessKind: Equatable, Sendable {
  case session(Agent)
  /// Antigravity's `language_server`: a helper that serves Google AI's numbers, not a session.
  case languageServer
}

nonisolated struct ProcessEntry: Sendable {
  var name: String
  var parent: Int32
  var startSec: UInt64
  var startUsec: UInt64
  /// Read only for processes whose name could be an agent's.
  var path: String?
  var arguments: [String] = []
  var kind: ProcessKind?

  mutating func inspect(_ pid: Int32) {
    path = Processes.path(pid)
    arguments = Processes.arguments(pid)
    kind = Processes.classify(name: name, path: path, arguments: arguments)
  }
}

/// This Mac's processes, read through libproc and sysctl without spawning anything.
nonisolated enum Processes {
  static func allPIDs() -> [Int32] {
    let needed = proc_listallpids(nil, 0)
    guard needed > 0 else { return [] }
    var pids = [Int32](repeating: 0, count: Int(needed) + 32)
    let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
    return count > 0 ? Array(pids.prefix(Int(count))) : []
  }

  static func info(_ pid: Int32) -> (name: String, parent: Int32, startSec: UInt64, startUsec: UInt64)? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
    let name = cString(info.pbi_name)
    return (name.isEmpty ? cString(info.pbi_comm) : name, Int32(bitPattern: info.pbi_ppid),
            info.pbi_start_tvsec, info.pbi_start_tvusec)
  }

  static func path(_ pid: Int32) -> String? {
    var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
    let length = buffer.withUnsafeMutableBytes { proc_pidpath(pid, $0.baseAddress, UInt32($0.count)) }
    return length > 0 ? String(decoding: buffer.prefix(Int(length)), as: UTF8.self) : nil
  }

  /// The process's argv, from `KERN_PROCARGS2` (argc, the executable path, padding, then argv).
  static func arguments(_ pid: Int32) -> [String] {
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
    var size = 0
    guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
    var buffer = [UInt8](repeating: 0, count: size)
    guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > 4 else { return [] }
    let argc = buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
    var index = 4
    while index < size, buffer[index] != 0 { index += 1 }  // the executable path
    while index < size, buffer[index] == 0 { index += 1 }  // its padding
    var arguments: [String] = []
    while arguments.count < argc, index < size {
      let start = index
      while index < size, buffer[index] != 0 { index += 1 }
      arguments.append(String(decoding: buffer[start..<index], as: UTF8.self))
      index += 1
    }
    return arguments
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

/// The process table between scans: a pid's name, path and argv are read once, when it first appears.
nonisolated struct ProcessTable {
  private(set) var entries: [Int32: ProcessEntry] = [:]

  mutating func refresh() {
    let pids = Processes.allPIDs()
    var next: [Int32: ProcessEntry] = [:]
    next.reserveCapacity(pids.count)
    for pid in pids {
      guard let info = Processes.info(pid) else { continue }
      if let known = entries[pid], known.startSec == info.startSec, known.startUsec == info.startUsec,
        known.name == info.name
      {
        next[pid] = known
      } else {
        var entry = ProcessEntry(name: info.name, parent: info.parent, startSec: info.startSec,
                                 startUsec: info.startUsec)
        if Processes.isCandidate(info.name) { entry.inspect(pid) }
        next[pid] = entry
      }
    }
    entries = next
  }

  /// Whether a Claude Code session file's pid is a live Claude process (pid reuse would make it something else).
  mutating func isClaude(_ pid: Int32) -> Bool {
    guard var entry = entries[pid] else { return false }
    if entry.kind == .session(.claudeCode) { return true }
    if entry.path == nil {
      entry.inspect(pid)
      entries[pid] = entry
    }
    return Processes.isClaude(path: entry.path, arguments: entry.arguments)
  }

  func sessions(of agent: Agent) -> [Int32] {
    entries.filter { $0.value.kind == .session(agent) }.map(\.key).sorted()
  }
}
