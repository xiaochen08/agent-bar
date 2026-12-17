#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="AgentBar"
BUNDLE_ID="com.local.agent-bar"
VERSION="${VERSION:-2.0.0}"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/${APP_NAME}.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

UNIVERSAL=0
PACKAGE_RELEASE=0
INSTALL_TO_APPLICATIONS=0

for arg in "$@"; do
  case "$arg" in
    --universal) UNIVERSAL=1 ;;
    --release) PACKAGE_RELEASE=1 ;;
    --install) INSTALL_TO_APPLICATIONS=1 ;;
  esac
done

SOURCES=(
  "$ROOT_DIR/Sources/Models.swift"
  "$ROOT_DIR/Sources/KeyInjector.swift"
  "$ROOT_DIR/Sources/WindowTracker.swift"
  "$ROOT_DIR/Sources/Updater.swift"
  "$ROOT_DIR/Sources/FloatingPanel.swift"
  "$ROOT_DIR/Sources/AppDelegate.swift"
)

FRAMEWORKS=(
  -framework AppKit
  -framework SwiftUI
  -framework ApplicationServices
  -framework Carbon
  -framework ServiceManagement
)

echo "==> Cleaning build directory..."
rm -rf "$APP_BUNDLE" "$BUILD_DIR/AppIcon.iconset"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

echo "==> Generating macOS AppIcon.icns..."
swift "$ROOT_DIR/scripts/generate_icon.swift" "$BUILD_DIR/AppIcon.iconset"
iconutil -c icns "$BUILD_DIR/AppIcon.iconset" -o "$RESOURCES_DIR/AppIcon.icns"
rm -rf "$BUILD_DIR/AppIcon.iconset"

if [ "$UNIVERSAL" -eq 1 ]; then
  echo "==> Compiling Universal binary with Whole-Module Optimization (arm64 + x86_64)..."
  swiftc -O -whole-module-optimization -swift-version 5 -parse-as-library -target arm64-apple-macos13.0 "${FRAMEWORKS[@]}" "${SOURCES[@]}" -o "$BUILD_DIR/${APP_NAME}-arm64"
  swiftc -O -whole-module-optimization -swift-version 5 -parse-as-library -target x86_64-apple-macos13.0 "${FRAMEWORKS[@]}" "${SOURCES[@]}" -o "$BUILD_DIR/${APP_NAME}-x86_64"
  lipo -create "$BUILD_DIR/${APP_NAME}-arm64" "$BUILD_DIR/${APP_NAME}-x86_64" -output "$MACOS_DIR/$APP_NAME"
  rm -f "$BUILD_DIR/${APP_NAME}-arm64" "$BUILD_DIR/${APP_NAME}-x86_64"
else
  echo "==> Compiling native Swift binary with Whole-Module Optimization..."
  swiftc -O -whole-module-optimization -swift-version 5 -parse-as-library "${FRAMEWORKS[@]}" "${SOURCES[@]}" -o "$MACOS_DIR/$APP_NAME"
fi

echo "==> Copying Info.plist (version: $VERSION)..."
cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$CONTENTS_DIR/Info.plist"

SIGN_IDENTITY="${SIGN_IDENTITY:-}"
if [ -z "$SIGN_IDENTITY" ]; then
  if security find-identity -v -p codesigning 2>/dev/null | grep -q '"AgentBarSign"'; then
    SIGN_IDENTITY="AgentBarSign"
  elif security find-identity -v -p codesigning 2>/dev/null | grep -q '"AGYCommandBarSign"'; then
    SIGN_IDENTITY="AGYCommandBarSign"
  else
    SIGN_IDENTITY="-"
  fi
fi

echo "==> Code signing (identity: $SIGN_IDENTITY)..."
codesign --force --deep --sign "$SIGN_IDENTITY" --identifier "$BUNDLE_ID" "$APP_BUNDLE"

if [ "$PACKAGE_RELEASE" -eq 1 ]; then
  echo "==> Packaging GitHub Release ZIP & DMG..."
  ZIP_PATH="$BUILD_DIR/${APP_NAME}-macOS.zip"
  DMG_PATH="$BUILD_DIR/${APP_NAME}-macOS.dmg"
  DMG_STAGE="$BUILD_DIR/dmg-stage"

  rm -f "$ZIP_PATH" "$DMG_PATH"
  rm -rf "$DMG_STAGE"

  /usr/bin/ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$ZIP_PATH"

  mkdir -p "$DMG_STAGE"
  cp -R "$APP_BUNDLE" "$DMG_STAGE/"
  ln -s /Applications "$DMG_STAGE/Applications"
  hdiutil create -volname "AgentBar" -srcfolder "$DMG_STAGE" -ov -format UDZO "$DMG_PATH" >/dev/null
  rm -rf "$DMG_STAGE"

  echo "    ZIP: $ZIP_PATH"
  echo "    DMG: $DMG_PATH"
fi

if [ "$INSTALL_TO_APPLICATIONS" -eq 1 ]; then
  echo "==> Installing to /Applications/${APP_NAME}.app..."
  rm -rf "/Applications/${APP_NAME}.app"
  cp -R "$APP_BUNDLE" "/Applications/${APP_NAME}.app"
  rm -rf "$APP_BUNDLE"
fi

echo "==> Done! App bundle built at:"
echo "    $APP_BUNDLE"
