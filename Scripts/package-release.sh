#!/bin/sh
# Build a versioned Homebrew-compatible archive.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
. ./Scripts/release-common.sh

VERSION=${1:-${VERSION:-$(sed -n '1p' VERSION)}}
BUILD_NUMBER=${BUILD_NUMBER:-${GITHUB_RUN_NUMBER:-1}}
SIGNING_IDENTITY=${SIGNING_IDENTITY:--}
REQUIRE_NOTARIZATION=${REQUIRE_NOTARIZATION:-0}
NOTARY_PROFILE=${NOTARY_PROFILE:-}
DIST_DIR=${DIST_DIR:-$ROOT/dist}
validate_version "$VERSION"

if [ "$REQUIRE_NOTARIZATION" = "1" ] && {
  [ "$SIGNING_IDENTITY" = "-" ] || [ -z "$NOTARY_PROFILE" ];
}; then
  echo "a public release requires SIGNING_IDENTITY and NOTARY_PROFILE" >&2
  exit 2
fi

# Leave the previous release intact if building, signing or verification fails.
mkdir -p "$DIST_DIR"
STAGE_DIR=$(mktemp -d "$DIST_DIR/.stage.XXXXXX")
trap 'rm -rf -- "$STAGE_DIR"' EXIT
APP_PATH="$STAGE_DIR/SibDocks.app"
ZIP_PATH="$STAGE_DIR/SibDocks-$VERSION.zip"

VERSION="$VERSION" \
BUILD_NUMBER="$BUILD_NUMBER" \
APP_PATH="$APP_PATH" \
SIGNING_IDENTITY="$SIGNING_IDENTITY" \
RESET_TCC=0 \
  ./build.sh

if [ -n "$NOTARY_PROFILE" ]; then
  # notarytool accepts a zip, and stapling the ticket into the app must happen
  # before the final archive and checksum are produced.
  ditto -c -k --sequesterRsrc --keepParent "$APP_PATH" "$STAGE_DIR/submit.zip"
  xcrun notarytool submit "$STAGE_DIR/submit.zip" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$APP_PATH"
fi

ditto -c -k --sequesterRsrc --keepParent "$APP_PATH" "$ZIP_PATH"
codesign --verify --deep --strict "$APP_PATH"

if [ "$SIGNING_IDENTITY" != "-" ]; then
  spctl --assess --type execute --verbose=2 "$APP_PATH"
fi

SHA256=$(archive_sha256 "$ZIP_PATH")
printf '%s\n' "$SHA256" > "$ZIP_PATH.sha256"
mv "$ZIP_PATH" "$ZIP_PATH.sha256" "$DIST_DIR/"
printf 'archive: %s\nsha256: %s\n' "$DIST_DIR/SibDocks-$VERSION.zip" "$SHA256"
