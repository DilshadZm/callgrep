#!/bin/bash
# Builds "Callgrep.app" (menu bar only, no Dock icon) into ./build
#
#   ./build.sh                 ad-hoc signed (fine for your own Mac)
#   ./build.sh --install       also puts it in /Applications and opens it
#   SIGN_IDENTITY="Apple Development: you@example.com (TEAMID)" ./build.sh
#                              signed with your certificate, so macOS keeps the
#                              Screen Recording permission across rebuilds
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release
BIN_DIR="$(swift build -c release --show-bin-path)"

APP="build/Callgrep.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/Callgrep" "$APP/Contents/MacOS/Callgrep"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
# Python helpers: transcription, search index and the MCP server
cp tools/transcribe.py tools/call_index.py tools/mcp_server.py "$APP/Contents/Resources/"

IDENTITY="${SIGN_IDENTITY:--}"
if [ "$IDENTITY" = "-" ]; then
    codesign --force --sign - --entitlements Resources/Callgrep.entitlements "$APP"
else
    codesign --force --options runtime --sign "$IDENTITY" \
        --entitlements Resources/Callgrep.entitlements "$APP"
fi

echo ""
echo "Built: $APP"

if [ "${1:-}" = "--install" ]; then
    if pgrep -x Callgrep >/dev/null; then
        echo "Callgrep is open. Quit it from the menu bar, then run this again."
        exit 1
    fi
    TARGET="/Applications/Callgrep.app"
    rm -rf "$TARGET"  # copying over the old app could leave old files behind
    ditto "$APP" "$TARGET"
    if [ "$IDENTITY" = "-" ]; then
        # macOS ties this permission to the exact ad-hoc build. The old entry would still
        # look switched on in System Settings but not work, so clear it and ask again.
        tccutil reset ScreenCapture com.raynoxis.callrecorder >/dev/null || true
    fi
    open "$TARGET"
    echo "Installed and opened: $TARGET"
    exit 0
fi

echo "Run:   open \"$APP\""
echo "Logs:  log stream --predicate 'process == \"Callgrep\"'"
