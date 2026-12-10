import Darwin
import Foundation

/// Where Turnscope reads and writes. `TURNSCOPE_HOME=<dir>` makes that folder stand in for the home folder and keeps the
/// keychain and this Mac's processes out of reach, so nothing run that way can touch real logins, configs or state.
nonisolated enum Env {
  static let version = "0.1.0"
  static let bundleID = "com.joeychilson.turnscope"

  static let isolatedHome: String? = ProcessInfo.processInfo.environment["TURNSCOPE_HOME"].flatMap { $0.isEmpty ? nil : $0 }
  static var isIsolated: Bool { isolatedHome != nil }

  static let home = URL(fileURLWithPath: isolatedHome ?? NSHomeDirectory(), isDirectory: true)
  static let support = home.appending(path: "Library/Application Support/Turnscope", directoryHint: .isDirectory)

  static func path(_ relative: String) -> URL { home.appending(path: relative) }

  /// A path outside the home folder (`/Applications/…`), moved under the stand-in home when isolated.
  static func system(_ absolute: String) -> URL {
    isolatedHome.map { URL(fileURLWithPath: $0).appending(path: absolute) } ?? URL(fileURLWithPath: absolute)
  }

  /// This copy's executable, with links resolved: what agents' configs and the `turnscope` link point at.
  static let executable: URL = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
    .resolvingSymlinksInPath()

  /// The current time. A DEBUG build honours `TURNSCOPE_NOW=<ISO 8601>`, which freezes the clock and with it the world
  /// (no scans, no requests), so a sample state renders the same every time. `main` refuses it without
  /// `TURNSCOPE_HOME`, so a frozen picture never mixes with real logins.
  static func now() -> Date { fixedNow ?? Date() }

  #if DEBUG
  static let fixedNow: Date? = ProcessInfo.processInfo.environment["TURNSCOPE_NOW"]
    .flatMap { try? Date($0, strategy: .iso8601) }
  #else
  static let fixedNow: Date? = nil
  #endif

  static func tilde(_ url: URL) -> String {
    let home = home.path
    return url.path.hasPrefix(home + "/") ? "~" + url.path.dropFirst(home.count) : url.path
  }
}

/// A file's identity and modification time: re-read something only when its stamp changed.
nonisolated struct FileStamp: Equatable, Sendable {
  let modified: Double
  private let size: Int64
  private let inode: UInt64

  init?(_ url: URL) {
    var info = stat()
    guard stat(url.path, &info) == 0 else { return nil }
    modified = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
    size = info.st_size
    inode = info.st_ino
  }

  static func exists(_ url: URL) -> Bool { FileStamp(url) != nil }
}

/// A line on stderr in DEBUG builds: what an isolated run would have done to the system, so the path can be proven.
nonisolated func debugLog(_ line: @autoclosure () -> String) {
  #if DEBUG
  FileHandle.standardError.write(Data("turnscope: \(line())\n".utf8))
  #endif
}
