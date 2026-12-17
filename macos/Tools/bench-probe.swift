// The bench's hands and eyes on one running copy, by pid (never another app):
//   bench-probe click <pid>        presses its menu bar item through Accessibility; prints the uptime just before
//   bench-probe key <pid> <key>…   posts keys to it alone (up down return esc cmd-, …); prints the uptime before the last
//   bench-probe usage <pid>        prints its CPU seconds, footprint and peak (bytes), wakeups and idle wakeups
// Uptimes are seconds on the clock the app's `TURNSCOPE_BENCH` lines use.
import ApplicationServices
import Foundation

let arguments = CommandLine.arguments
guard arguments.count > 2, let pid = pid_t(arguments[2]) else {
  FileHandle.standardError.write(Data("usage: bench-probe click|key|usage <pid> [key…]\n".utf8))
  exit(2)
}

func uptime() -> String { String(format: "%.6f", ProcessInfo.processInfo.systemUptime) }

switch arguments[1] {
case "click":
  let app = AXUIElementCreateApplication(pid)
  var bar: AnyObject?, items: AnyObject?
  guard AXUIElementCopyAttributeValue(app, kAXExtrasMenuBarAttribute as CFString, &bar) == .success,
    let bar, CFGetTypeID(bar) == AXUIElementGetTypeID(),
    AXUIElementCopyAttributeValue(bar as! AXUIElement, kAXChildrenAttribute as CFString, &items) == .success,
    let item = (items as? [AXUIElement])?.first
  else {
    FileHandle.standardError.write(Data("bench-probe: no menu bar item (is Accessibility allowed?)\n".utf8))
    exit(1)
  }
  print(uptime())
  exit(AXUIElementPerformAction(item, kAXPressAction as CFString) == .success ? 0 : 1)

case "key":
  let codes: [String: CGKeyCode] = ["up": 126, "down": 125, "tab": 48, "return": 36, "space": 49, "esc": 53, ",": 43]
  let source = CGEventSource(stateID: .privateState)
  // Made up front: the first event takes tens of milliseconds to make, which isn't the app's time.
  let presses = arguments.dropFirst(3).map { spec in
    let command = spec.hasPrefix("cmd-")
    guard let code = codes[command ? String(spec.dropFirst(4)) : spec] else {
      FileHandle.standardError.write(Data("bench-probe: unknown key \(spec)\n".utf8))
      exit(2)
    }
    return [true, false].compactMap { down in
      let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
      // Set on every event: the source would carry ⌘ on to the keys after a ⌘ one.
      event?.flags = command ? .maskCommand : []
      return event
    }
  }
  for (index, press) in presses.enumerated() {
    if index == presses.count - 1 { print(uptime()) }
    for event in press {
      event.postToPid(pid)
      usleep(20_000)
    }
    usleep(150_000)
  }

case "usage":
  var info = rusage_info_v4()
  let status = withUnsafeMutablePointer(to: &info) {
    $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
  }
  guard status == 0 else { exit(1) }
  // CPU times come in Mach ticks.
  var timebase = mach_timebase_info_data_t()
  mach_timebase_info(&timebase)
  let cpu = Double(info.ri_user_time + info.ri_system_time) * Double(timebase.numer) / Double(timebase.denom) / 1e9
  // Wakeups: every one, then those that woke an idle CPU package (Activity Monitor's "Idle Wake Ups").
  print(String(format: "%.4f", cpu), info.ri_phys_footprint, info.ri_lifetime_max_phys_footprint,
        info.ri_interrupt_wkups, info.ri_pkg_idle_wkups)

default:
  exit(2)
}
