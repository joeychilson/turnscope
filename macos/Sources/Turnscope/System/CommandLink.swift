import Darwin
import Foundation

/// What runs when the person types `turnscope`, as Settings › Agents shows it. Paths are as the shell gave them.
nonisolated enum CommandLinkStatus: Sendable, Equatable {
  /// This copy answers to the name: "On your PATH at ~/.local/bin/turnscope".
  case onPath(String)
  /// The link to this copy is in place, but the login shell doesn't find it: "~/.local/bin isn't on your PATH".
  /// `canAdd` when Add to PATH has a line to add, which it doesn't once the startup file mentions `.local/bin`.
  case linkNotOnPath(canAdd: Bool)
  /// Nothing answers to the name: "Not on your PATH", with Install.
  case notInstalled
  /// Another copy of Turnscope answers to the name, or the link points at one. `canReplace` when it's the link, which
  /// Replace points at this copy.
  case anotherCopy(String, canReplace: Bool)
  /// Some other program answers to the name, or sits where the link goes. `canInstall` when the link's place is free.
  case otherProgram(String, canInstall: Bool)
}

/// Why the link or the PATH line couldn't be put in place. `message` fits under the command line row.
nonisolated enum CommandLinkFailure: Error, Sendable, Equatable {
  /// Something other than a link to a copy of Turnscope is at `~/.local/bin/turnscope`. It's never replaced.
  case taken
  case unwritable(file: String)
  /// The login shell isn't zsh, bash or fish, whose startup files Add to PATH knows.
  case unknownShell(String)
  case keptChanging(file: String)

  var message: String {
    switch self {
    case .taken: "Something else is at ~/.local/bin/turnscope"
    case .unwritable(let file): "Couldn't write \(file)"
    case .unknownShell(let shell): "Can't add to PATH for \(shell)"
    case .keptChanging(let file): "\(file) kept changing — try again"
    }
  }
}

/// The `turnscope` command: the `~/.local/bin/turnscope` link to this copy's executable, and the line in the login
/// shell's startup file that puts `~/.local/bin` on the PATH. Installing never replaces anything; replacing touches
/// only a link to another copy of Turnscope, in one step; the PATH line is appended once and every byte before it stays.
nonisolated struct CommandLink: Sendable {
  private let home: String
  private let executable: String
  private let shell: String

  init(home: URL = Env.home, executable: URL = Env.executable, shell: String = CommandLink.loginShell) {
    self.home = home.path
    self.executable = executable.path
    self.shell = shell
  }

  static var loginShell: String {
    if let shell = ProcessInfo.processInfo.environment["SHELL"], shell.hasPrefix("/") { return shell }
    return getpwuid(getuid()).flatMap { $0.pointee.pw_shell.map { String(cString: $0) } } ?? "/bin/zsh"
  }

  var link: String { home + "/.local/bin/turnscope" }

  /// Asks a login shell what `turnscope` runs, which only it knows: the PATH comes from the person's startup files.
  /// Takes up to a few seconds.
  @concurrent func status() async -> CommandLinkStatus {
    let place = slot()
    if let answer = lookUp() {
      if answer.hasPrefix("/"), sameFile(answer, executable) { return .onPath(answer) }
      if case .anotherCopy(let target) = place { return .anotherCopy(target, canReplace: true) }
      if answer.hasPrefix("/"), Self.isTurnscope(answer) { return .anotherCopy(answer, canReplace: false) }
      return .otherProgram(answer, canInstall: place == .empty)
    }
    switch place {
    case .empty: return .notInstalled
    case .thisCopy: return .linkNotOnPath(canAdd: canAddToPath)
    case .anotherCopy(let target): return .anotherCopy(target, canReplace: true)
    case .taken: return .otherProgram(link, canInstall: false)
    }
  }

  /// Links `~/.local/bin/turnscope` to this copy, making the folder if needed. Never replaces what's there.
  @concurrent func install() async throws(CommandLinkFailure) {
    switch slot() {
    case .thisCopy: return
    case .empty: break
    case .anotherCopy, .taken: throw .taken
    }
    let folder = (link as NSString).deletingLastPathComponent
    do { try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true) } catch {
      throw .unwritable(file: "~/.local/bin")
    }
    // symlink(2) refuses when anything is already there, so nothing that appeared since can be lost.
    guard symlink(executable, link) == 0 else { throw errno == EEXIST ? .taken : .unwritable(file: "~/.local/bin/turnscope") }
  }

  /// Points the link at this copy instead of the other copy of Turnscope it points at, in one rename.
  @concurrent func replace() async throws(CommandLinkFailure) {
    guard case .anotherCopy(let target) = slot() else { throw .taken }
    let temp = (link as NSString).deletingLastPathComponent + "/.turnscope.turnscope-"
      + String(UInt32.random(in: .min ... .max), radix: 16)
    guard symlink(executable, temp) == 0 else { throw .unwritable(file: "~/.local/bin/turnscope") }
    guard Self.destination(of: link) == target else {
      unlink(temp)
      throw .taken
    }
    guard rename(temp, link) == 0 else {
      unlink(temp)
      throw .unwritable(file: "~/.local/bin/turnscope")
    }
  }

  @concurrent func addToPath() async throws(CommandLinkFailure) {
    guard let (path, line) = startupFile else {
      throw .unknownShell((shell as NSString).lastPathComponent)
    }
    let name = (path as NSString).lastPathComponent
    for _ in 0..<3 {
      let old: [UInt8]?
      do { old = try FileEdit.read(path) } catch { throw .unwritable(file: name) }
      if let old, Self.mentionsLocalBin(old) { return }
      let before = old ?? []
      let gap = before.isEmpty ? "" : before.last == 0x0A ? "\n" : "\n\n"
      let new = before + Array((gap + "# Added by Turnscope\n" + line + "\n").utf8)
      do {
        try FileManager.default.createDirectory(
          atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        if try FileEdit.replace(path, with: new, expected: old), try FileEdit.read(path) == new { return }
      } catch {
        throw .unwritable(file: name)
      }
    }
    throw .keptChanging(file: name)
  }

  // MARK: Pieces

  private enum Slot: Equatable { case empty, thisCopy, anotherCopy(String), taken }

  private func slot() -> Slot {
    var info = stat()
    guard lstat(link, &info) == 0 else { return errno == ENOENT ? .empty : .taken }
    guard info.st_mode & S_IFMT == S_IFLNK, let target = Self.destination(of: link) else { return .taken }
    let absolute = target.hasPrefix("/") ? target : (link as NSString).deletingLastPathComponent + "/" + target
    if sameFile(absolute, executable) { return .thisCopy }
    return Self.isTurnscope(absolute) ? .anotherCopy(target) : .taken
  }

  /// What a login shell runs for `turnscope`: a path, or how the shell describes an alias or function; nil for
  /// nothing, or a shell that didn't answer within a few seconds.
  private func lookUp() -> String? {
    // A TURNSCOPE_HOME run never starts a login shell: its link is judged by itself alone.
    if Env.isIsolated, home == Env.home.path { return nil }
    let marker = "__turnscope_lookup__"
    // A home folder other than the person's own (TURNSCOPE_HOME, tests) gets a shell that knows nothing else of
    // theirs: only that folder's startup files and the system's.
    let environment: [String: String]? =
      home == NSHomeDirectory()
      ? nil
      : ["HOME": home, "SHELL": shell, "USER": NSUserName(), "LOGNAME": NSUserName(), "TERM": "dumb",
         "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR": NSTemporaryDirectory()]
    guard
      let result = Subprocess.run(
        shell, ["-ilc", "printf '%s\\n' \(marker); command -v turnscope"], environment: environment,
        timeout: .seconds(5))
    else { return nil }
    let output = String(decoding: result.output, as: UTF8.self)
    guard let after = output.range(of: marker + "\n")?.upperBound else { return nil }
    let answer = output[after...].prefix { $0 != "\n" }.trimmingCharacters(in: .whitespaces)
    return answer.isEmpty ? nil : answer
  }

  private var canAddToPath: Bool {
    guard let path = startupFile?.0 else { return false }
    do { return try FileEdit.read(path).map { !Self.mentionsLocalBin($0) } ?? true } catch { return false }
  }

  private var startupFile: (String, String)? {
    let export = #"export PATH="$HOME/.local/bin:$PATH""#
    switch (shell as NSString).lastPathComponent {
    case "zsh": return (home + "/.zprofile", export)
    case "bash":
      // bash reads only the first of these that exists; creating .bash_profile beside a .profile would hide it.
      let files = [".bash_profile", ".bash_login", ".profile"].map { home + "/" + $0 }
      return (files.first { access($0, F_OK) == 0 } ?? files[0], export)
    case "fish": return (home + "/.config/fish/config.fish", "fish_add_path ~/.local/bin")
    default: return nil
    }
  }

  private static func mentionsLocalBin(_ bytes: [UInt8]) -> Bool {
    bytes.firstRange(of: Array(".local/bin".utf8)) != nil
  }

  private static func destination(of link: String) -> String? {
    try? FileManager.default.destinationOfSymbolicLink(atPath: link)
  }

  /// Whether `path` is, or was before it was deleted, the executable of a copy of Turnscope.
  static func isTurnscope(_ path: String) -> Bool {
    let resolved = realPath(path)
    let parts = (resolved ?? path).split(separator: "/")
    guard parts.count >= 4, parts.suffix(3).elementsEqual(["Contents", "MacOS", "Turnscope"]),
      parts[parts.count - 4].hasSuffix(".app")
    else { return false }
    guard resolved != nil else { return true }
    let plist = "/" + parts.dropLast(2).joined(separator: "/") + "/Info.plist"
    let info = NSDictionary(contentsOfFile: plist) as? [String: Any]
    return info?["CFBundleIdentifier"] as? String == Env.bundleID
  }
}
