#!/bin/zsh
# 編譯「拉直.app」
#   ./build.sh            編譯到 build/拉直.app（本機架構）
#   ./build.sh universal  編譯 Apple Silicon + Intel 通用版
#   ./build.sh install    編譯並安裝到 /Applications
#   ./build.sh dist       編譯通用版並打包成 build/Straighten-<版本>.zip
set -euo pipefail
cd "$(dirname "$0")"

VERSION="1.0.2"
BUNDLE_ID="io.github.butyroger.straighten"
APP="build/拉直.app"
MODE="${1:-}"
MIN_OS="12.0"

rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

BIN="$APP/Contents/MacOS/Straighten"
if [[ "$MODE" == "universal" || "$MODE" == "dist" ]]; then
  for arch in arm64 x86_64; do
    swiftc -O -swift-version 5 -target "$arch-apple-macos$MIN_OS" Sources/main.swift -o "build/Straighten-$arch"
  done
  lipo -create build/Straighten-arm64 build/Straighten-x86_64 -output "$BIN"
  rm build/Straighten-arm64 build/Straighten-x86_64
else
  swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos$MIN_OS" Sources/main.swift -o "$BIN"
fi

# 圖示
ICONSET=build/AppIcon.iconset
mkdir -p "$ICONSET"
swift Sources/MakeIcon.swift build/icon.png
for s in 16 32 128 256 512; do
  sips -z $s $s build/icon.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) build/icon.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET" build/icon.png

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>Straighten</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleName</key><string>拉直</string>
  <key>CFBundleDisplayName</key><string>拉直</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleDevelopmentRegion</key><string>zh_TW</string>
  <key>LSMinimumSystemVersion</key><string>$MIN_OS</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.graphics-design</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHumanReadableCopyright</key><string>© 2026 butyroger · MIT License</string>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key><string>圖片與 PDF</string>
      <key>CFBundleTypeRole</key><string>Editor</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key>
      <array><string>public.image</string><string>com.adobe.pdf</string></array>
    </dict>
  </array>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP"
echo "已編譯：$APP"

case "$MODE" in
  install)
    rm -rf "/Applications/拉直.app"
    cp -R "$APP" /Applications/
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "/Applications/拉直.app"
    echo "已安裝：/Applications/拉直.app"
    ;;
  dist)
    ditto -c -k --keepParent "$APP" "build/Straighten-$VERSION.zip"
    echo "已打包：build/Straighten-$VERSION.zip"
    ;;
esac
