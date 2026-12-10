# Turnscope for macOS

## Invariants

- One binary, three roles: it's the app only when launched as `Turnscope` with no arguments; any argument (or a
  `turnscope` link) makes it the command. `main.swift` decides; keep the command path free of AppKit/SwiftUI work.
- Functional core: `State` (persisted, no secrets) → `Snapshot(of:at:)` (pure) → `Wording` (every string). The Engine
  only schedules and runs the reducers in `Engine/Reducers.swift`. Rules belong in Snapshot/Pace/Reducers, words in
  `Rules/Wording.swift`, never in views.
- A closed panel costs nothing: `PanelModel` mirrors the engine only while the panel is open. Never read
  `engine.snapshot` from a view body (it changes every clock minute).
- Keys, pointer and VoiceOver share one highlight: a page lists its items in order in `PanelModel.items(on:)`; that
  list is the only source of truth for what's on a page.

## Trust boundaries

- A login's secret is a `Secret`: it never prints, encodes or logs, and only `Request.send` puts it in a header, for
  its own issuer's host (no redirects, no cookies, no cache). Keep it that way; never add a `description` that leaks.
- Agents' configs are edited as text with a data-level proof (`System/`): turning the limits tool off must restore
  the file byte for byte. Never rewrite a config through a JSON/TOML serializer.
- Claude's usage endpoint has a small per-account budget shared with Claude Code itself: at most one read per account
  every 5 minutes, across the app, the command and the limits tool (`Schedule.floor`).

## Running it safely

- `TURNSCOPE_HOME=<dir>` makes that folder the home: no keychain, no process table, no login item, no notifications.
  Always set it when running the app or the command during development; `TURNSCOPE_NOW=<ISO 8601>` (DEBUG) freezes
  the world for captures, and `<binary> debug-sample [full|empty|checking]` writes a sample state.
- Without `TURNSCOPE_HOME` the binary reads real logins and writes the real state file and agent configs.
- Drive the app by pid, never by name: `tell (first process whose unix id is <pid>) to click menu bar item 1 of menu
  bar 1`, and post keys with `CGEvent.postToPid`. `osascript keystroke` types into whatever app is in front.

## Verification

- `mise run verify`: zero-warning build + tests, under 10 s. `mise run test-full` adds the slow `hdiutil` tests
  (`TURNSCOPE_SLOW_TESTS=1`).
- `mise run bench`: open latency, key-to-frame, idle CPU and wakeups, and memory of a release build. It puts the panel
  on screen, so run it while nobody is using the Mac. Its isolated home has no processes, keychain or network, so its
  idle figures are a floor: real idle is a real copy's, read by pid with `build/bench-probe usage <pid>`.
- Tests run in debug only (`swift test -c release` runs `main.swift` instead).
