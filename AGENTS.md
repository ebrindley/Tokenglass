# Agent instructions

## Writing

Applies to commits, pull requests, issues, release notes, documentation and code comments.

- Commit messages and pull request titles and bodies state what changed; include why only when needed to explain the change. Do not include review or check outcomes, evidence, verification commands or results, verification limitations, reviewer or model credits, rounds, verdicts, or process narration. Keep outcomes in their check and review records.
- Commit subject: imperative, under 72 characters, no trailing period. Add a body only for essential change details the subject cannot carry.
- Pull request title: leave room for GitHub's `(#<number>)` squash suffix so the final subject stays under 72 characters. Pull request body: describe the change and, when needed, why.
- Inspect the exact final subject and body before committing or merging.
- Documentation covers behavior, usage, limitations and recovery. Code comments explain intent or constraints the code does not show.
- Separate observed facts from inferences and proposals in documentation. Cite versions, files or sources when they help readers understand the guidance. State real uncertainty once.
- No filler, marketing, emoji, or summaries that restate the diff.
- No process narration. Name a tool or version only when the result depends on it.
- No AI attribution, "generated with" lines or co-author trailers. Keep upstream copyright, license and attribution notices.

## Landing

- Pull requests land only through `script/land <pr-number> <reviewed-head-sha>`: a squash merge whose subject is `<title> (#<number>)` and whose body is empty.
- `script/check-subject` enforces the subject rule; the Test workflow runs it on every pull request, and `main` requires that workflow's `tests` check.

## Cards

- Cards show each main limit, how much is used and when it resets, including 5-hour and monthly
  lines. Other details go under More.
- Add a line to the card only to explain a limit, a missing reading or something the user needs to do.

## Credentials

- Never print, log, commit or paste a token, API key, Keychain value or response body
  that could contain one. Probe output shows lengths and structure only.
- A token goes only to its own provider's host. Tokenglass never refreshes or writes a
  provider's credentials, and never reads Claude's sign-in: Claude usage comes from
  `claude -p /usage --output-format stream-json`, which Claude Code answers itself. Never run
  `claude -p` with another prompt or an unknown slash command; that becomes a paid model request.
- Tokenglass never runs `opencode`: any OpenCode server it starts, `--standalone` included, runs the
  user's automations and can renew the sign-in. OpenCode Go usage comes from OpenCode's database,
  opened read-only, and a sign-in within OpenCode's 5-minute renewal window is never sent.
- Test fixtures are redacted copies of real responses: replace emails, account and user
  IDs with placeholders before committing.
- Run `gitleaks git --redact .` before pushing.

## Updates and releases

- Tokenglass updates itself from GitHub Releases through `Sources/TokenglassUpdater`. Do not
  add Sparkle or another update framework; that was tried and removed.
- Releases are built, signed and notarized only by `.github/workflows/release.yml` from a `v*`
  tag. No Mac holds the signing certificate or notary key. See docs/RELEASING.md.
- The updater trusts a release only through its checksum, its contents, its bundle ID and version,
  and the code requirement for team 8W35935J3G. Keep all of those checks when changing it.
