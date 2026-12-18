# Turnscope

`macos/` (the Mac app, `turnscope` CLI, and `limits` MCP server) and `site/` (`turnscope.app`, static files on Railway)
ship independently, with their own `.mise/` tasks run from inside each folder. Read `macos/AGENTS.md` before building
or running `macos/`.

## External contracts

- **Published downloads and updates:** Installed macOS copies depend on `https://turnscope.app/download/<platform>`
  (`site/public/_redirects`, used by the site and by 0.1.x copies bridging into Sparkle) and
  `https://turnscope.app/appcast.xml` (Sparkle 2 feed for 0.2+). Both must point at an exact platform-tagged GitHub
  release asset (`…/releases/download/<platform>-v<version>/<file>`), never GitHub's shared `/releases/latest`. Only
  that platform's `mise run release` updates them, after GitHub serves the files.
- **Release tags:** All platforms release from this repository under `<platform>-v<version>` tags (e.g., `macos-v0.2.0`).
- **Whole-site deploys:** Deploying `site/` replaces everything served at `turnscope.app`, including `_redirects` and
  `appcast.xml`. Never drop or overwrite those files when changing or rebuilding the site.
- **Unproxied DNS:** `turnscope.app` stays on Cloudflare as **DNS only** (unproxied). Railway sends long `s-maxage`
  headers, so proxying through Cloudflare would cache stale updates, redirects, and site files for up to a year.
