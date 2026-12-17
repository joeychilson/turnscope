import Darwin
import Foundation

/// Runs a program to its end with a deadline. It gets no input, none of this process's open files (lock files stay
/// ours), and its own process group, so a timeout stops everything it started too. Blocks: call it off the main actor.
nonisolated enum Subprocess {
  struct Result {
    /// The exit code; -1 when a signal ended it.
    var status: Int32
    var output: [UInt8]
  }

  /// nil when it couldn't start, wrote more than 4 MB, or ran past `timeout`. `environment` defaults to this process's.
  static func run(_ path: String, _ arguments: [String], environment: [String: String]? = nil, timeout: Duration)
    -> Result?
  {
    var fds: [Int32] = [-1, -1]
    guard pipe(&fds) == 0 else { return nil }
    defer { close(fds[0]) }
    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
    posix_spawn_file_actions_adddup2(&actions, fds[1], 1)
    posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
    var attributes: posix_spawnattr_t?
    posix_spawnattr_init(&attributes)
    defer { posix_spawnattr_destroy(&attributes) }
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
    posix_spawnattr_setpgroup(&attributes, 0)
    let argv = ([path] + arguments).map { strdup($0) } + [nil]
    let envp = (environment ?? ProcessInfo.processInfo.environment).map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer { (argv + envp).forEach { free($0) } }
    var pid: pid_t = 0
    let spawned = posix_spawn(&pid, path, &actions, &attributes, argv, envp)
    close(fds[1])
    guard spawned == 0 else { return nil }

    let deadline = ContinuousClock.now + timeout
    var output: [UInt8] = []
    var chunk = [UInt8](repeating: 0, count: 1 << 14)
    var status: Int32 = 0
    var exited = false, ended = false
    while true {
      if !exited, waitpid(pid, &status, WNOHANG) == pid { exited = true }
      if exited && ended { break }
      let left = deadline - .now
      guard left > .zero, output.count <= 4 << 20 else {
        killpg(pid, SIGKILL)
        if !exited { waitpid(pid, &status, 0) }
        return nil
      }
      if ended {
        usleep(5_000)
        continue
      }
      // Once it has exited, take only what's already written: a daemon it started may hold the pipe open for good.
      var poller = pollfd(fd: fds[0], events: Int16(POLLIN), revents: 0)
      let wait: Int32 = exited ? 0 : max(Int32(min(left, .milliseconds(20)).components.attoseconds / 1_000_000_000_000_000), 1)
      guard poll(&poller, 1, wait) > 0 else {
        if exited { ended = true }
        continue
      }
      let n = chunk.withUnsafeMutableBytes { read(fds[0], $0.baseAddress, $0.count) }
      if n > 0 { output += chunk[..<n] } else if n == 0 || errno != EINTR { ended = true }
    }
    return Result(status: status & 0x7F == 0 ? status >> 8 & 0xFF : -1, output: output)
  }

  @concurrent static func output(_ path: String, _ arguments: [String], timeout: Duration = .seconds(5)) async -> Data? {
    guard let result = run(path, arguments, timeout: timeout), result.status == 0 else { return nil }
    return Data(result.output)
  }
}
