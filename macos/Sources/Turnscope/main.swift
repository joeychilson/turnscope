import Foundation

#if DEBUG
if let fixed = ProcessInfo.processInfo.environment["TURNSCOPE_NOW"] {
  guard Env.isIsolated, Env.fixedNow != nil else {
    let problem = Env.isIsolated ? "isn't an ISO 8601 time (\(fixed))" : "needs TURNSCOPE_HOME"
    FileHandle.standardError.write(Data("turnscope: TURNSCOPE_NOW \(problem)\n".utf8))
    exit(2)
  }
}
#endif

let arguments = Array(CommandLine.arguments.dropFirst())
// Started as the app bundle's own executable with no arguments, it's the menu bar app; otherwise the command.
// Keep the command path free of AppKit/SwiftUI so CLI and MCP invocations stay fast and headless.
if arguments.isEmpty, URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent == "Turnscope" {
  AppDelegate.run()
  exit(0)
}
exit(await Command.run(arguments))
