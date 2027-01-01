# Tokenglass

<img src="docs/screenshot.png" width="320" align="right" alt="The Tokenglass panel under its menu bar item, with usage cards for Claude, Codex, Antigravity, Cursor and OpenCode">

A macOS menu bar app that shows how much of your AI plan limits you have used, for Claude, Codex
(ChatGPT plan), Antigravity, GitHub Copilot, OpenCode Go, Cursor and Grok Build. The menu bar shows
the logo of the plan furthest into its weekly limit and how much of it is used. The number turns amber at
75% used (you can change this in Settings) and red at 90%. Each limit notifies you at 90% and
again when it is reached. A plan's 5-hour or monthly limit takes the place of its weekly one
once it turns amber and is further along. Monthly-only plans, including Cursor, Copilot and some
Grok plans, lead only once they turn amber or when no weekly plan has a current reading.

Click the top of a card to open that provider's usage page or dashboard. Antigravity's card opens its
desktop app, if that is installed.

Tokenglass only reads. It uses your own tools and sign-ins to check your usage with each service
directly. It installs nothing into those tools and never signs in for you.

A provider appears once its command-line tool is installed. If you're signed out, its card shows how
to sign in again. Drag providers in Settings to reorder the cards. New providers follow your saved order.

Claude needs Claude Code 2.1.273 or later.

GitHub Copilot needs an installed [Copilot CLI](https://docs.github.com/en/copilot/how-tos/copilot-cli/set-up-copilot-cli/install-copilot-cli).
Sign in with `copilot login`. The card shows the remaining quota as percent used for premium
interactions, chat and completions when reported. Unlimited features appear under More.
Request counts are not converted into AI credits.

Grok Build works with the legacy Grok CLI 1.x from 1.0.45 and the [unified CLI 2.x](https://docs.grok.com/build/whats-new).
Sign in with `grok login`. The card shows the plan allowance and its next reset when reported.
Some 1.x versions omit the percentage when a period starts. Like Grok, Tokenglass shows 0% used
for a current weekly or monthly allowance with no usage amounts. While running, Tokenglass keeps
a higher reading for the same period. An inferred zero never clears a saved warning. When the
period is unclear, Tokenglass leaves the percentage blank.
Using all the included allowance may still leave paid usage available.
If you also have the legacy Cursor CLI, the two cards read their respective tools independently.
You can hide either card in Settings.

Requires macOS 15 or later, on Apple silicon or Intel.

### Install

Download the latest `Tokenglass-<version>.zip` from
[Releases](https://github.com/ebrindley/Tokenglass/releases), unzip it and move Tokenglass to
Applications. Releases are signed with a Developer ID and notarized. The app updates itself
from GitHub Releases, installing new versions automatically unless you turn that off in
Settings, Updates.

Download Tokenglass only from its GitHub Releases page.

### Privacy

Tokenglass has no account, server, analytics or telemetry, and keeps its settings on your Mac. It
connects only to the AI services you use and to GitHub for updates. See [SECURITY.md](SECURITY.md)
for how it handles sign-ins.

### Uninstall

Quit Tokenglass from its menu, move it from Applications to the Trash, and remove its settings
with `defaults delete com.ebrindley.Tokenglass`. If it was set to open at login and still
appears in System Settings, General, Login Items, remove it there.

### Build

Requires Xcode 26 or later and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
xcodegen generate
xcodebuild -project Tokenglass.xcodeproj -scheme Tokenglass -configuration Debug -derivedDataPath build/DerivedData build
open build/DerivedData/Build/Products/Debug/Tokenglass.app
swift test            # TokenglassKit unit tests
swift run tgprobe codex   # choose claude, codex, antigravity, cursor, opencode, copilot or grok
```

### Release

Push a `v*` tag (`scripts/release.sh <version>`) and approve the signing job in
GitHub Actions. See [docs/RELEASING.md](docs/RELEASING.md).

### Contributing

Issues are welcome; pull requests are not accepted. See [CONTRIBUTING.md](CONTRIBUTING.md)
and [SECURITY.md](SECURITY.md). MIT licensed.

### Trademarks

Tokenglass is an independent project, not affiliated with or endorsed by Anthropic, OpenAI,
Google, Anysphere (Cursor), Anomaly (OpenCode), GitHub or xAI. Claude, Codex, ChatGPT, Gemini,
Antigravity, Cursor, OpenCode, GitHub Copilot and Grok Build are trademarks of their owners.
Their names and logos, including those on the app icon, appear only to identify the providers
Tokenglass reads.
The MIT license covers Tokenglass's own code and artwork, not those logos.
The full-colour Gemini and monochrome Grok marks are adapted from
[LobeHub Icons](https://github.com/lobehub/lobe-icons) (MIT, Copyright (c) 2023 LobeHub).
Their notices are in the SVG files.
The GitHub Copilot mark is from [Simple Icons](https://github.com/simple-icons/simple-icons/blob/develop/icons/githubcopilot.svg) (CC0).
