#!/bin/bash
# 构建 PressureHUD.app（无需 Xcode，仅需 Command Line Tools）
set -e
cd "$(dirname "$0")"

APP="PressureHUD.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>PressureHUD</string>
  <key>CFBundleDisplayName</key><string>内存压力监视</string>
  <key>CFBundleIdentifier</key><string>local.pressurehud</string>
  <key>CFBundleExecutable</key><string>PressureHUD</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>12.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST

clang -fobjc-arc -O2 -Wall -Wno-unused-parameter \
  -framework Cocoa -framework IOKit -framework CoreFoundation \
  PressureHUD.m -o "$APP/Contents/MacOS/PressureHUD"

codesign --force --deep --sign - "$APP" 2>/dev/null || echo "(临时签名跳过，本机可直接运行)"
echo "✓ 构建完成: $(pwd)/$APP"
echo "  运行:     open $(pwd)/$APP"
echo "  自检:     ./$APP/Contents/MacOS/PressureHUD --selftest"
