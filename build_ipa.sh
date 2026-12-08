#!/usr/bin/env bash
# UU加速器 · 一键构建 IPA
# 运行环境：macOS + Xcode（命令行工具）
# 用法：
#   TEAM_ID=你的TeamID REPO_OWNER=xxx REPO_NAME=yyy ./build_ipa.sh
set -euo pipefail
cd "$(dirname "$0")"

PROJECT="UU加速器.xcodeproj"
SCHEME="UU加速器"
CONFIG="${CONFIGURATION:-Release}"
OUT="${OUT_DIR:-build}"
TEAM_ID="${TEAM_ID:-}"
PROFILE_NAME="${PROFILE_NAME:-}"

rm -rf "$OUT"
mkdir -p "$OUT/archive" "$OUT/export"

# 若未设置 TEAM_ID / PROFILE_NAME，ExportOptions.plist 中的占位符需手工替换。
if [ -n "$TEAM_ID" ]; then
  /usr/libexec/PlistBuddy -c "Set :teamID $TEAM_ID" ExportOptions.plist
fi
if [ -n "$PROFILE_NAME" ]; then
  /usr/libexec/PlistBuddy -c "Set :provisioningProfiles:com.netease.cnuu $PROFILE_NAME" ExportOptions.plist
fi

# AX 路线：全 arm64e + Manual 签名 + get-task-allow entitlement。
# 必须把 TEAM_ID 传给构建设置，否则 DEVELOPMENT_TEAM 为空，签名无效。
DEV_TEAM_ARGS=()
if [ -n "$TEAM_ID" ]; then
  DEV_TEAM_ARGS=(DEVELOPMENT_TEAM="$TEAM_ID")
fi

xcodebuild -project "$PROJECT" -scheme "$SCHEME" -configuration "$CONFIG" \
  -destination 'generic/platform=iOS' \
  -archivePath "$OUT/archive/UU加速器.xcarchive" \
  "${DEV_TEAM_ARGS[@]}" \
  clean archive

xcodebuild -exportArchive \
  -archivePath "$OUT/archive/UU加速器.xcarchive" \
  -exportPath "$OUT/export" \
  -exportOptionsPlist ExportOptions.plist

IPA=""
for f in "$OUT"/export/*.ipa; do
  [ -e "$f" ] && IPA="$f"
done
if [ -z "$IPA" ]; then
  echo "IPA_EXPORT_FAILED" >&2
  exit 1
fi
echo "IPA=$IPA"
