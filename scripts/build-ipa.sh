#!/usr/bin/env bash
# Build an unsigned .ipa of TVRemote.
#
# Requires macOS with Xcode 16+ and XcodeGen (`brew install xcodegen`). No .xcodeproj is
# checked in: project.yml is the only definition of the project, so the project Xcode opens
# and the project CI builds are generated from the same bytes.
#
#   ./scripts/build-ipa.sh                       → build/TVRemote.ipa
#   ./scripts/build-ipa.sh --test                → also run the unit tests first
#
# The result is unsigned on purpose: signing needs a team and a provisioning profile, which
# belong to whoever sideloads it (Sideloadly, AltStore, Xcode, TrollStore).

set -euo pipefail

cd "$(dirname "$0")/.."

PROJECT=TVRemote.xcodeproj
SCHEME=TVRemote
CONFIGURATION=Release
BUILD_DIR=build
APP="$BUILD_DIR/Build/Products/$CONFIGURATION-iphoneos/TVRemote.app"
IPA="$BUILD_DIR/TVRemote.ipa"

if ! command -v xcodebuild >/dev/null 2>&1; then
  echo "error: xcodebuild not found — this script needs macOS with Xcode installed" >&2
  exit 1
fi

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "error: xcodegen not found — install it with 'brew install xcodegen'" >&2
  echo "       (the project is generated from project.yml; no .xcodeproj is committed)" >&2
  exit 1
fi

echo "==> Generating $PROJECT from project.yml"
xcodegen generate --quiet

if [[ "${1:-}" == "--test" ]]; then
  SIM_ID=$(xcrun simctl list devices available \
    | grep -oE '^ +iPhone [^(]+\([0-9A-F-]{36}\)' \
    | head -1 \
    | grep -oE '[0-9A-F-]{36}' || true)
  if [[ -z "$SIM_ID" ]]; then
    echo "error: no iPhone simulator available" >&2
    exit 1
  fi
  echo "==> Testing on simulator $SIM_ID"
  xcodebuild test \
    -project "$PROJECT" \
    -scheme "$SCHEME" \
    -destination "platform=iOS Simulator,id=$SIM_ID" \
    CODE_SIGNING_ALLOWED=NO
fi

echo "==> Building $SCHEME ($CONFIGURATION, unsigned)"
rm -rf "$BUILD_DIR"
xcodebuild \
  -project "$PROJECT" \
  -scheme "$SCHEME" \
  -configuration "$CONFIGURATION" \
  -derivedDataPath "$BUILD_DIR" \
  -destination 'generic/platform=iOS' \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  DEVELOPMENT_TEAM="" \
  build

if [[ ! -d "$APP" ]]; then
  echo "error: expected $APP — the build did not produce an app bundle" >&2
  exit 1
fi

# The phone this is for runs iOS 15.6.1; anything else means the project drifted.
MIN_OS=$(/usr/libexec/PlistBuddy -c 'Print :MinimumOSVersion' "$APP/Info.plist")
if [[ "$MIN_OS" != "15.0" ]]; then
  echo "error: MinimumOSVersion is $MIN_OS, expected 15.0" >&2
  exit 1
fi
echo "==> MinimumOSVersion $MIN_OS"

echo "==> Packaging $IPA"
STAGE="$BUILD_DIR/ipa"
rm -rf "$STAGE"
mkdir -p "$STAGE/Payload"
cp -R "$APP" "$STAGE/Payload/"
# Keep symlinks and permissions; zip is what a .ipa actually is.
(cd "$STAGE" && zip -qry "$OLDPWD/$IPA" Payload)

echo "==> Done: $IPA ($(du -h "$IPA" | cut -f1))"
echo "    Sideload with Sideloadly/AltStore, or: xcrun devicectl device install app --device <udid> $APP"
