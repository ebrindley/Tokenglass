# Releasing Tokenglass

Releases are built, signed and notarized by GitHub Actions. No Mac needs the
signing certificate, the notary key or Sparkle's private key.

## Making a release

1. Merge everything for the release into `main`.
2. From an up-to-date `main` checkout on any computer, run:

   ```sh
   scripts/release.sh 0.2.0
   ```

   It checks that the version looks like `1.2.3` and is newer than the last tag,
   that `main` is clean and matches `origin/main`, then pushes the tag `v0.2.0`.
   Pushing that tag by hand does the same.
3. Open the **Release** run in the Actions tab and approve the `sign` job
   (Review deployments, then Approve). Only `v*` tags can use the `release`
   environment, and only its reviewer can approve it.
4. When the run finishes, the release has `Tokenglass-0.2.0.zip` and
   `appcast.xml`, and installed copies pick up the update on their next check.

## What the workflow does

`.github/workflows/release.yml` has four jobs:

1. `verify` (no secrets) resolves the tag to a commit and stops unless the
   commit is in `main`'s history, `APPLE_TEAM_ID` is set, and the release does
   not already have its zip or `appcast.xml`.
2. `build` (no secrets) builds the Release configuration unsigned with the
   tag's version and a build number counted from `main`'s commits, checks the
   embedded Sparkle version, and uploads the app.
3. `sign` runs in the `release` environment, so it waits for approval. It:
   - imports the certificate into a temporary keychain;
   - signs Sparkle's Installer and Downloader XPC services, Autoupdate,
     Updater.app and the framework, then the app, with the hardened runtime, and
     checks that every executable carries team `APPLE_TEAM_ID`;
   - notarizes with the App Store Connect key, staples and validates;
   - zips the app with `ditto`;
   - downloads the previous release's `appcast.xml` and runs Sparkle's
     `generate_appcast`, with the private key passed on stdin, so the feed keeps
     earlier versions and the new entry carries an EdDSA signature;
   - deletes the keychain and key files, even when a step fails.

   It runs only commands written in the workflow file, not repository scripts.
4. `publish` is the only job that can write to the repository. It checks that
   the tag still points at the verified commit, then creates the release with
   both files. If the release already exists, it adds the files, and stops
   rather than replace an asset that is already there.

The app checks
`https://github.com/ebrindley/Tokenglass/releases/latest/download/appcast.xml`,
so the newest release must not be marked as a pre-release.

## Retrying

- **A job failed:** fix the cause, then use Re-run failed jobs on the run.
  Re-running `sign` needs approval again.
- **The fix needs a code change:** a tag is fixed to its commit, so merge the
  fix and release a new version.
- **To publish a version again:** delete the release's zip and `appcast.xml` (or
  the whole release), then run the **Release** workflow by hand (Run workflow)
  with the tag.
- **Notarization was rejected:** the failed `sign` log includes Apple's
  notarization log.

## One-time setup

Done once per repository. These live only in GitHub.

**`release` environment** (Settings, Environments):

- required reviewer: the maintainer, with self-review allowed
- deployment tags: `v*` only

**Secrets in the `release` environment:**

| Secret | Contents |
|---|---|
| `DEVELOPER_ID_P12_BASE64` | base64 of a `.p12` export of the "Developer ID Application" certificate with its private key |
| `DEVELOPER_ID_P12_PASSWORD` | the password of that `.p12` |
| `NOTARY_KEY_P8_BASE64` | base64 of an App Store Connect Team API key (`.p8`, Developer role) |
| `NOTARY_KEY_ID` | that key's ID |
| `NOTARY_ISSUER_ID` | the issuer ID shown with App Store Connect keys |
| `SPARKLE_ED_PRIVATE_KEY` | Sparkle's private EdDSA key, from `generate_keys -x` |

**Repository variable:** `APPLE_TEAM_ID`, the 10-character Team ID.

`SPARKLE_ED_PRIVATE_KEY` must match `SUPublicEDKey` in `project.yml`. Keep a
backup of it outside GitHub: installed copies accept only updates signed with
it, so losing it strands them on their current version.

To store it from the Mac that holds it, using the `generate_keys` tool in
Sparkle's release download or in Xcode's package checkout:

```sh
generate_keys -x "$TMPDIR/sparkle.key"
gh secret set SPARKLE_ED_PRIVATE_KEY --env release -R ebrindley/Tokenglass < "$TMPDIR/sparkle.key"
rm "$TMPDIR/sparkle.key"
```

## Updating pinned tools

The workflows pin XcodeGen and Sparkle's command-line tools by version and
SHA-256. When Sparkle is updated, change `exactVersion` in `project.yml` and
`SPARKLE_VERSION` and `SPARKLE_SHA256` in `release.yml` together; the build job
stops if they differ.
