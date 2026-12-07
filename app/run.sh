#!/bin/bash
# Build Munja, wrap it in Munja.app, sign it and relaunch it. Also builds the
# `munja` command into build/bin.
#
#   ./run.sh         the app you use
#   ./run.sh --dev   the same, plus the debug control socket (for ./munjactl)
#
# Signed with the Apple Development identity in the login keychain (or
# MUNJA_SIGN_IDENTITY) and a fixed bundle ID, so macOS keeps the Accessibility
# permission across rebuilds. With no such identity it signs ad hoc, and macOS
# asks for Accessibility again after each rebuild.
#
# For a build without the control socket, zipped for release: ../scripts/package.sh
set -euo pipefail
cd "$(dirname "$0")"

BUNDLE_ID="com.davidkim.munja"
APP="build/Munja.app"
FLAGS=(-c release)
if [[ "${1:-}" == "--dev" ]]; then FLAGS+=(-Xswiftc -DMUNJA_CONTROL); fi

swift build "${FLAGS[@]}"
BIN="$(swift build "${FLAGS[@]}" --show-bin-path)/Munja"

# The `munja` command agents use (`build/bin/munja setup` links it into
# ~/.local/bin and installs their skill stubs). Swapped in whole, so an agent
# running it mid-build never sees half a file.
mkdir -p build/bin
cp "$(swift build "${FLAGS[@]}" --show-bin-path)/munja-cli" build/bin/munja.new
mv -f build/bin/munja.new build/bin/munja

IDENTITY="${MUNJA_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development/ {print $2; exit}')}"
if [[ -z "$IDENTITY" ]]; then
  echo "No Apple Development signing identity in the login keychain: signing ad hoc. macOS will ask for Accessibility again after each rebuild." >&2
  IDENTITY="-"
fi
VERSION="$(sed -n 's/.*static let version = "\(.*\)".*/\1/p' Sources/MunjaCore/NoteRules.swift)"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Can't read the version from Sources/MunjaCore/NoteRules.swift." >&2; exit 1; }

STAGE="build/Munja.app.new"
rm -rf "$STAGE"
mkdir -p "$STAGE/Contents/MacOS" "$STAGE/Contents/Resources"
cp "$BIN" "$STAGE/Contents/MacOS/Munja"
cat > "$STAGE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
  <key>CFBundleName</key><string>Munja</string>
  <key>CFBundleDisplayName</key><string>Munja</string>
  <key>CFBundleExecutable</key><string>Munja</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>$(date +%Y%m%d%H%M%S)</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSSupportsAutomaticTermination</key><false/>
  <key>NSSupportsSuddenTermination</key><false/>
  <key>NSAppleEventsUsageDescription</key><string>Munja asks Rex which thread it is showing, so ⌘↵ sends your draft there.</string>
</dict>
</plist>
PLIST
codesign --force --sign "$IDENTITY" --identifier "$BUNDLE_ID" --timestamp=none "$STAGE" 2>&1 | grep -v "replacing existing signature" || true

# Quit the running copy gracefully (SIGTERM flushes the draft and state).
if pgrep -x Munja >/dev/null; then
  pkill -TERM -x Munja || true
  for _ in $(seq 1 50); do pgrep -x Munja >/dev/null || break; sleep 0.05; done
  pkill -KILL -x Munja 2>/dev/null || true
fi
rm -rf "$APP"
mv "$STAGE" "$APP"
# LaunchServices sometimes refuses right after the old copy quits (error
# -600): retry until the new copy is actually running.
for attempt in 1 2 3 4 5; do
  open -g "$APP" 2>/dev/null || true
  for _ in $(seq 1 40); do pgrep -x Munja >/dev/null && break 2; sleep 0.1; done
  echo "launch attempt $attempt didn't start Munja; retrying" >&2
  sleep 0.5
done
pgrep -x Munja >/dev/null || { echo "Munja did not start. Open $(pwd)/$APP by hand." >&2; exit 1; }
echo "Munja relaunched: $(pwd)/$APP  (signed: $IDENTITY)"
