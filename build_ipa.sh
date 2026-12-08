#!/usr/bin/env bash
# UU加速器 · 本地一键构建 IPA（与 .github/workflows/build-ipa.yml 同一条流水线）
#
# 旧版只做 archive + exportArchive：既不编译 KXP 后端，也不把
# libKXP.dylib / HUDSpringBoard.dylib 塞进 Frameworks，本地出来的包
# 运行时只会打印 "KXP dylib unavailable"，自治 HUD 完全不存在。
#
# 用法：
#   ./build_ipa.sh              # 产出 build/UU加速器.ipa（ad-hoc 签名）
#   SIGN_IDENTITY="iPhone Distribution: xxx (TEAMID)" ./build_ipa.sh
set -euo pipefail
cd "$(dirname "$0")"

PROJECT="UU加速器.xcodeproj"
SCHEME="UU加速器"
APP_NAME="UU加速器"
CONFIG="${CONFIGURATION:-Release}"
OUT="${OUT_DIR:-build}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"     # 默认 ad-hoc，装机后再用 zsign 重签

rm -rf "$OUT"
mkdir -p "$OUT"

echo "== 1/4 build KXP backend (libKXP + HUDSpringBoard, arm64+arm64e) =="
bash Kernel/scripts/build_kxp.sh

echo "== 2/4 archive unsigned app =="
xcodebuild -project "$PROJECT" -scheme "$SCHEME" -configuration "$CONFIG" \
  -destination 'generic/platform=iOS' \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  -archivePath "$OUT/UU.xcarchive" clean archive

APP="$OUT/UU.xcarchive/Products/Applications/$APP_NAME.app"
[ -d "$APP" ] || { echo "APP_NOT_FOUND: $APP" >&2; exit 1; }

echo "== 3/4 embed dylibs + arch gate =="
mkdir -p "$APP/Frameworks"
# XPF 偏移源：kernelcache 必须随包，否则 offsets.m 只认 Documents/kernelcache，
# 装机后没有任何通道能把 18.8 MB 文件推进容器（house_arrest 在 Wi-Fi 下不可用）。
if [ -f "UU加速器/kernelcache" ]; then
  cp "UU加速器/kernelcache" "$APP/kernelcache"
elif [ -f "../.tmp_kc/kc_pulled" ]; then
  cp "../.tmp_kc/kc_pulled" "$APP/kernelcache"
  echo "kernelcache: seeded from ../.tmp_kc/kc_pulled"
else
  echo "ERROR: kernelcache missing — offsets will fail at runtime (put IMG4 at UU加速器/kernelcache)" >&2
  exit 1
fi
ls -l "$APP/kernelcache"
for LIB in libKXP HUDSpringBoard; do
  SRC="Kernel/build/kxp/$LIB.dylib"
  [ -f "$SRC" ] || { echo "MISSING: $SRC (KXP build did not produce it)" >&2; exit 1; }
  cp "$SRC" "$APP/Frameworks/"
done

APP_ARCHS="$(lipo -archs "$APP/$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP/Info.plist")")"
echo "app archs: $APP_ARCHS"
for LIB in libKXP HUDSpringBoard; do
  LIB_ARCHS="$(lipo -archs "$APP/Frameworks/$LIB.dylib")"
  echo "$LIB archs: $LIB_ARCHS"
  for ARCH in $APP_ARCHS; do
    case " $LIB_ARCHS " in
      *" $ARCH "*) : ;;
      *) echo "ERROR: $LIB.dylib lacks $ARCH slice (app=$APP_ARCHS lib=$LIB_ARCHS)" >&2; exit 1 ;;
    esac
  done
done

echo "== 4/4 sign + pack =="
find "$APP/Frameworks" -type f -name '*.dylib' -exec codesign -f -s "$SIGN_IDENTITY" {} \;
codesign -f -s "$SIGN_IDENTITY" "$APP"
codesign -vvv --deep --strict "$APP" || true

rm -rf "$OUT/Payload"
mkdir -p "$OUT/Payload"
cp -R "$APP" "$OUT/Payload/"
python3 Kernel/tools/pack_ipa.py "$OUT" "$OUT/$APP_NAME.ipa" Payload

echo "IPA=$OUT/$APP_NAME.ipa"
