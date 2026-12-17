# Turnscope

Each top-level folder is one thing that ships, with its own toolchain, `.mise/` tasks (run them from inside the
folder) and `AGENTS.md`. Folders share no code.

- `macos/`: the Mac app, which is also the `turnscope` command and the MCP limits tool. Read `macos/AGENTS.md` before
  building or running it: without `TURNSCOPE_HOME` it works on the real logins, state file and agent configs.
- `site/`: turnscope.app, static files on Railway.

## Contracts

- `turnscope.app/download/<platform>` (`site/public/_redirects`) is where the page's download goes (and how 0.1.x
  copies bridge into Sparkle): `…/releases/download/<platform>-v<version>/<file>`. `turnscope.app/appcast.xml` is the
  Sparkle 2 feed for macOS auto-updates. Never point either at GitHub's "latest", which every platform shares. Only
  that platform's `mise run release` moves them, once GitHub serves the files.
- Releases are tagged `<platform>-v<version>` in one GitHub repository.
- A deploy of `site/` replaces everything turnscope.app serves, and only a committed `site/` deploys.
- DNS stays on Cloudflare, and the turnscope.app record is DNS only: proxied, Cloudflare would keep old files for a year,
  because Railway sends `s-maxage`.
