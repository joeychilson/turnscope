# Turnscope

[![CI](https://github.com/joeychilson/turnscope/actions/workflows/ci.yml/badge.svg)](https://github.com/joeychilson/turnscope/actions/workflows/ci.yml)

A macOS menu bar app that shows what's left on your AI subscriptions: Claude, ChatGPT, Google AI, OpenCode Go and
OpenRouter.

It finds the logins your coding agents already have (Claude Code, Codex, OpenCode, Pi, Antigravity), reads each
account's limits from its provider, and tells you which ones are in use, running low, out, or ready. Nothing to sign
in to, and no logins ever leave your Mac except to the provider that issued them.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/screenshots/panel-dark.png">
  <img src=".github/screenshots/panel-light.png" width="380" alt="Turnscope's panel: Claude Max in use at 18% and running out in about 45 minutes, with Google AI, ChatGPT, OpenCode Go and OpenRouter below">
</picture>

## Install

Requires macOS 26. Download [Turnscope.dmg](https://turnscope.app/download/macos), open it and drag Turnscope to
Applications. It keeps itself up to date.

## The command and the limits tool

The same app is also a command (Settings › Agents › Install):

```
turnscope            every account's limits, as text
turnscope --json     the same as JSON, for scripts
turnscope diag       diagnostics for a bug report (no logins, emails or keys)
turnscope mcp        an MCP server with one read-only tool, limits
```

Turn the limits tool on for an agent in Settings › Agents, and the agent can check what's left before long work.

## Building

Needs Xcode 26 and [mise](https://mise.jdx.dev). The Mac app is in `macos/`; run these from there.

```
mise run verify     # zero-warning build and tests in an isolated home
mise run build      # build/Turnscope.app
mise run dev        # run on a sample state in a throwaway home
mise run bench      # open latency, key to frame, idle CPU and memory of a release build
mise run release    # build, sign, notarize, publish macos-v<version> on GitHub and update turnscope.app
```

Use `mise run dev` (or set `TURNSCOPE_HOME=<dir>`) when running locally: without `TURNSCOPE_HOME`, the binary reads
real agent logins and writes your real state file and agent configs.

`site/` is turnscope.app: `mise run verify` checks the download redirect and Sparkle feed, and `mise run release`
deploys what's committed to Railway.

## License

[MIT](LICENSE). Third-party notices are in [THIRD_PARTY.md](THIRD_PARTY.md).
