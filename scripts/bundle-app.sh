#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/build"
APP_DIR="$BUILD_DIR/GMessage.app"
CONFIG="${1:-release}"
UNIVERSAL="${UNIVERSAL:-0}"
APP_VERSION="${APP_VERSION:-$(tr -d '[:space:]' < "$ROOT_DIR/VERSION" 2>/dev/null || echo "1.0.0")}"
BUILD_NUMBER="${BUILD_NUMBER:-$APP_VERSION}"

mkdir -p "$BUILD_DIR"

echo "==> Building Go sync core (gmessage-core) [universal=$UNIVERSAL, version=$APP_VERSION]..."
rm -f "$BUILD_DIR/gmessage-core"
if [ "$UNIVERSAL" = "1" ]; then
    (cd "$ROOT_DIR/core" && CGO_ENABLED=0 GOOS=darwin GOARCH=arm64 go build -ldflags="-s -w" -o "$BUILD_DIR/gmessage-core-arm64" .)
    (cd "$ROOT_DIR/core" && CGO_ENABLED=0 GOOS=darwin GOARCH=amd64 go build -ldflags="-s -w" -o "$BUILD_DIR/gmessage-core-amd64" .)
    lipo -create -output "$BUILD_DIR/gmessage-core" "$BUILD_DIR/gmessage-core-arm64" "$BUILD_DIR/gmessage-core-amd64"
    rm -f "$BUILD_DIR/gmessage-core-arm64" "$BUILD_DIR/gmessage-core-amd64"
else
    (cd "$ROOT_DIR/core" && CGO_ENABLED=0 go build -ldflags="-s -w" -o "$BUILD_DIR/gmessage-core" .)
fi

echo "==> Building Swift macOS app ($CONFIG, universal=$UNIVERSAL)..."
# CommandLineTools macOS 27.2 SDK omits the SwiftUIMacros host plugin (which ships with Xcode.app).
# Fall back to MacOSX26.5.sdk automatically when building with CommandLineTools only.
if [ -z "${SDKROOT:-}" ] && [ ! -d "/Applications/Xcode.app" ] && [ -d "/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk" ]; then
    export SDKROOT="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
    echo "    Using SDKROOT=$SDKROOT (CommandLineTools build)"
fi

if [ "$UNIVERSAL" = "1" ]; then
    (cd "$ROOT_DIR/macos" && swift build -c "$CONFIG" --arch arm64)
    ARM_BIN="$(cd "$ROOT_DIR/macos" && swift build -c "$CONFIG" --arch arm64 --show-bin-path)/GMessage"
    cp "$ARM_BIN" "$BUILD_DIR/GMessage-arm64"

    (cd "$ROOT_DIR/macos" && swift build -c "$CONFIG" --arch x86_64)
    X64_BIN="$(cd "$ROOT_DIR/macos" && swift build -c "$CONFIG" --arch x86_64 --show-bin-path)/GMessage"
    cp "$X64_BIN" "$BUILD_DIR/GMessage-x86_64"

    lipo -create -output "$BUILD_DIR/GMessage-universal" "$BUILD_DIR/GMessage-arm64" "$BUILD_DIR/GMessage-x86_64"
    rm -f "$BUILD_DIR/GMessage-arm64" "$BUILD_DIR/GMessage-x86_64"
    SWIFT_BIN="$BUILD_DIR/GMessage-universal"
else
    (cd "$ROOT_DIR/macos" && swift build -c "$CONFIG")
    SWIFT_BIN="$(cd "$ROOT_DIR/macos" && swift build -c "$CONFIG" --show-bin-path)/GMessage"
fi

echo "==> Generating AppIcon.icns..."
ICONSET_DIR="$BUILD_DIR/AppIcon.iconset"
rm -rf "$ICONSET_DIR" "$BUILD_DIR/AppIcon.icns"
swift "$ROOT_DIR/scripts/generate-icon.swift" "$ICONSET_DIR"
iconutil -c icns "$ICONSET_DIR" -o "$BUILD_DIR/AppIcon.icns"
rm -rf "$ICONSET_DIR"

echo "==> Assembling $APP_DIR (v$APP_VERSION)..."
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Helpers" "$APP_DIR/Contents/Resources"

cp "$SWIFT_BIN" "$APP_DIR/Contents/MacOS/GMessage"
cp "$BUILD_DIR/gmessage-core" "$APP_DIR/Contents/Helpers/gmessage-core"
cp "$BUILD_DIR/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
chmod +x "$APP_DIR/Contents/MacOS/GMessage" "$APP_DIR/Contents/Helpers/gmessage-core"

cat > "$APP_DIR/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>GMessage</string>
    <key>CFBundleExecutable</key>
    <string>GMessage</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.gmessage.mac</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>GMessage</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.social-networking</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAutoFillRequiresTextContentTypeForOneTimeCodeOnMac</key>
    <true/>
    <key>NSContactsUsageDescription</key>
    <string>GMessage uses macOS Contacts to show contact names, photos, and autocomplete suggestions.</string>
    <key>NSUserNotificationAlertStyle</key>
    <string>alert</string>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleURLName</key>
            <string>com.gmessage.sms</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>sms</string>
                <string>smsto</string>
                <string>gmessage</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
EOF

# Pick signing identity: explicit SIGNING_IDENTITY > local "GMessage Local Dev" cert > ad-hoc "-"
IDENTITY="${SIGNING_IDENTITY:-}"
if [ -z "$IDENTITY" ] && security find-identity -v -p codesigning 2>/dev/null | grep -q '"GMessage Local Dev"'; then
    IDENTITY="GMessage Local Dev"
fi
if [ -z "$IDENTITY" ]; then
    IDENTITY="-"
fi

echo "==> Signing GMessage.app (identity: $IDENTITY)..."
if [ "$IDENTITY" = "-" ]; then
    codesign --force --sign - "$APP_DIR/Contents/Helpers/gmessage-core"
    codesign --force --sign - "$APP_DIR"
elif [[ "$IDENTITY" == *"Developer ID"* ]]; then
    codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP_DIR/Contents/Helpers/gmessage-core"
    codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP_DIR"
else
    codesign --force --sign "$IDENTITY" "$APP_DIR/Contents/Helpers/gmessage-core"
    codesign --force --sign "$IDENTITY" "$APP_DIR"
fi

codesign --verify --deep --strict "$APP_DIR"
echo "==> Done! App bundle ready at: $APP_DIR"
