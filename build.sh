#!/bin/zsh
# Builds dist/CyberDeck-<version>.zip: one universal (arm64 + x86_64), ad-hoc signed CyberDeck.app
# with every helper inside. Needs only the Xcode Command Line Tools (swiftc, lipo, codesign, osacompile).
set -euo pipefail
cd "${0:A:h}"

# ---------------------------------------------------------------------------------------------
# SERVER: which dashboard server ships.  auto = native deckd when src/deckd.swift exists,
#         otherwise the python fallback src/deck_server.py.  Force with SERVER=deckd|python.
SERVER=${SERVER:-auto}
# ---------------------------------------------------------------------------------------------

VERSION=$(tr -d '[:space:]' < VERSION)
MIN=13.0
BUILD=build
APP=$BUILD/CyberDeck.app
DIST=dist

if [[ $SERVER == auto ]]; then
  [[ -f src/deckd.swift ]] && SERVER=deckd || SERVER=python
fi
[[ $SERVER == deckd && ! -f src/deckd.swift ]] && { echo "SERVER=deckd but src/deckd.swift is missing" >&2; exit 1; }

say() { print -P "%F{magenta}▌%f $*"; }

# swift_universal <output> <sources...> [-- extra swiftc flags]
swift_universal() {
  local out=$1; shift
  local -a srcs flags
  while (( $# )); do
    if [[ $1 == -- ]]; then shift; flags=("$@"); break; fi
    srcs+=("$1"); shift
  done
  local tmp=$BUILD/obj/${out:t}
  mkdir -p "$tmp"
  for arch in arm64 x86_64; do
    swiftc -O -swift-version 5 -target "$arch-apple-macos$MIN" -module-name "${${out:t}//[^A-Za-z0-9]/}" \
      "${flags[@]}" "${srcs[@]}" -o "$tmp/$arch"
  done
  mkdir -p "${out:h}"
  lipo -create "$tmp/arm64" "$tmp/x86_64" -output "$out"
}

# bundle <app dir> <executable name> <bundle id> <display name> [extra plist keys as key=type:value...]
info_plist() {
  local plist=$1 exe=$2 id=$3 name=$4; shift 4
  rm -f "$plist"
  /usr/libexec/PlistBuddy \
    -c "Add :CFBundleExecutable string $exe" \
    -c "Add :CFBundleIdentifier string $id" \
    -c "Add :CFBundleName string $name" \
    -c "Add :CFBundleDisplayName string $name" \
    -c "Add :CFBundlePackageType string APPL" \
    -c "Add :CFBundleInfoDictionaryVersion string 6.0" \
    -c "Add :CFBundleShortVersionString string ${PLIST_VERSION:-$VERSION}" \
    -c "Add :CFBundleVersion string ${PLIST_VERSION:-$VERSION}" \
    -c "Add :LSMinimumSystemVersion string $MIN" \
    "$plist" >/dev/null
  local kv
  for kv in "$@"; do /usr/libexec/PlistBuddy -c "Add $kv" "$plist" >/dev/null; done
}

say "CYBERDECK $VERSION  (server: $SERVER)"
rm -rf "$BUILD" "$DIST"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Helpers" "$DIST"
HELPERS=$APP/Contents/Helpers

# --- helpers -----------------------------------------------------------------------------------
say "DeckView.app (dashboard window)"
DV=$HELPERS/DeckView.app
mkdir -p "$DV/Contents/MacOS"
swift_universal "$DV/Contents/MacOS/DeckView" src/deckview.swift
info_plist "$DV/Contents/Info.plist" DeckView com.cyberdeck.dashboard "CyberDeck Dashboard" \
  ":LSUIElement bool true" ":NSAppTransportSecurity dict" ":NSAppTransportSecurity:NSAllowsLocalNetworking bool true"

say "CyberDeckSync.app (the only part with Full Disk Access)"
SY=$HELPERS/CyberDeckSync.app
mkdir -p "$SY/Contents/MacOS" "$SY/Contents/Resources"
swift_universal "$SY/Contents/MacOS/CyberDeckSync" src/sync.swift -- -lsqlite3
cp src/assets/CyberDeck.icns "$SY/Contents/Resources/AppIcon.icns"
# LSUIElement only (no LSBackgroundOnly): its --ask window must be able to show.
# Its own version, bumped only when sync.swift changes: Full Disk Access is tied to the signature, and
# the Info.plist is part of it, so a new app version alone must not make everyone grant access again.
SYNC_VERSION=1.0.0
PLIST_VERSION=$SYNC_VERSION info_plist "$SY/Contents/Info.plist" CyberDeckSync com.cyberdeck.sync "CyberDeck Sync" \
  ":LSUIElement bool true" ":CFBundleIconFile string AppIcon"

say "setwall"
swift_universal "$HELPERS/setwall" src/setwall.swift

if [[ $SERVER == deckd ]]; then
  say "deckd (native dashboard server)"
  swift_universal "$HELPERS/deckd" src/deckd.swift
fi

# --- payload (scripts, web, wallpapers, zsh, profiles, compiled launcher) ------------------------
say "payload"
PL=$APP/Contents/Resources/payload
mkdir -p "$PL"
ditto payload "$PL"
find "$PL" -name .DS_Store -delete
osacompile -o "$PL/launcher.scpt" payload/launcher.applescript
[[ $SERVER == python ]] && cp src/deck_server.py "$PL/bin/deck_server.py"
chmod 755 "$PL"/bin/*.sh "$PL"/bin/*.py "$PL/uninstall.sh"

# --- the app ----------------------------------------------------------------------------------
say "CyberDeck.app (setup + launcher)"
swift_universal "$APP/Contents/MacOS/CyberDeck" src/app/*.swift
cp src/assets/CyberDeck.icns "$APP/Contents/Resources/AppIcon.icns"
info_plist "$APP/Contents/Info.plist" CyberDeck com.cyberdeck.app CyberDeck \
  ":CFBundleIconFile string AppIcon" \
  ":LSUIElement bool true" \
  ":LSApplicationCategoryType string public.app-category.utilities" \
  ":NSHighResolutionCapable bool true" \
  ":NSHumanReadableCopyright string MIT License, CyberDeck contributors" \
  ":NSAppleEventsUsageDescription string CyberDeck sets your wallpaper and opens Chrome with your tabs when it boots."
printf 'APPL????' > "$APP/Contents/PkgInfo"

# --- sign (inside out), verify, zip --------------------------------------------------------------
say "codesign (ad-hoc)"
for code in "$HELPERS/setwall" "$HELPERS/deckd" "$DV" "$SY"; do
  [[ -e $code ]] && codesign --force -s - "$code"
done
codesign --force --deep -s - "$APP"
codesign --verify --deep --strict "$APP"

say "zip"
ditto -c -k --keepParent "$APP" "$DIST/CyberDeck-$VERSION.zip"
say "done → $DIST/CyberDeck-$VERSION.zip"
lipo -info "$APP/Contents/MacOS/CyberDeck"
