#!/bin/zsh
# Builds Lantern for other Macs: archives it, signs it with the Developer ID
# certificate, has Apple notarise it, makes build/release/Lantern-<version>.dmg
# and the Sparkle appcast.xml for it, and with --publish puts both on a GitHub
# release so installed copies offer the update.
#
# Signing and notarising both use the account Xcode is signed in to (Settings ›
# Accounts, on team 2R53HYKRFR): Xcode's cloud-managed Developer ID certificate,
# and Xcode's own upload to the notary service, as the Organizer does. No
# notarytool credentials or app-specific password needed. One-off setup on the
# building Mac: Sparkle's EdDSA private key in the Keychain (see
# docs/DEVELOPING.md › Releasing; import a backup with generate_keys -f <file>).
#
# Usage: scripts/release.sh [--publish]
#   LANTERN_REPO sets the GitHub repository the releases go to (it must be
#   public for Sparkle to download).
set -euo pipefail
cd "$(dirname "$0")/.."

PUBLISH=0
[[ "${1:-}" == "--publish" ]] && PUBLISH=1
REPO="${LANTERN_REPO:-howardgrigg/lantern}"
OUT=build/release
ARCHIVE="$OUT/Lantern.xcarchive"
SPM=build/spm
SPARKLE_BIN="$SPM/artifacts/sparkle/Sparkle/bin"
rm -rf "$OUT" && mkdir -p "$OUT"

step() { print -P "\n%B==> $1%b" }
setting() { sed -n "s/^ *$1: *\"\{0,1\}\([^\"]*\)\"\{0,1\}$/\1/p" project.yml | head -1 }

step "Checking"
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

step "Signing with Developer ID and sending it to Apple to notarise"
# destination=upload: Xcode signs the export and submits it to the notary
# service with its own sign-in, like Distribute App › Direct Distribution.
cat > "$OUT/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>developer-id</string>
  <key>destination</key><string>upload</string>
  <key>signingStyle</key><string>automatic</string>
  <key>teamID</key><string>2R53HYKRFR</string>
</dict></plist>
PLIST
xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$OUT/upload" \
  -exportOptionsPlist "$OUT/ExportOptions.plist" -allowProvisioningUpdates -quiet
rm -rf "$OUT/upload"

step "Waiting for Apple to notarise it"
# -exportNotarizedApp fails until notarisation is finished, so keep asking
# (Apple usually takes a few minutes; give up after 45).
APP="$OUT/Lantern.app"
for attempt in {1..90}; do
  if xcodebuild -exportNotarizedApp -archivePath "$ARCHIVE" -exportPath "$OUT" -quiet >"$OUT/notarize.log" 2>&1; then
    break
  fi
  (( attempt == 90 )) && { print "Not notarised after 45 minutes. Last answer:"; cat "$OUT/notarize.log"; exit 1; }
  sleep 30
done
rm -f "$OUT/notarize.log"
# Stapling needs no sign-in: it fetches the ticket Apple just issued.
xcrun stapler staple "$APP" >/dev/null 2>&1 || true
xcrun stapler validate "$APP"
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
codesign --verify --deep --strict --verbose=2 "$APP"
codesign -dvv "$APP" 2>&1 | grep -E "^Authority=Developer ID Application|^TeamIdentifier"

step "Making the disk image"
DMG="$OUT/Lantern-$VERSION.dmg"
STAGE="$OUT/dmg"
mkdir -p "$STAGE" && cp -R "$APP" "$STAGE/" && ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "Lantern $VERSION" -srcfolder "$STAGE" -format UDZO -quiet "$DMG"
rm -rf "$STAGE"
# The disk image itself isn't notarised (that needs notarytool credentials).
# It doesn't need to be: Gatekeeper checks the notarised, stapled app inside
# when it's first opened, and Sparkle opens the image itself. Xcode's
# cloud-managed certificate can't sign files outside Xcode, so the image is
# only signed when the certificate is in the Keychain.
IDENTITY=$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application:[^"]*\)".*/\1/p' | head -1)
if [[ -n "$IDENTITY" ]]; then codesign --sign "$IDENTITY" --timestamp "$DMG"; fi

step "Checking Gatekeeper accepts it"
spctl --assess --type execute --verbose=2 "$APP"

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
