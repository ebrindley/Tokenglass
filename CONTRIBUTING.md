# Contributing to Tokenglass

## Issues are welcome

Report bugs and request features through
[GitHub Issues](https://github.com/ebrindley/Tokenglass/issues). A bug report needs:

- the provider (Claude, Codex, Antigravity, Cursor) or the part of the app affected
- what you expected, ideally what the provider's own page or CLI shows
- what Tokenglass showed instead, with the exact message
- the Tokenglass version, macOS version and chip, and the provider CLI version

Never paste tokens, API keys, Keychain contents or files from `~/.claude`,
`~/.codex` or `~/.cursor`. Redact private paths and email addresses.

Claude Code's `/usage` output and Cursor's dashboard calls are not stable interfaces. When a
provider changes them, a card can break until Tokenglass is updated.

## Pull requests are not accepted

External pull requests are not accepted. Tokenglass has a single maintainer and
reads sign-in tokens for four services, so every change needs careful review of
where those tokens go. That does not scale to outside contributions. This is not
a judgment of any contribution.

If you want a change:

- **Open an issue** that describes the problem and the change you suggest.
- **Fork the repository** and maintain your own version, as the MIT license
  permits.

## Security issues

Do not open a public issue for a vulnerability. Use the
[private security advisory form](https://github.com/ebrindley/Tokenglass/security/advisories/new);
see [SECURITY.md](SECURITY.md).
