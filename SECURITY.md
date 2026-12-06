# Security policy

## Reporting a vulnerability

Report vulnerabilities privately through the
[security advisory form](https://github.com/ebrindley/Tokenglass/security/advisories/new),
not as a public issue. If the form is unavailable, open a public issue that only
asks for a private channel, with no details.

Only the latest release is supported.

## What Tokenglass does with your sign-ins

Tokenglass reads the sign-ins the providers' own tools already keep on your Mac.
It never asks for a password or key, and it stores nothing of its own.

| Provider | What it reads | Where the token goes |
|---|---|---|
| Claude | Claude Code's Keychain item | `api.anthropic.com` only |
| Codex | nothing directly; runs `codex app-server` | the Codex CLI talks to OpenAI itself |
| Antigravity | nothing directly; runs `agy usage --json` | the agy CLI talks to Google itself |
| Cursor | the Cursor CLI's Keychain items | `api2.cursor.sh` only |

Tokens are held in memory only. Tokenglass never refreshes Claude's token (Claude
Code's refresh tokens are single-use, so a refresh would sign Claude Code out),
never writes to the providers' files or Keychain items, and never logs a token or
a response body.

## Updates

Releases are signed with a Developer ID and notarized by Apple. Sparkle installs
an update only when its EdDSA signature matches the public key built into the
app, and the update feed is served over HTTPS from GitHub Releases.

## What counts as a vulnerability

- a token sent anywhere other than its own provider, or written to disk or logs
- Tokenglass changing a provider's files, settings or Keychain items
- an update installed without a valid signature
- a way for another local app to obtain a token through Tokenglass

A wrong reading, a card that breaks after a provider changes its API, a crash or
a failed update is a bug: open an issue.
