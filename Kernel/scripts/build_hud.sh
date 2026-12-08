#!/usr/bin/env bash
# 编译 HUDSpringBoard.dylib（在 SpringBoard 内运行的野生窗口悬浮球）。
# 依赖：macOS + Xcode + theos 或 clang（需 iOS SDK 与 SpringBoard 私有头文件）。
# 产物拷到 App Bundle/Frameworks/HUDSpringBoard.dylib。
set -euo pipefail
cd "$(dirname "$0")/.."

SDK="${SDK:-$(xcrun --sdk iphoneos --show-sdk-path)}"
CC="${CC:-$(xcrun -f clang)}"
OUT="${OUT:-Vendor/KXP/build/hud}"
mkdir -p "$OUT"

SRC="Vendor/KXP/hud/HUDSpringBoard.m"
"$CC" -arch arm64e -isysroot "$SDK" \
  -dynamiclib -fobjc-arc -fobjc-runtime=ios-16.0 \
  -I"$SDK/usr/include" \
  -o "$OUT/HUDSpringBoard.dylib" "$SRC" \
  -framework Foundation -framework UIKit -framework QuartzCore

echo "BUILT=$OUT/HUDSpringBoard.dylib"
echo "COPY_TO=UU加速器/Frameworks/HUDSpringBoard.dylib"
