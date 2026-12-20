#!/bin/bash
# Builds a signed, notarized DMG of the version in project.yml.
#
#   scripts/release.sh               build/release/Media-Player-<version>.dmg, ready to share
#   scripts/release.sh --no-notarize signed only; other Macs will still warn about it
#   scripts/release.sh --publish     also tags v<version> and makes a draft GitHub release
#
# Raise CFBundleVersion as well as CFBundleShortVersionString in project.yml each time: it's
# the number installed copies compare to see whether there's an update.
#
# The result carries its own mpv and ffmpeg, so whoever downloads it needs nothing else
# (Download from URL aside, which uses Homebrew's yt-dlp). See bundle-libraries.py.
#
# Needs a "Developer ID Application" certificate in the keychain, and, once, a saved login
# for Apple's notary service (it asks for an app-specific password from account.apple.com):
#
#   xcrun notarytool store-credentials media-player-notary --apple-id <you> --team-id F4P3T9JYP2
#
# Updates are also signed with a key in the login keychain ("Private key for signing Sparkle
# updates", account com.masonkimball.MediaPlayer). Keep a backup: without it, copies already
# out there won't accept new versions. See "Updates" in the README.
set -euo pipefail
cd "$(dirname "$0")/.."

PROFILE=${NOTARY_PROFILE:-media-player-notary}
IDENTITY="Developer ID Application"
notarize=yes publish=no
for arg in "$@"; do
  case $arg in
    --no-notarize) notarize=no ;;
    --publish) publish=yes ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

step() { printf '\n==> %s\n' "$1"; }
fail() { echo "error: $1" >&2; exit 1; }

UPDATE_KEY=com.masonkimball.MediaPlayer
REPO=https://github.com/MasonKimball05/Custom-Mac-Media-Player
build=$(sed -n 's/.*CFBundleVersion: "\(.*\)"/\1/p' project.yml)
version=$(sed -n 's/.*CFBundleShortVersionString: "\(.*\)"/\1/p' project.yml)
notes="release-notes-$version.md"
out=build/release
app="$out/Media Player.app"
dmg="$out/Media-Player-$version.dmg"

# Everything that can be known up front, before spending time on a build.
[ -n "$version" ] || fail "no version in project.yml"
[ -f "$notes" ] || fail "write $notes first"
security find-identity -v -p codesigning | grep -q "$IDENTITY" || fail "no $IDENTITY certificate in the keychain"
if [ $notarize = yes ]; then
  xcrun notarytool history --keychain-profile "$PROFILE" >/dev/null 2>&1 ||
    fail "no notary login saved as \"$PROFILE\" (see the top of this script), or pass --no-notarize"
fi
has_key=no
grep -qE '^OPENSUBTITLES_API_KEY *= *[^ ]' Local.xcconfig 2>/dev/null && has_key=yes
[ $has_key = yes ] || echo "note: no key in Local.xcconfig, so this build won't search OpenSubtitles"
if [ $publish = yes ]; then
  [ $has_key = yes ] || fail "a published build needs the OpenSubtitles key (see Config/Config.xcconfig)"
  [ $notarize = yes ] || fail "only notarized builds are published"
  [ -z "$(git status --porcelain)" ] || fail "commit everything first, so the tag matches the build"
  [ -z "$(git log '@{upstream}..' --oneline)" ] || fail "push first, so the tag's commit is on GitHub"
  ! gh release view "v$version" >/dev/null 2>&1 || fail "v$version is already released"
  # (1.3.0 and earlier have no feed.)
  published=$({ curl -fsSL "$REPO/releases/latest/download/appcast.xml" 2>/dev/null || true; } | sed -n 's/.*<sparkle:version>\(.*\)<.*/\1/p' | sort -n | tail -1)
  [ "$build" -gt "${published:-0}" ] || fail "CFBundleVersion is $build, but $published is already out, so nobody would be offered this update"
fi

step "Building $version"
xcodegen generate --quiet
rm -rf "$out" && mkdir -p "$out"
# BASE_ENTITLEMENTS=NO leaves out get-task-allow, the debugging permission Xcode adds to
# local builds and the notary service turns away.
xcodebuild -project MediaPlayer.xcodeproj -scheme MediaPlayer -configuration Release \
  -derivedDataPath build/release-dd -quiet \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$IDENTITY" \
  CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO OTHER_CODE_SIGN_FLAGS=--timestamp build
ditto "build/release-dd/Build/Products/Release/Media Player.app" "$app"

step "Including mpv and ffmpeg"
scripts/bundle-libraries.py "$app" "$IDENTITY"
cp build/release-dd/SourcePackages/checkouts/Sparkle/LICENSE "$app/Contents/Resources/Third-Party/sparkle - LICENSE"
# Sparkle comes with parts that run on their own, each needing a signature, innermost first.
sparkle="$app/Contents/Frameworks/Sparkle.framework"
for part in Versions/B/XPCServices/Installer.xpc Versions/B/XPCServices/Downloader.xpc Versions/B/Autoupdate Versions/B/Updater.app ""; do
  codesign --force --timestamp --options runtime --preserve-metadata=entitlements --sign "$IDENTITY" "$sparkle/$part"
done
codesign --force --timestamp --options runtime --sign "$IDENTITY" \
  --entitlements Sources/MediaPlayer/Resources/MediaPlayer.entitlements "$app"

step "Checking the app"
codesign --verify --deep --strict "$app"
signature=$(codesign -dvv "$app" 2>&1)
grep -q "Authority=$IDENTITY" <<<"$signature" || fail "not signed with $IDENTITY"
grep -q "flags=.*runtime" <<<"$signature" || fail "hardened runtime is off"
grep -q "^Timestamp=" <<<"$signature" || fail "no secure timestamp"
if codesign -d --entitlements - "$app" 2>/dev/null | grep -q get-task-allow; then fail "still has get-task-allow"; fi
[ "$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" = "$version" ] || fail "built the wrong version"

step "Making the DMG"
staging=$(mktemp -d)
trap 'rm -rf "$staging"' EXIT
ditto "$app" "$staging/Media Player.app"
ln -s /Applications "$staging/Applications"
hdiutil create -quiet -volname "Media Player $version" -srcfolder "$staging" -format UDZO -ov "$dmg"
codesign --sign "$IDENTITY" --timestamp "$dmg"

if [ $notarize = yes ]; then
  step "Notarizing (Apple usually takes a few minutes)"
  result=$(xcrun notarytool submit "$dmg" --keychain-profile "$PROFILE" --wait --output-format json)
  if [ "$(plutil -extract status raw - <<<"$result")" != Accepted ]; then
    xcrun notarytool log "$(plutil -extract id raw - <<<"$result")" --keychain-profile "$PROFILE" >&2 || true
    fail "Apple didn't accept it; the reasons are above"
  fi
  xcrun stapler staple -q "$dmg"
  xcrun stapler validate -q "$dmg"
  spctl --assess --type open --context context:primary-signature "$dmg" || fail "Gatekeeper still refuses it"
fi

step "Signing the update"
# What installed copies read: the version, its notes, and a signature for the DMG.
feed=$(mktemp -d)
trap 'rm -rf "$staging" "$feed"' EXIT
cp "$dmg" "$feed/"
cp "$notes" "$feed/Media-Player-$version.md"
build/release-dd/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_appcast --account "$UPDATE_KEY" \
  --embed-release-notes --download-url-prefix "$REPO/releases/download/v$version/" --link "$REPO" "$feed"
cp "$feed/appcast.xml" "$out/appcast.xml"
grep -q "sparkle:edSignature=" "$out/appcast.xml" || fail "the update isn't signed"

step "Done: $dmg"
shasum -a 256 "$dmg"

if [ $publish = yes ]; then
  step "Making the GitHub release (as a draft: look it over, then press Publish)"
  gh release create "v$version" "$dmg" "$out/appcast.xml" --draft --title "v$version" --notes-file "$notes" --target "$(git rev-parse HEAD)"
fi
