# Releasing Tokenglass

Releases are built, signed and notarized by GitHub Actions. No Mac needs the
signing certificate or the notary key. Installed copies update themselves from
GitHub Releases (see "How installed copies update" below).

## Making a release

1. Merge everything for the release into `main`.
2. From an up-to-date `main` checkout on any computer, run:

   ```sh
   scripts/release.sh 0.2.0
   ```

   It checks that the version looks like `1.2.3` and is newer than the last tag,
   that `main` has no uncommitted changes to tracked files and matches
   `origin/main`, then pushes the tag `v0.2.0`.
   Pushing that tag by hand does the same.
3. Open the **Release** run in the Actions tab and approve the `sign` job
   (Review deployments, then Approve). Only `v*` tags can use the `release`
   environment, and only its reviewer can approve it.
4. When the run finishes, the release has `Tokenglass-0.2.0.zip` and
   `Tokenglass-0.2.0.zip.sha256`, and installed copies pick up the update on
   their next check.

## What the workflow does

`.github/workflows/release.yml` has four jobs:

1. `verify` (no secrets) resolves the tag to a commit and stops unless the
   commit is in `main`'s history, `APPLE_TEAM_ID` is set, and the release does
   not already have its zip or checksum.
2. `build` (no secrets) builds the Release configuration unsigned with the
   tag's version and a build number counted from `main`'s commits, and uploads
   the app.
3. `sign` runs in the `release` environment, so it waits for approval. It:
   - imports the certificate into a temporary keychain;
   - signs the app with the hardened runtime and checks that every executable
     in it carries team `APPLE_TEAM_ID`;
   - notarizes with the App Store Connect key, staples and validates;
   - zips the app with `ditto`, writes `Tokenglass-<V>.zip.sha256` in
     `shasum -a 256` format, and checks the zip unpacks to exactly the app;
   - deletes the keychain and key files, even when a step fails.

   It runs only commands written in the workflow file, not repository scripts.
4. `publish` is the only job that can write to the repository. It checks that
   the tag still points at the verified commit and the checksum matches, then
   creates the release with both files. If the release already exists, it adds the files, and stops
   rather than replace an asset that is already there.

## How installed copies update

The app (release builds only) reads the redirect of
`https://github.com/ebrindley/Tokenglass/releases/latest` at launch and about
once a day, so the newest release must not be marked as a pre-release. For a
newer tag it downloads that release's zip and checksum and installs it only when
the checksum matches, the zip holds exactly `Tokenglass.app`, the bundle ID and
version are right and newer, and the signature satisfies the requirement for team
8W35935J3G. Then it swaps the bundle, checks the signature again and relaunches.
With "Install updates automatically" off, the menu shows "Update available"
instead. The code is in `Sources/TokenglassUpdater`.

## Retrying

- **A job failed:** fix the cause, then use Re-run failed jobs on the run.
  Re-running `sign` needs approval again.
- **The fix needs a code change:** a tag is fixed to its commit, so merge the
  fix and release a new version.
- **To publish a version again:** delete the release's zip and checksum (or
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

**Repository variable:** `APPLE_TEAM_ID`, the 10-character Team ID.

The Team ID is also fixed in `Sources/TokenglassUpdater/Version.swift`
(`ReleaseSource.teamID`): installed copies accept only updates signed by that
team, so a release signed by another team would never install.

## Updating pinned tools

The workflows pin XcodeGen by version and SHA-256 (`XCODEGEN_VERSION` and
`XCODEGEN_SHA256` in both `release.yml` and `test.yml`).
