# Turnscope

[![CI](https://github.com/joeychilson/turnscope/actions/workflows/ci.yml/badge.svg)](https://github.com/joeychilson/turnscope/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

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
mise run verify     # build and fast tests
mise run build      # build/Turnscope.app
mise run dev        # run it on a sample state, in a throwaway home
mise run test-full  # every test, the slow disk-image ones too
mise run bench      # open latency, key to frame, idle CPU and memory of a release build
mise run release    # signed, notarized and stapled build/release/Turnscope.dmg (DEVELOPER_ID, NOTARY_PROFILE)
mise run publish    # that image as GitHub release macos-v<version>, then turnscope.app/download/macos points at it
                    # (GH_TOKEN, TURNSCOPE_REPO, CLOUDFLARE_API_TOKEN)
```

`site/` is turnscope.app: `mise run deploy` there puts what's committed live (CLOUDFLARE_API_TOKEN).

## License

[MIT](LICENSE)
