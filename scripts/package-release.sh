#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/build"
DIST_DIR="$BUILD_DIR/dist"
APP_DIR="$BUILD_DIR/GMessage.app"
APP_VERSION="${1:-$(tr -d '[:space:]' < "$ROOT_DIR/VERSION")}"
APP_VERSION="${APP_VERSION#v}"
UNIVERSAL="${UNIVERSAL:-1}"

if [ "$UNIVERSAL" = "1" ]; then
    ARCH_LABEL="universal"
else
    ARCH_LABEL="$(uname -m)"
fi

echo "==> Packaging GMessage v${APP_VERSION} (${ARCH_LABEL})..."
UNIVERSAL="$UNIVERSAL" APP_VERSION="$APP_VERSION" bash "$ROOT_DIR/scripts/bundle-app.sh" release

rm -rf "$DIST_DIR"
mkdir -p "$DIST_DIR"

ZIP_NAME="GMessage-${APP_VERSION}-${ARCH_LABEL}.zip"
DMG_NAME="GMessage-${APP_VERSION}-${ARCH_LABEL}.dmg"
ZIP_PATH="$DIST_DIR/$ZIP_NAME"
DMG_PATH="$DIST_DIR/$DMG_NAME"

echo "==> Creating $ZIP_NAME..."
ditto -c -k --sequesterRsrc --keepParent "$APP_DIR" "$ZIP_PATH"

echo "==> Creating $DMG_NAME..."
DMG_STAGE="$BUILD_DIR/dmg-stage"
rm -rf "$DMG_STAGE"
mkdir -p "$DMG_STAGE"
cp -R "$APP_DIR" "$DMG_STAGE/GMessage.app"
ln -s /Applications "$DMG_STAGE/Applications"
hdiutil create \
    -volname "GMessage ${APP_VERSION}" \
    -srcfolder "$DMG_STAGE" \
    -ov \
    -format UDZO \
    "$DMG_PATH" >/dev/null
rm -rf "$DMG_STAGE"

echo "==> Generating SHA256SUMS.txt..."
(cd "$DIST_DIR" && shasum -a 256 "$ZIP_NAME" "$DMG_NAME" > SHA256SUMS.txt)

echo "==> Release artifacts ready in $DIST_DIR:"
ls -lh "$DIST_DIR"
cat "$DIST_DIR/SHA256SUMS.txt"
