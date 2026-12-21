#!/bin/bash
# Builds this checkout as "Media Player Dev" and installs it in ~/Applications, next to the
# real app, for trying changes before they're released.
#
#   scripts/dev.sh            build and install
#   scripts/dev.sh --open     and open it
#
# The dev build is its own app (com.masonkimball.MediaPlayer.dev): it keeps its own playlists,
# settings, and resume positions, never updates itself (it's a Debug build), says DEV on its
# Dock icon, and leaves shelf:// links and Hop to the real app. Works from any branch or
# worktree; it builds whatever is checked out.
set -euo pipefail
cd "$(dirname "$0")/.."

name="Media Player Dev"
dest="$HOME/Applications/$name.app"
dd="build/dev-dd"

if pgrep -f "$dest/Contents/MacOS/" >/dev/null; then
  echo "error: $name is running; quit it first" >&2
  exit 1
fi

xcodegen generate --quiet
# The full build output goes to a log; only errors are shown, if there are any.
mkdir -p build
log="build/dev-build.log"
echo "Building $name..."
if ! xcodebuild -project MediaPlayer.xcodeproj -scheme MediaPlayer -configuration Debug \
  -derivedDataPath "$dd" \
  PRODUCT_BUNDLE_IDENTIFIER=com.masonkimball.MediaPlayer.dev PRODUCT_NAME="$name" \
  SHELF_URL_SCHEME=mediaplayer-dev-shelf build >"$log" 2>&1; then
  grep -E "error:" "$log" | sort -u >&2 || true
  echo "error: the build failed; the whole output is in $log" >&2
  exit 1
fi

mkdir -p "$HOME/Applications"
rm -rf "$dest"
ditto "$dd/Build/Products/Debug/$name.app" "$dest"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$dest"
echo "Installed $dest ($(git rev-parse --abbrev-ref HEAD) @ $(git rev-parse --short HEAD)$( [ -z "$(git status --porcelain)" ] || echo ', with uncommitted changes'))"

[ "${1:-}" = --open ] && open "$dest"
exit 0
