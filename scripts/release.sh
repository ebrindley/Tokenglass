#!/bin/zsh
# Tags main for a release: scripts/release.sh 0.2.0
# Pushing the tag starts the Release workflow, which waits for approval before signing.
# See docs/RELEASING.md.
set -euo pipefail

version=${1:?usage: scripts/release.sh <version, such as 0.2.0>}
[[ $version =~ '^[0-9]+\.[0-9]+\.[0-9]+$' ]] || { echo "Versions look like 1.2.3." >&2; exit 1; }
tag="v$version"
cd "${0:A:h:h}"

git fetch --quiet --tags origin main
[[ $(git rev-parse --abbrev-ref HEAD) == main ]] || { echo "Switch to main first." >&2; exit 1; }
# The tag is built from the commit on GitHub, so untracked files here cannot reach the release.
[[ -z "$(git status --porcelain --untracked-files=no)" ]] || { echo "Commit or set aside changes first." >&2; exit 1; }
[[ $(git rev-parse HEAD) == $(git rev-parse origin/main) ]] || { echo "main differs from origin/main; pull or push first." >&2; exit 1; }
if git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then echo "$tag already exists." >&2; exit 1; fi

latest=$(git tag --list 'v*' --sort=-v:refname | head -1)
if [[ -n $latest && $(printf '%s\n%s\n' "${latest#v}" "$version" | sort -V | tail -1) != "$version" ]]; then
  echo "$version is not newer than $latest." >&2
  exit 1
fi

git tag -a "$tag" -m "Tokenglass $version"
git push origin "$tag"
echo "Pushed $tag. Approve the sign job at https://github.com/ebrindley/Tokenglass/actions"
