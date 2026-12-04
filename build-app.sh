#!/bin/sh
set -eu

SOURCE_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
OUTPUT_DIR="$SOURCE_DIR/dist"
APP_PATH="$OUTPUT_DIR/ClusterVNC.app"
ZIP_PATH="$OUTPUT_DIR/ClusterVNC-AppleSilicon.zip"
CLANG_CACHE="$SOURCE_DIR/.build/clang-cache"
SWIFTPM_CACHE="$SOURCE_DIR/.build/swiftpm-cache"

cd "$SOURCE_DIR"
mkdir -p "$CLANG_CACHE" "$SWIFTPM_CACHE" "$OUTPUT_DIR"
CLANG_MODULE_CACHE_PATH="$CLANG_CACHE" swift build \
  -c release \
  --arch arm64 \
  --cache-path "$SWIFTPM_CACHE" \
  --disable-sandbox \
  -debug-info-format none \
  -Xswiftc -module-cache-path \
  -Xswiftc "$CLANG_CACHE"
BIN_DIR=$(swift build -c release --arch arm64 --show-bin-path --cache-path "$SWIFTPM_CACHE" --disable-sandbox)

rm -rf "$APP_PATH"
mkdir -p "$APP_PATH/Contents/MacOS" "$APP_PATH/Contents/Resources"
cp "$BIN_DIR/ClusterVNC" "$APP_PATH/Contents/MacOS/ClusterVNC"
cp "$SOURCE_DIR/Resources/Info.plist" "$APP_PATH/Contents/Info.plist"
cp "$SOURCE_DIR/Resources/AppIcon.icns" "$APP_PATH/Contents/Resources/AppIcon.icns"
cp "$SOURCE_DIR/Resources/TightVNC-GPL-2.0.txt" "$APP_PATH/Contents/Resources/TightVNC-GPL-2.0.txt"
cp "$SOURCE_DIR/THIRD_PARTY_NOTICES.md" "$APP_PATH/Contents/Resources/ThirdPartyNotices.txt"
cp "$SOURCE_DIR/Vendor/swift-rfb/LICENSE" "$APP_PATH/Contents/Resources/swift-rfb-MIT-LICENSE.txt"
cp "$SOURCE_DIR/.build/checkouts/KDBXKit/LICENSE" "$APP_PATH/Contents/Resources/KDBXKit-LICENSE.txt"
cp "$SOURCE_DIR/.build/checkouts/KDBXKit/Sources/CArgon2/LICENSE" "$APP_PATH/Contents/Resources/Argon2-LICENSE.txt"
cp "$SOURCE_DIR/.build/checkouts/swift-crypto/LICENSE.txt" "$APP_PATH/Contents/Resources/swift-crypto-LICENSE.txt"
cp "$SOURCE_DIR/.build/checkouts/swift-log/LICENSE.txt" "$APP_PATH/Contents/Resources/swift-log-LICENSE.txt"
cp "$SOURCE_DIR/.build/checkouts/swift-asn1/LICENSE.txt" "$APP_PATH/Contents/Resources/swift-asn1-LICENSE.txt"
cp "$SOURCE_DIR/.build/checkouts/swift-crypto/NOTICE.txt" "$APP_PATH/Contents/Resources/swift-crypto-NOTICE.txt"
cp "$SOURCE_DIR/.build/checkouts/swift-log/NOTICE.txt" "$APP_PATH/Contents/Resources/swift-log-NOTICE.txt"
cp "$SOURCE_DIR/.build/checkouts/swift-asn1/NOTICE.txt" "$APP_PATH/Contents/Resources/swift-asn1-NOTICE.txt"
cp -R "$BIN_DIR/KDBXKit_KDBXKit.bundle" "$APP_PATH/Contents/Resources/"
printf 'APPL????' > "$APP_PATH/Contents/PkgInfo"

codesign --force --deep --sign - --timestamp=none "$APP_PATH"
ditto -c -k --sequesterRsrc --keepParent "$APP_PATH" "$ZIP_PATH"

printf 'Built %s\nPackaged %s\n' "$APP_PATH" "$ZIP_PATH"
