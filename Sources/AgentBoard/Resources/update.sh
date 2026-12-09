#!/bin/bash
# Replaces the running app with a release's, the way ./install does: the new core takes the
# agents over, then the app (SIGTERM, agents untouched) reopens as the new version. Run by
# AppUpdate; the last line on stderr is what the app shows when it fails.
# Usage: update.sh <DMG_URL> <TEAM_ID> <APP_PID> <APP_PATH>
set -euo pipefail
URL=$1 TEAM=$2 PID=$3 DEST=$4

WORK=$(mktemp -d)
MOUNT="$WORK/mount"
STAGE=""
cleanup() {
    hdiutil detach -quiet "$MOUNT" 2>/dev/null || true
    rm -rf "$WORK"
    [ -n "$STAGE" ] && rm -rf "$STAGE"
}
trap cleanup EXIT
fail() { echo "$1" >&2; exit 1; }

curl -fsSL --retry 2 -o "$WORK/AgentBoard.dmg" "$URL" || fail "Couldn't download the new version."
hdiutil attach -nobrowse -readonly -quiet -mountpoint "$MOUNT" "$WORK/AgentBoard.dmg" || fail "Couldn't open the downloaded version."
NEW="$MOUNT/AgentBoard.app"
# Only a build signed by the same team, and notarized, replaces this one.
codesign --verify --deep --strict "$NEW" 2>/dev/null || fail "The downloaded version isn't signed properly."
[ "$(codesign -dv "$NEW" 2>&1 | sed -n 's/^TeamIdentifier=//p')" = "$TEAM" ] || fail "The downloaded version isn't signed by the same developer."
spctl --assess --type execute "$NEW" 2>/dev/null || fail "macOS doesn't trust the downloaded version."

# Copied next to where it goes, so putting it in place is a rename.
STAGE=$(mktemp -d "$(dirname "$DEST")/.AgentBoard-update.XXXXXX") || fail "No permission to write next to the app."
ditto "$NEW" "$STAGE/AgentBoard.app"
mv "$DEST" "$STAGE/previous.app"
mv "$STAGE/AgentBoard.app" "$DEST"
if ! "$DEST/Contents/Helpers/agentboard" core --take-over; then
    mv "$DEST" "$STAGE/failed.app" && mv "$STAGE/previous.app" "$DEST"
    fail "The new version couldn't take the agents over; this one stays."
fi

# The app reads our output through pipes that close when it quits.
exec >/dev/null 2>&1
kill -TERM "$PID" 2>/dev/null || true
for _ in $(seq 300); do kill -0 "$PID" 2>/dev/null || break; sleep 0.1; done
open "$DEST"
