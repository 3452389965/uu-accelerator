#!/usr/bin/env bash
# 读取环境变量 github_token_2，推送 Swift 工程到 GitHub 远程仓库
# 用法：
#   github_token_2=xxx REPO_OWNER=owner REPO_NAME=repo ./push_to_remote.sh
set -euo pipefail
cd "$(dirname "$0")"

if [ -z "${github_token_2:-}" ]; then
  echo "ERROR: 环境变量 github_token_2 未设置" >&2
  exit 1
fi

OWNER="${REPO_OWNER:-OWNER}"
REPO="${REPO_NAME:-REPO}"
REMOTE_URL="https://x-access-token:${github_token_2}@github.com/${OWNER}/${REPO}.git"

if [ ! -d .git ]; then
  git init -b main
fi

git add -A
if ! git diff --cached --quiet; then
  git -c user.name="UU Builder" -c user.email="builder@local" \
    commit -m "feat: UU加速器 iOS app (SwiftUI)"
fi

git remote remove origin 2>/dev/null || true
git remote add origin "$REMOTE_URL"
git push -u origin main

# 推送后清除 URL 中的 token，避免明文留在 .git/config
git remote set-url origin "https://github.com/${OWNER}/${REPO}.git"
echo "PUSHED"
