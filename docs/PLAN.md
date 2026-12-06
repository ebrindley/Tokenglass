# Tokenglass: macOS menu bar AI usage tracker (plan v6, final, 2026-12-05)

Name: Tokenglass (an hourglass whose sand is your tokens). Private app on own Macs (macOS 27,
Xcode 27); not App Store. Name collision noted: replikduplik/tokenglass (Claude-only menu bar
app, Homebrew cask) and fredarcito/tokenglass (npm). Own bundle ID (distinct from theirs);
never install their cask. Rename only if this is ever published.

## Goal
Show remaining subscription usage for Claude, Codex (ChatGPT plan), Antigravity (agy) and
Cursor in a menu bar app; warn in the icon when low, alert more prominently when out;
everything configurable with sensible defaults; easy to add providers.

## Owner decisions (do not relitigate; flag only concrete defects)
- Build our own app; CodexBar rejected.
- Live numbers matter more than a small terms risk: the Claude usage endpoint and Cursor's
  internal calls are ON by default.
- No dependencies on other tools' configuration: Tokenglass installs nothing into Claude Code, agy,
  the plugin or any status line. It only reads.
- One account per provider: the default sign-in of each tool.
- One refresh default for every provider: 5 min + on menu open.
- Card layout: product name as the title, plan name underneath, for every provider.
- No VoiceOver state announcements; the status item gets a fixed accessibility label only.
- Updates come straight from GitHub Releases through the in-app updater (the
  `TokenglassUpdater` module, modelled on Agent Guard's), not Sparkle or any other update
  framework. Releases are built, signed and notarized in GitHub Actions.
- Cursor CLI and app are frozen on the last Cursor-branded releases (auto-update off).
- Provider logos are used to identify each provider (common practice): Claude orange starburst,
  OpenAI blossom for Codex, Gemini sparkle for Antigravity, Cursor cube for Cursor.
- Dock icon shown by default (setting to go menu-bar-only).

## Sources
| Card title | Usage source | Plan name (subtitle), verified on this Mac 2026-12-05 |
|---|---|---|
| Claude | `claude -p /usage --safe-mode --no-session-persistence --output-format json` (Claude Code's own local command; no Keychain, no network from Tokenglass). | `~/.claude.json` -> `oauthAccount.planDisplayName` ("Ultra" -> "Claude Ultra"); `organizationRateLimitTier` ("default_claude_max_20x") as detail. |
| Codex | `codex app-server` over stdio: `account/read`, `account/rateLimits/read`. Codex owns token renewal. | Same `account/read` call: `account.planType` ("pro" -> "ChatGPT Pro"). |
| Antigravity | Antigravity's local language server (`RetrieveUserQuotaSummary`) while the app or agy CLI runs. Local only: no Google endpoints, no Google login. | Live: local `GetUserStatus` -> userTier name. Offline: the app's cached user status in `~/Library/Application Support/Antigravity IDE/User/globalStorage/state.vscdb`, key `antigravityUnifiedStateSync.userStatus` (base64 protobuf; userTier id "g1-pro-tier", name "Google AI Pro"). Read-only SQLite, skip token fields. |
| Cursor | Cursor API key -> `auth/exchange_user_api_key` -> `GetCurrentPeriodUsage`, `GetPlanInfo`, `GetHardLimit` on `api2.cursor.sh`. Isolated in one file. | `GetPlanInfo.planName`; offline fallback: Cursor's `state.vscdb` key `cursorAuth/stripeMembershipType` ("pro" -> "Cursor Pro"). |

If no source reports the plan, the subtitle line is left blank (no placeholder text). The plan
line is never guessed from limits. Show the plan's observed time only in the expanded card.

Layout (owner decision): every number is the share used, and bars fill toward the limit, as
Claude, Cursor and most meters show it. The weekly limit is the bar and the card's headline
number, with its reset as time left then day and time ("Resets in 6d 2h (Sat 4:59 PM PST)").
Claude, Codex and agy share "Weekly limit" bars (agy's named after its groups, "Gemini Models")
with a "5h limit" line ("5h limit 13% used · resets in 11m (2:15 PM PST)") that still colours the
card; Cursor keeps "Cursor Models" and "Other Models". Claude's "Fable" bar sits under its weekly
bar, never colours the card, and is drawn light; Fable's share of the week (Fable can use up to
50% of the weekly limit) is the light start of the weekly bar, and Fable's label reads
"Fable (up to 50% of weekly)", both as on Anthropic's page.
Bars use each vendor's colours from its usage page (owner decision): the first bar the main
colour, later bars the second. Claude blue and Fable light blue, Cursor steel blue and grey,
Antigravity green and a lighter green, Codex near-black (near-white in dark mode), each with a
deeper (light mode) or brighter (dark mode) shade under Increase Contrast, on a near-white track
in light mode. Orange (low) and red (out) bars still override, and every warning also carries a
symbol (orange triangle, red cross) with its text kept in the normal colour, so it never rests on
colour alone (Apple's HIG). When a 5h limit runs out, the headline names it ("5h limit
reached"). Under More (owner decision; hidden when it would be empty): Codex's available limit
resets and credit balance, Claude's usage-credits spend, Cursor's on-demand spend and each
model's tokens and share of its group, each only when reported. Show only
windows the source reports (Codex Pro has no 5-hour window).

Codex pool: covers Codex and ChatGPT Work today; if the reported December merge adds chat, the
card already reflects it because the numbers come from the same pool.

## Provider details
- Claude: `claude -p /usage` text (see "Claude through `/usage`" below): lines
  `<label>: <N>% used · resets <when>`, labels "Current week (all models)" -> "Weekly, all models",
  "Current session" -> "5-hour". A sign-in problem shows "Run claude auth login".
- Codex: `codex app-server --listen stdio://`, newline JSON, initialize -> initialized, then
  `account/read {refreshToken:false}` and `account/rateLimits/read`; prefer `rateLimitsByLimitId`;
  `usedPercent` may exceed 100 (clamp for display); `resetsAt` epoch seconds. Process kept alive,
  idle-reaped.
- Antigravity: buckets with `remaining_fraction` or `remaining_amount`, reset time, disabled flag;
  skip disabled buckets. When neither the app nor the CLI runs, last reading shown as stale.
- Cursor: POST `{}` to `https://api2.cursor.sh/auth/exchange_user_api_key` with the API key as
  bearer returns an accessToken (verified in cursor-agent 2026.12.04 bundle; verify live in
  milestone 2). Connect protocol, `Connect-Protocol-Version: 1`. Units: spendLimitUsage cents;
  GetHardLimit.hardLimit dollars; billingCycleEnd epoch ms (prefer the usage response's).
  Tolerate GetHardLimit/GetPlanInfo failures.

## States
- Low: the lowest window at or below 20% remaining (configurable).
- Out only on confirmed blocking: Codex `ordinaryUsageAllowed == false`, `spendControlReached` or
  `rateLimitReachedType`; Cursor included usage gone AND on-demand disabled or capped; Claude/agy
  window at 100% or limit reached. Cursor included gone with on-demand headroom = Low, labelled
  "Included usage used up". Unknown on-demand state says so instead of guessing.
- Also: signed out, no data, stale, error. Worst state across providers drives the icon.

## Model
UsageWindow { id, pool?, label, remaining 0...1?, resetsAt?, limitReached }
Observation { providerID, planName?, observedAt, windows }
ProviderState: ok | low | out | signedOut | noData | stale | error

## Refresh
Every provider: 5 min + on menu open (60 s cooldown; a reading under 2 min old is not read
again), configurable per provider. Scheduled refreshes pause while the screen is locked; unlock
and wake trigger one refresh. Coalesced single-flight per provider; exponential backoff to 30 min
on errors; honour 429/Retry-After. Stale after 3 missed intervals, even a reading that said "out".
Cursor's plan name (`cursor-agent about`, a Node process) is read again only when the billing
cycle or the included amount changes, on sign-out, or on a manual refresh. Codex's app-server is
killed 2 s after SIGTERM if it ignores it; Cursor's calls have a 30 s total limit.

## UI
- Menu bar (one template NSImage, monochrome): an hourglass whose top sand level follows the
  provider with the least left. Low: top nearly empty + that provider's logo glyph and optional
  % ("12%"). Out: hourglass tipped on its side + logo glyph + time to reset ("42m"). Needs
  sign-in: key badge. Fixed accessibility label.
- Dock (shown by default, color): hourglass with one sand lane per provider, each lane's logo at
  its base; lane colour green / amber (low) / red (out). Badge = shortest time to reset of any
  provider that is out ("42m"). Redrawn via NSApp.dockTile when numbers change; static icon
  when the app is not running. "Show in Dock" setting (off = menu bar only, LSUIElement-style
  via activation policy).
- Popover (MenuBarExtra .window): header (overall state, "updated 1m ago", refresh button). One
  card per provider:
  ```
  [OpenAI logo] Codex           38% used
                ChatGPT Pro
  Weekly   ██████░░░░   resets in 3d 4h
  ▸ more windows
  ```
  Logo + product name as title, plan name under it (blank if unknown), then the main bar (used % and reset
  countdown), expandable extra windows, observed time, and a one-line fix when something is wrong
  ("Run claude auth login", "Allow access", "Add Cursor API key"). Footer: Settings,
  Quit. Used % throughout.
- Refresh on popover open via window-key notification (not onAppear).
- Settings: General (launch at login via SMAppService with real status and "Approve in Login
  Items" when it requires approval; icon style; % text), Providers (detected tools, enable
  toggles, refresh interval, Cursor API key field, Test now), Alerts (low threshold 20%;
  notifications opt-in: out + weekly low; once per window). Open with NSApp.activate first.
- Keychain: background reads use kSecUseAuthenticationUIFail; the card's "Allow access" button
  does the one interactive read. Sign dev builds consistently so Always Allow sticks.

## Build
Swift package QuotaKit (models, providers, scheduler, alerts; fixture tests per provider) + thin
SwiftUI app. Swift 6 strict concurrency. Provider logos as vector assets (full colour for
cards and Dock, monochrome template variants for the menu bar). NSStatusItem fallback if MenuBarExtra icon control falls
short. LSUIElement. Developer ID, hardened runtime, notarized. Not sandboxed.

## Cut from v1
Multiple accounts per provider, status-line feeds and wrappers, declarative JSON providers,
command providers, 95% critical state, per-window thresholds, local-log cost estimates.

## Milestones
1. QuotaKit + Codex + Claude (usage and plan name) + popover cards + menu bar hourglass
   states + dynamic Dock icon.
   Plan readers for all four providers (all sources verified locally).
2. Antigravity local service (verify discovery and live GetUserStatus first), Cursor (verify API-key
   exchange live first), notifications, Settings.
3. Polish: named profiles, release signing.

## History
- v4: Codex (gpt-6.2-astra high) and agy (gemini-4-neon-high) review; their accepted fixes are
  folded in above.
- v5: status-line feeds dropped; one account per provider; 5 min everywhere; product title with
  plan name underneath on every card; plan sources verified for all four (blank if missing).
- v6: name Tokenglass; hourglass menu bar icon; dynamic Dock icon on by default; provider logos.

## Changes made while building (2026-12-05)

- The Cursor sign-in is read through `/usr/bin/security`, the tool its CLI stores it with, so no
  Keychain prompt appears. "Allow access" remains only as a fallback.
- Antigravity usage comes from `agy usage --json` (run with `--log-file /dev/null`), which works
  without the Antigravity app open. The plan still comes from Antigravity's cached user status.
- Cursor needs no API key setup: the Cursor CLI's stored API key is exchanged for a short-lived
  token, with the CLI's current token as the fallback. Plan from `GetPlanInfo`.
- The menu bar uses NSStatusItem and NSPopover; SwiftUI's MenuBarExtra looped on a custom image.
- Icons (owner decision): the menu bar shows the tightest provider's logo and its percent used
  (orange when low, red with the reset countdown when out). The Dock icon was removed; the app
  is menu-bar only, with a static hourglass as its Finder icon.
- Updates (owner decision, 2026-12-06): the app updates itself from GitHub Releases, checking at
  launch and about daily, and installs automatically unless that setting is off. A release is
  installed only after its SHA-256, contents, bundle ID, version and Developer ID signature (team
  8W35935J3G) all check out. Sparkle was tried first and removed; do not reintroduce it.

## Claude through `/usage` (2026-12-06)

- Decision: Claude usage comes from Claude Code's own `/usage` command, run headless with
  `--safe-mode --no-session-persistence`. Tokenglass no longer reads Claude's Keychain item or calls
  `api.anthropic.com/api/oauth/usage`, and Claude never needs "Allow access".
- There is no fallback to the old path, by design: a second path that reads the token is the thing
  this change removes.
- `/usage` is a local command (no turns, no cost). In `-p` mode an unknown slash command goes to the
  model, so a run is accepted only when it proves it was local (`local_command` "usage", zero turns,
  cost and tokens). Anything else stops the command for that Claude Code version and the card says
  "Claude Code's /usage changed; update Tokenglass".
- The output is plain text, parsed strictly; the "What's contributing" section is ignored. Reset
  times are read in the zone `/usage` names and dropped (window kept) when they cannot be placed.
- Tokenglass does not run Claude Code from 10 minutes before its sign-in expires
  (`credential_expires_at`) until 60 minutes after, so it cannot race Claude Code's own renewal.
- Shared process runner: children run in their own process group, are ended with SIGTERM then
  SIGKILL after 2 s, and output is capped at 1 MiB without waiting on a pipe a descendant holds.

## Next: app icon and provider order (owner decisions, 2026-12-06)

- App icon (owner decision): the "big flat coins" Token Hourglass. A glass hourglass with
  brushed-gold caps on a midnight-blue tile; its sand is flat coins carrying the Claude, Gemini
  and OpenAI marks (Claude terracotta, Gemini blue, OpenAI black), a Claude coin falling through
  the neck. Source: `design/AppIcon.svg`. Build the `AppIcon` set (16 to 1024 px, 1x and 2x)
  from it, tuning the 16 and 32 px sizes for a clear hourglass silhouette (those use the simpler
  `design/AppIcon-small.svg`). Regenerate the PNGs with `swift scripts/render-app-icon.swift`. The vendors' brand guidelines generally do not allow
  their marks in another product's icon; if one objects, ship the same design with plain coins.
  The name stays Tokenglass.
- Provider order: Settings > Providers is one list that can be dragged to reorder, each row
  keeping its show/hide toggle. The cards follow that order; the default is Claude, Codex,
  Antigravity, Cursor. It is stored as provider IDs in UserDefaults (`providerOrder`); an
  unknown or repeated ID is ignored and a provider missing from the list is added at the end
  in default order. The order changes only where cards appear; the menu bar still follows the
  provider closest to its limit (a full tie goes to the earlier default provider), and
  notifications are unchanged.
