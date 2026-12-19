#!/bin/zsh
# Builds Lantern for other Macs: archives it, signs it with the Developer ID
# certificate, has Apple notarise it, makes build/release/Lantern-<version>.dmg
# and the Sparkle appcast.xml for it, and with --publish puts both on a GitHub
# release so installed copies offer the update.
#
# Signing uses Xcode's cloud-managed Developer ID certificate for team
# 2R53HYKRFR (Xcode must be signed in to an account on that team). One-off
# setup on the building Mac: notary credentials in the Keychain:
#       xcrun notarytool store-credentials lantern-notary --apple-id <id> --team-id 2R53HYKRFR
#     (it asks for an app-specific password from account.apple.com).
#   and Sparkle's EdDSA private key in the Keychain (see docs/DEVELOPING.md ›
#   Releasing; import a backup with generate_keys -f <file>).
#
# Usage: scripts/release.sh [--publish]
#   NOTARY_PROFILE overrides the Keychain profile name; LANTERN_REPO the GitHub
#   repository the releases go to (it must be public for Sparkle to download).
set -euo pipefail
cd "$(dirname "$0")/.."

PUBLISH=0
[[ "${1:-}" == "--publish" ]] && PUBLISH=1
PROFILE="${NOTARY_PROFILE:-lantern-notary}"
REPO="${LANTERN_REPO:-howardgrigg/lantern}"
OUT=build/release
ARCHIVE="$OUT/Lantern.xcarchive"
SPM=build/spm
SPARKLE_BIN="$SPM/artifacts/sparkle/Sparkle/bin"
rm -rf "$OUT" && mkdir -p "$OUT"

step() { print -P "\n%B==> $1%b" }
setting() { sed -n "s/^ *$1: *\"\{0,1\}\([^\"]*\)\"\{0,1\}$/\1/p" project.yml | head -1 }

step "Checking"
xcrun notarytool history --keychain-profile "$PROFILE" >/dev/null 2>&1 \
  || { print "No notary credentials named '$PROFILE'. Run: xcrun notarytool store-credentials $PROFILE --apple-id <id> --team-id 2R53HYKRFR"; exit 1; }
[[ -n "$(setting SPARKLE_PUBLIC_KEY)" ]] \
  || { print "SPARKLE_PUBLIC_KEY is empty in project.yml, so the build couldn't check updates. See docs/DEVELOPING.md › Releasing."; exit 1; }
if (( PUBLISH )); then
  gh auth status >/dev/null 2>&1 || { print "gh isn't signed in (gh auth login)."; exit 1; }
fi
# Sparkle compares CFBundleVersion, so every release needs a higher build number.
BUILD=$(setting CURRENT_PROJECT_VERSION)
LIVE_BUILD=$(curl -fsSL "$(setting SPARKLE_FEED_URL)" 2>/dev/null | sed -n 's/.*<sparkle:version>\([0-9.]*\)<.*/\1/p' | head -1 || true)
if [[ -n "$LIVE_BUILD" ]] && ! [[ "$BUILD" -gt "$LIVE_BUILD" ]]; then
  print "CURRENT_PROJECT_VERSION is $BUILD but the published release is build $LIVE_BUILD. Bump it in project.yml."
  exit 1
fi

step "Generating the project and running the tests"
xcodegen generate -q
(cd LanternKit && swift test -q)

step "Archiving"
xcodebuild -project Lantern.xcodeproj -scheme Lantern -configuration Release \
  -archivePath "$ARCHIVE" -clonedSourcePackagesDirPath "$SPM" -allowProvisioningUpdates archive -quiet

step "Signing with Developer ID"
cat > "$OUT/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>developer-id</string>
  <key>signingStyle</key><string>automatic</string>
  <key>teamID</key><string>2R53HYKRFR</string>
</dict></plist>
PLIST
xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$OUT" \
  -exportOptionsPlist "$OUT/ExportOptions.plist" -allowProvisioningUpdates -quiet
APP="$OUT/Lantern.app"
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
codesign --verify --deep --strict --verbose=2 "$APP"
codesign -dvv "$APP" 2>&1 | grep -E "^Authority=Developer ID Application|^TeamIdentifier"

step "Notarising the app"
ditto -c -k --keepParent "$APP" "$OUT/Lantern.zip"
xcrun notarytool submit "$OUT/Lantern.zip" --keychain-profile "$PROFILE" --wait
xcrun stapler staple "$APP"
rm "$OUT/Lantern.zip"

step "Making the disk image"
DMG="$OUT/Lantern-$VERSION.dmg"
STAGE="$OUT/dmg"
mkdir -p "$STAGE" && cp -R "$APP" "$STAGE/" && ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "Lantern $VERSION" -srcfolder "$STAGE" -format UDZO -quiet "$DMG"
rm -rf "$STAGE"
# Xcode's cloud-managed certificate can't sign files outside Xcode, so the
# disk image is only signed when the certificate is in the Keychain. The app
# inside is signed either way, and the stapled notarisation is what Gatekeeper
# checks.
IDENTITY=$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application:[^"]*\)".*/\1/p' | head -1)
[[ -n "$IDENTITY" ]] && codesign --sign "$IDENTITY" --timestamp "$DMG"
xcrun notarytool submit "$DMG" --keychain-profile "$PROFILE" --wait
xcrun stapler staple "$DMG"

step "Checking Gatekeeper accepts it"
spctl --assess --type execute --verbose=2 "$APP"
xcrun stapler validate "$DMG"

step "Writing the Sparkle appcast"
# Signs the disk image with the EdDSA key from the Keychain. The appcast only
# lists this release: Sparkle just needs the newest one.
UPDATES="$OUT/updates"
mkdir -p "$UPDATES" && cp "$DMG" "$UPDATES/"
TAG="v$VERSION"
"$SPARKLE_BIN/generate_appcast" \
  --download-url-prefix "https://github.com/$REPO/releases/download/$TAG/" \
  --link "https://github.com/$REPO/releases/tag/$TAG" \
  -o "$OUT/appcast.xml" "$UPDATES"
rm -rf "$UPDATES"
grep -q "sparkle:edSignature" "$OUT/appcast.xml" || { print "The appcast isn't signed: is the Sparkle key in this Mac's Keychain?"; exit 1; }

if (( PUBLISH )); then
  step "Publishing $TAG to github.com/$REPO"
  gh release create "$TAG" "$DMG" "$OUT/appcast.xml" --repo "$REPO" --title "Lantern $VERSION" --generate-notes
  print -P "\n%BPublished.%b Installed copies will offer $VERSION within a day (or at Check for Updates…)."
else
  print -P "\n%BDone:%b $DMG and $OUT/appcast.xml"
  print "To ship it: scripts/release.sh --publish, or attach both files to a new release tagged $TAG on github.com/$REPO."
fi
