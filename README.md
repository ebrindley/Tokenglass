# Tokenglass

A macOS menu bar app that shows how much AI subscription usage you have left:
Claude, Codex (ChatGPT plan), Antigravity and Cursor. The menu bar shows the logo of the plan
closest to its limit and what it has left, turning orange when low and red when out.

Tokenglass only reads. It installs nothing into the tools it watches.

## Sources

| Card | Usage | Plan |
|---|---|---|
| Claude | `api.anthropic.com/api/oauth/usage` with Claude Code's existing sign-in (Keychain, read-only, never refreshed) | `~/.claude.json` |
| Codex | `codex app-server` (`account/read`, `account/rateLimits/read`) | same call |
| Antigravity | `agy usage --json` (the agy CLI's own sign-in) | user status Antigravity caches in its settings database |
| Cursor | Cursor's dashboard service, signed in with the Cursor CLI's Keychain items | same service |

Claude's usage endpoint and Cursor's calls are not public APIs and may change.

A provider is shown when the command-line tool Tokenglass reads through is installed:
`claude`; `codex` (or the Codex desktop app, which bundles one); `agy`; `cursor-agent` (or an
`agent` that is Cursor's). Tokenglass looks in `~/.npm-global/bin`, `/opt/homebrew/bin`,
`/usr/local/bin`, `~/.local/bin`, `~/.bun/bin`, `~/.volta/bin` and `~/.cargo/bin`. A desktop app
alone is not enough, except Codex's. With nothing installed the menu links to each tool's
download page, or to its command-line setup when its desktop app is already here. Tokenglass
never signs in for you: a signed-out card shows the command to run in Terminal, with a Copy button.

## Install

Download the latest `Tokenglass-<version>.zip` from
[Releases](https://github.com/ebrindley/Tokenglass/releases), unzip it and move Tokenglass to
Applications. Releases are signed with a Developer ID and notarized. The app updates itself
from GitHub Releases, installing new versions automatically unless you turn that off in
Settings, Updates.

## Build

Requires Xcode 27 and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
xcodegen generate
xcodebuild -project Tokenglass.xcodeproj -scheme Tokenglass -configuration Debug -derivedDataPath build/DerivedData build
open build/DerivedData/Build/Products/Debug/Tokenglass.app
swift test            # TokenglassKit unit tests
swift run tgprobe codex   # print one provider's reading (claude, codex, antigravity, cursor)
```

Claude's and Cursor's sign-ins are read with `/usr/bin/security`, the tool their CLIs use to
store them, so no Keychain prompt appears. If that read fails, the card offers "Allow access", which is the
only path that can show a macOS prompt.

## Release

Push a `v*` tag (`scripts/release.sh <version>`) and approve the signing job in
GitHub Actions. See [docs/RELEASING.md](docs/RELEASING.md).

## Contributing

Issues are welcome; pull requests are not accepted. See [CONTRIBUTING.md](CONTRIBUTING.md)
and [SECURITY.md](SECURITY.md). MIT licensed.
