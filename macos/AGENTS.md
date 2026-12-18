# Turnscope for macOS

## External contracts

- **Credential isolation:** Agent logins read from this Mac must never be logged, persisted in Turnscope's state or
  diagnostics, or sent anywhere except the provider host that issued them (no redirects, cookies, or caching).
- **Non-destructive agent config edits:** Enabling or disabling the `limits` MCP tool edits live user configs for Claude
  Code, Codex, OpenCode, Pi, and Antigravity (including JSONC comments, formatting, and symlinks). Never rewrite them
  through a destructive JSON/TOML serializer; turning the tool off must restore the original file byte-for-byte.
- **Claude rate-limit budget:** Claude's usage endpoint has a tight per-account rate limit shared with live Claude Code
  sessions. Never poll more than once per account every 5 minutes across the app, CLI, and MCP server.
- **Installed-user continuity:** Existing installs rely on bundle ID `com.joeychilson.turnscope`, Sparkle feed
  `https://turnscope.app/appcast.xml`, the pinned EdDSA public key (`SUPublicEDKey` in `.mise/tasks/build`), the
  `turnscope` / `--json` / `diag` / `mcp` CLI entrypoints on the app bundle executable (referenced by agents' MCP
  configs and `~/.local/bin/turnscope`), and safe upgrades of `~/Library/Application Support/Turnscope/state.json`
  without overwriting a newer schema.

## Operational hazards

- **Always isolate local runs with `TURNSCOPE_HOME=<dir>`:** Without `TURNSCOPE_HOME`, the built app or CLI reads real
  Keychain/agent logins and writes the real state file and real agent configs. Use `mise run dev` for a throwaway home
  with sample state.
- **Automate UI by PID, never by name:** A live installed copy of Turnscope may be running on the Mac. Target a dev
  instance by PID only—never by app name or global keystrokes.
- **Run tests in debug only:** Use `mise run verify`. `swift test -c release` executes `main.swift` instead of the test
  suite.
