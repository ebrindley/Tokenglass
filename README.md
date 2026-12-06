# Tokenglass

A macOS menu bar app that shows how much AI subscription usage you have left:
Claude, Codex (ChatGPT plan), Antigravity and Cursor. The menu bar shows the logo of the plan
closest to its limit and what it has left, turning orange when low and red when out.

Tokenglass only reads. It installs nothing into the tools it watches.

## Sources

| Card | Usage | Plan |
|---|---|---|
| Claude | `claude -p /usage` (Claude Code's own command, run with `--safe-mode`; Tokenglass never reads Claude's sign-in) | `~/.claude.json` |
| Codex | `codex app-server` (`account/read`, `account/rateLimits/read`) | same call |
| Antigravity | `agy usage --json` (the agy CLI's own sign-in) | user status Antigravity caches in its settings database |
| Cursor | Cursor's dashboard service, signed in with the Cursor CLI's Keychain items | `cursor-agent about`, else the same service |

Claude Code's `/usage` text and Cursor's calls are not stable interfaces and may change.
Tokenglass reads the `/usage` text strictly: a line it does not understand fails the reading.
`/usage` is a local command that costs nothing. If a run ever shows signs of reaching the model,
Tokenglass stops running it until Claude Code or Tokenglass is updated, and the card says
"Claude Code's /usage changed; update Tokenglass". If three runs in a row show neither a local
answer nor a model request (a timeout, unreadable output, missing counters), it pauses for a day,
since Claude Code may only have been offline. Around the time Claude Code renews its own sign-in
(10 minutes before it expires until an hour after) Tokenglass does not run it and keeps the last reading.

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

Cursor's sign-in is read with `/usr/bin/security`, the tool its CLI uses to store it, so no Keychain
prompt appears. If that read fails, the card offers "Allow access", which is the only path that can
show a macOS prompt. Claude needs no Keychain access.

## Release

Push a `v*` tag (`scripts/release.sh <version>`) and approve the signing job in
GitHub Actions. See [docs/RELEASING.md](docs/RELEASING.md).

## Contributing

Issues are welcome; pull requests are not accepted. See [CONTRIBUTING.md](CONTRIBUTING.md)
and [SECURITY.md](SECURITY.md). MIT licensed.
