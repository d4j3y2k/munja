#!/bin/zsh
# Build the release zip: Munja.app, with the `munja` command inside it at
# Contents/Helpers/munja.
#
#   scripts/package.sh
#
# Unlike app/run.sh this never passes -DMUNJA_CONTROL (no control socket, no
# test hooks), never touches a running Munja and never launches what it built.
# It writes dist/Munja-VERSION-macos-arm64-preview.zip and its .sha256.
#
#   MUNJA_SIGN_IDENTITY   a codesigning identity; default "-" (ad hoc)
#   MUNJA_BUILD_ROOT      the Swift build folder; default app/.build-package
#   MUNJA_DIST_DIR        where the zip goes; default dist
#
# The zip is a preview: signed, not notarized. See docs/RELEASING.md.
set -euo pipefail
cd "${0:A:h:h}"
ROOT="$PWD"
BUNDLE_ID="com.davidkim.munja"
VERSION="$(sed -n 's/.*static let version = "\(.*\)".*/\1/p' app/Sources/MunjaCore/NoteRules.swift)"
[[ "$VERSION" =~ '^[0-9]+\.[0-9]+\.[0-9]+$' ]] || { print -u2 "Can't read the version from app/Sources/MunjaCore/NoteRules.swift"; exit 1; }
[[ "$(uname -m)" == arm64 ]] || { print -u2 'Packaging needs an Apple silicon Mac'; exit 1; }

BUILD_ROOT="${MUNJA_BUILD_ROOT:-$ROOT/app/.build-package}"
DIST="${MUNJA_DIST_DIR:-$ROOT/dist}"
IDENTITY="${MUNJA_SIGN_IDENTITY:--}"
mkdir -p "$BUILD_ROOT" "$DIST"
BUILD_ROOT="${BUILD_ROOT:A}"
DIST="${DIST:A}"
export MUNJA_BUILD_ROOT="$BUILD_ROOT"

# No debug info, and no path of this Mac in the binaries.
BUILD_ARGS=(-c release --arch arm64 --package-path app --scratch-path "$BUILD_ROOT"
  -Xswiftc -gnone
  -Xswiftc -file-prefix-map -Xswiftc "$ROOT=."
  -Xswiftc -file-prefix-map -Xswiftc "$BUILD_ROOT=./.build"
  -Xswiftc -debug-prefix-map -Xswiftc "$HOME=/redacted"
  -Xswiftc -file-compilation-dir -Xswiftc .)
swift build "${BUILD_ARGS[@]}" --product Munja
swift build "${BUILD_ARGS[@]}" --product munja-cli
BIN_DIR="$(swift build "${BUILD_ARGS[@]}" --show-bin-path)"

STAGE="$(mktemp -d "$DIST/.munja-package.XXXXXX")"
trap 'rm -rf -- "$STAGE"' EXIT
NAME="Munja-$VERSION-macos-arm64-preview"
BUNDLE="$STAGE/$NAME"
APP="$BUNDLE/Munja.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers"
cp "$BIN_DIR/Munja" "$APP/Contents/MacOS/Munja"
cp "$BIN_DIR/munja-cli" "$APP/Contents/Helpers/munja"
/usr/bin/strip -S "$APP/Contents/MacOS/Munja" "$APP/Contents/Helpers/munja"
cat > "$APP/Contents/Info.plist" <<PLIST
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
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSSupportsAutomaticTermination</key><false/>
  <key>NSSupportsSuddenTermination</key><false/>
  <key>NSAppleEventsUsageDescription</key><string>Munja asks Rex which thread it is showing, so ⌘↵ sends your draft there.</string>
</dict>
</plist>
PLIST

# The command first, then the app around it. Signed as app/run.sh signs (no
# hardened runtime), so the package runs the way the tested builds do.
codesign --force --sign "$IDENTITY" --identifier "$BUNDLE_ID.cli" --timestamp=none "$APP/Contents/Helpers/munja"
codesign --force --sign "$IDENTITY" --identifier "$BUNDLE_ID" --timestamp=none "$APP"

cp LICENSE "$BUNDLE/LICENSE.txt"
cp THIRD_PARTY_NOTICES.md "$BUNDLE/THIRD-PARTY-NOTICES.txt"
cat > "$BUNDLE/READ-ME.txt" <<EOF2
Munja $VERSION for Apple silicon: a preview build

Install: move Munja.app into /Applications (or ~/Applications) and open it.
It has no Dock icon and no window until you press Shift-Command-Space.
To stop it: pkill -x Munja

This is a preview: it is NOT notarized, and macOS may block it after download.
Do not disable Gatekeeper or strip quarantine. For a preview you trust, Apple
explains per-app opening at:
https://support.apple.com/en-us/102445
Or build it from source.

The munja command for coding agents is inside the app. To put it on your PATH
and install the agents' skill:
  /Applications/Munja.app/Contents/Helpers/munja setup

Each preview build is signed ad hoc, so macOS asks for the Accessibility and
Automation permissions again after you replace the app with a newer one.

Permissions, what Munja reads and runs, and uninstalling:
https://github.com/d4j3y2k/munja#readme
EOF2
DIRTY=false
[[ -z "$(git status --porcelain)" ]] || DIRTY=true
# The tree, not the commit: a release is a snapshot commit of this same tree
# (docs/RELEASING.md), so `git rev-parse vVERSION^{tree}` gives this value.
cat > "$BUNDLE/BUILD-INFO.txt" <<EOF2
app=Munja
version=$VERSION
architecture=arm64
distribution=preview
source_tree=$(git rev-parse 'HEAD^{tree}')
source_modified=$DIRTY
EOF2

python3 scripts/validate-package.py "$APP" "$VERSION"
ditto -c -k --norsrc --noextattr --keepParent "$BUNDLE" "$STAGE/$NAME.zip"

# The zip as someone downloading it gets it: unpack it somewhere else and check that.
unzip -tq "$STAGE/$NAME.zip"
mkdir "$STAGE/extracted"
ditto -x -k "$STAGE/$NAME.zip" "$STAGE/extracted"
python3 scripts/validate-package.py "$STAGE/extracted/$NAME/Munja.app" "$VERSION"
for f in LICENSE.txt THIRD-PARTY-NOTICES.txt READ-ME.txt BUILD-INFO.txt; do
  [[ -s "$STAGE/extracted/$NAME/$f" ]] || { print -u2 "Missing from the zip: $f"; exit 1; }
done

(cd "$STAGE" && shasum -a 256 "$NAME.zip" > "$NAME.zip.sha256")
mv -f "$STAGE/$NAME.zip" "$DIST/$NAME.zip"
mv -f "$STAGE/$NAME.zip.sha256" "$DIST/$NAME.zip.sha256"
print "Package: $DIST/$NAME.zip"
print "SHA-256: $(cut -d' ' -f1 "$DIST/$NAME.zip.sha256")"
print "Signed: $([[ "$IDENTITY" == - ]] && print 'ad hoc' || print "$IDENTITY"); not notarized. See docs/RELEASING.md before sharing."
