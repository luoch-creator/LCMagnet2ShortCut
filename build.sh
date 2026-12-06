#!/bin/bash
# 编译 PakToShortcuts.dylib（arm64 iOS）
# 需要 Xcode（只要 Command Line Tools 不够，必须有 iphoneos SDK）
set -euo pipefail

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
echo "iOS SDK: $SDK"

xcrun --sdk iphoneos clang \
  -arch arm64 \
  -dynamiclib \
  -isysroot "$SDK" \
  -framework Foundation \
  -framework UIKit \
  -framework WebKit \
  -framework SafariServices \
  -fobjc-arc \
  -O2 \
  -install_name "@rpath/PakToShortcuts.dylib" \
  -o PakToShortcuts.dylib \
  PakToShortcuts.m

# ad-hoc 签名即可：LiveContainer 的「签名」按钮会用你的证书对全部 tweak 重签
codesign -s - PakToShortcuts.dylib

echo
echo "完成：$(ls -la PakToShortcuts.dylib | awk '{print $5}') 字节"
shasum -a 256 PakToShortcuts.dylib
