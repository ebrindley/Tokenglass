# Agent instructions

## Writing

Applies to commits, pull requests, issues, release notes, documentation and code comments.

- Commit messages and pull request titles state what changed; include why only when
  needed. No review or test outcomes, verification commands, credits or process narration.
- Commit subject: imperative, under 72 characters, no trailing period. Add a body only
  for essential details the subject cannot carry.
- Pull request title: leave room for GitHub's `(#<number>)` squash suffix so the final
  subject stays under 72 characters.
- Code comments state intent or constraints the code does not show.

## Credentials

- Never print, log, commit or paste a token, API key, Keychain value or response body
  that could contain one. Probe output shows lengths and structure only.
- A token goes only to its own provider's host. Tokenglass never refreshes or writes a
  provider's credentials.
- Test fixtures are redacted copies of real responses: replace emails, account and user
  IDs with placeholders before committing.
- Run `gitleaks git --redact .` before pushing. Sparkle's public update key in
  `project.yml` is marked `gitleaks:allow` because it is public by design.
