#!/bin/zsh
# Builds, signs, notarizes and publishes a release: scripts/release.sh 0.2.0
#
# Needs, once per Mac:
#   - a "Developer ID Application" certificate in the login Keychain
#   - notary credentials: xcrun notarytool store-credentials tokenglass-notary
#   - Sparkle's signing key in the Keychain (generate_keys); back it up, a lost key
#     means installed copies can no longer verify updates
#   - gh signed in
set -euo pipefail

version=${1:?usage: scripts/release.sh <version>}
tag="v$version"
repo=ebrindley/Tokenglass
notary_profile=tokenglass-notary
root=${0:A:h:h}
cd "$root"

[[ -z "$(git status --porcelain)" ]] || { echo "Commit or set aside changes first." >&2; exit 1; }
git rev-parse -q --verify "refs/tags/$tag" >/dev/null && { echo "$tag already exists." >&2; exit 1; }

identity=$(security find-identity -v -p codesigning | grep -o '"Developer ID Application: [^"]*"' | head -1 | tr -d '"')
[[ -n "$identity" ]] || { echo "No Developer ID Application certificate found." >&2; exit 1; }
team=${identity##*\(}; team=${team%\)}
build_number=$(git rev-list --count HEAD)

work=$(mktemp -d "/tmp/tokenglass-release.XXXXXX")
echo "Working in $work"

xcodegen generate
xcodebuild -project Tokenglass.xcodeproj -scheme Tokenglass -configuration Release \
    -derivedDataPath build/DerivedData -archivePath "$work/Tokenglass.xcarchive" archive \
    MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION="$build_number" DEVELOPMENT_TEAM="$team"

cat > "$work/export.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>developer-id</string>
  <key>signingStyle</key><string>manual</string>
  <key>signingCertificate</key><string>Developer ID Application</string>
  <key>teamID</key><string>$team</string>
</dict></plist>
EOF
xcodebuild -exportArchive -archivePath "$work/Tokenglass.xcarchive" \
    -exportOptionsPlist "$work/export.plist" -exportPath "$work/export"

app="$work/export/Tokenglass.app"
codesign --verify --deep --strict "$app"

ditto -c -k --keepParent "$app" "$work/notarize.zip"
xcrun notarytool submit "$work/notarize.zip" --keychain-profile "$notary_profile" --wait
xcrun stapler staple "$app"
spctl --assess --type execute "$app"

mkdir "$work/dist"
zip="$work/dist/Tokenglass-$version.zip"
ditto -c -k --keepParent "$app" "$zip"

sparkle_bin=build/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin
"$sparkle_bin/generate_appcast" --download-url-prefix "https://github.com/$repo/releases/download/$tag/" "$work/dist"

git tag "$tag"
git push origin "$tag"
gh release create "$tag" "$zip" "$work/dist/appcast.xml" --repo "$repo" --title "Tokenglass $version" --generate-notes

echo "Published $tag. Build files are in $work"
