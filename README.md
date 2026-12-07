# Tokenglass

A macOS menu bar app that shows how much of your AI subscription limits you have used:
Claude, Codex (ChatGPT plan), Antigravity and Cursor. The menu bar shows the logo of the plan
closest to its limit and how much of it is used, turning orange when low and red when out.

<img src="docs/screenshot.png" width="356" alt="The Tokenglass panel under its menu bar item, with usage cards for Claude, Codex, Antigravity and Cursor">

Tokenglass only reads. It installs nothing into the tools it watches.

Requires macOS 15 or later, on Apple silicon or Intel.

## Sources

| Card | Usage | Plan |
|---|---|---|
| Claude | `claude -p /usage` (Claude Code's own command, run with `--safe-mode`; Tokenglass never reads Claude's sign-in) | `~/.claude.json` |
| Codex | `codex app-server` (`account/read`, `account/rateLimits/read`) | same call |
| Antigravity | `agy usage --json` (the agy CLI's own sign-in) | user status Antigravity caches in its settings database |
| Cursor | Cursor's dashboard service, signed in with the Cursor CLI's Keychain items | `cursor-agent about`, else the same service |

Claude Code's `/usage` and Cursor's calls are not stable interfaces and may change.
Tokenglass runs `/usage` with `--output-format stream-json`, which carries the structured usage
report Anthropic documents for the Agent SDK (`SDKUsageReport`): each limit as Anthropic sends it,
with exact reset times, and usage-credits spend when credits are on. A limit on one model, such as
Fable, is shown under its bar and never makes the whole card low or out. A Claude Code that sends no
report is read from the `/usage` text instead, strictly: a line it does not understand fails the reading.

`/usage` is a local command that costs nothing. Tokenglass stops running it when it sees any sign of
a model request (tokens, cost, time spent calling the API, a reply from a real model), until Claude
Code or Tokenglass is updated, and the card says "Claude Code's /usage changed; update Tokenglass".
If a future Claude Code sent `/usage` to the model, that first request would go out before
Tokenglass could see it; the stop keeps it from repeating. Three runs within 24 hours that show
neither a local answer nor a model request (a timeout, cut-off or unreadable output, missing
counters) pause it for a day, since Claude Code may only have been offline. Around the time Claude Code renews its own sign-in
(10 minutes before it expires until an hour after) Tokenglass does not run it and keeps the last reading.

A provider is shown when the command-line tool Tokenglass reads through is installed:
`claude`; `codex` (or the Codex desktop app in an Applications folder, which bundles one); `agy`; `cursor-agent` (or an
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

Download Tokenglass only from its GitHub Releases page.

## Privacy

Tokenglass runs on your Mac and has no account, server, analytics or telemetry. It reads only
what the Sources table lists, and keeps its settings in its own preferences. It connects to
`api2.cursor.sh` for Cursor's usage, sending the same client headers as the Cursor CLI's `/usage`
screen (User-Agent `connect-es/1.6.1`, `x-cursor-client-type: cli`, `x-ghost-mode: true` and the
rest), and to `github.com` to check for updates, downloading them
from `release-assets.githubusercontent.com`, where GitHub serves release files. The Claude,
Codex and agy tools it runs connect wherever they are configured to. See
[SECURITY.md](SECURITY.md) for how it handles sign-ins.

## Uninstall

Quit Tokenglass from its menu, move it from Applications to the Trash, and remove its settings
with `defaults delete com.ebrindley.Tokenglass`. If it was set to open at login and still
appears in System Settings, General, Login Items, remove it there.

## Build

Requires Xcode 26 or later and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
xcodegen generate
xcodebuild -project Tokenglass.xcodeproj -scheme Tokenglass -configuration Debug -derivedDataPath build/DerivedData build
open build/DerivedData/Build/Products/Debug/Tokenglass.app
swift test            # TokenglassKit unit tests
swift run tgprobe codex   # print one provider's reading (claude, codex, antigravity, cursor)
```

Cursor's sign-in is read with `/usr/bin/security`, the tool its CLI uses to store it, so normally no Keychain
prompt appears. If that read fails, the card offers "Allow access", which asks through a macOS
prompt. Claude needs no Keychain access.

## Release

Push a `v*` tag (`scripts/release.sh <version>`) and approve the signing job in
GitHub Actions. See [docs/RELEASING.md](docs/RELEASING.md).

## Contributing

Issues are welcome; pull requests are not accepted. See [CONTRIBUTING.md](CONTRIBUTING.md)
and [SECURITY.md](SECURITY.md). MIT licensed.

## Trademarks

Tokenglass is an independent project, not affiliated with or endorsed by Anthropic, OpenAI,
Google or Anysphere (Cursor). Claude, Codex, ChatGPT, Gemini, Antigravity and Cursor are
trademarks of their owners. Their names and logos, including those on the app icon, appear
only to identify the providers Tokenglass reads.
The MIT license covers Tokenglass's own code and artwork, not those logos.
