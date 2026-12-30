# Security policy

## Reporting a vulnerability

Report vulnerabilities privately through the
[security advisory form](https://github.com/ebrindley/Tokenglass/security/advisories/new),
not as a public issue. If the form is unavailable, open a public issue that only
asks for a private channel, with no details.

Only the latest release is supported.

## What Tokenglass does with your sign-ins

For Claude, Codex, Antigravity, GitHub Copilot and Grok Build, Tokenglass runs each tool's own
command and never reads its sign-in. For Cursor and OpenCode, it reads the sign-in that tool
already keeps on your Mac and uses it only to check your usage with that service. It never asks
for a password or key, and it stores nothing of its own.

| Provider | What it reads or runs | Where the sign-in goes |
|---|---|---|
| Claude | the plan name in `~/.claude.json`; runs `claude -p /usage --safe-mode --no-session-persistence --output-format stream-json --verbose` | Claude Code talks to Anthropic itself |
| Codex | runs `codex app-server` from the CLI, or from the Codex desktop app in an Applications folder | the Codex CLI talks to the service it is configured for |
| Antigravity | the user status Antigravity caches in its settings database, opened read-only; runs `agy usage --json` | the agy CLI talks to Google itself |
| Cursor | the Cursor CLI's sign-in in the Keychain; runs nothing | Cursor only |
| OpenCode | OpenCode's sign-in in its database, opened read-only; runs nothing | OpenCode only |
| GitHub Copilot | runs the installed `copilot` CLI in headless mode over standard input and output | Copilot CLI uses its own sign-in or a GitHub CLI sign-in |
| Grok Build | checks `grok --version`, then asks `grok agent --no-leader stdio` for billing on 1.x or runs `grok usage --json` on 2.x | Grok CLI uses its own sign-in and, on 2.x, its background service |

Tokenglass asks Copilot CLI for sign-in status and [account quota](https://docs.github.com/en/copilot/how-tos/copilot-sdk/features/usage-and-billing).
It starts no chat, passes no API keys and disables automatic CLI updates. It never invokes
`gh copilot`, which can install the tool.

On Grok 1.x, Tokenglass requires at least 1.0.45 because earlier builds can prune old sessions
at startup. It starts the CLI in an empty temporary directory with automatic updates and
automatic worktree collection disabled. It sends only the Agent Client Protocol initialization
and billing requests. Grok can still perform its own startup maintenance and renew its sign-in.
After a slow response or timeout, Tokenglass leaves the CLI up to 20 extra seconds to finish
that work. Neither version needs a chat, a prompt or a session ID. Tokenglass never reads
Grok session history or browser cookies, changes CLI channels or signs the user in.

Sign-ins are held in memory only. Tokenglass never reads Claude's sign-in and never
refreshes it: Claude Code owns both, and its refresh tokens are single-use, so a refresh
by anyone else would sign Claude Code out. Tokenglass runs `/usage` with a minimal
environment (no API keys or config overrides) in an empty temporary directory, and stays
out of Claude Code's way around its own renewal. `--safe-mode` does not disable hooks that an
organization manages (Anthropic documents this), so on a managed Mac an administrator's hooks may
run with each refresh. It never renews Cursor's or OpenCode's sign-in, never writes to the
providers' files or Keychain items, and never logs a sign-in or a response body.

## Updates

Releases are built, signed with a Developer ID and notarized in GitHub Actions. The app checks
`https://github.com/ebrindley/Tokenglass/releases/latest` over HTTPS at launch and about once a
day. It installs a release only when all of these hold:

1. the zip matches the SHA-256 in the release's `.zip.sha256` file;
2. the zip unpacks to exactly `Tokenglass.app`;
3. the app's bundle ID is `com.ebrindley.Tokenglass` and its version is newer than the running one;
4. it is signed with the team's Developer ID certificate, which only the release workflow can use:
   `anchor apple generic and identifier "com.ebrindley.Tokenglass" and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "8W35935J3G"`.

The signature is checked again after the new copy is in place, and the old copy is put back if
that check fails. If the old copy cannot be put back, the error names the folder where it was kept. If Tokenglass's folder is not writable, it reports that rather than asking for
a password.

## What counts as a vulnerability

- a token sent anywhere other than its own provider, or written to disk or logs
- Tokenglass changing a provider's files, settings or Keychain items
- an update installed without passing every check above
- a way for another local app to obtain a token through Tokenglass

A wrong reading, a card that breaks after a provider changes its API, a crash or
a failed update is a bug: open an issue.
