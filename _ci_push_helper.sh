#!/usr/bin/env bash
# 内部推送辅助：读取环境变量 GITHUB_TOKEN_2，提交并推送到 GitHub。
# 由 Claude Code 调用；令牌不会出现在命令行或日志中。
set -euo pipefail
cd "$(dirname "$0")"

TOKEN="${GITHUB_TOKEN_2:-}"
if [ -z "$TOKEN" ]; then
  echo "ERROR: GITHUB_TOKEN_2 not set"
  exit 1
fi

OWNER=2034200934
REPO=uu-accelerator
REMOTE_URL="https://x-access-token:${TOKEN}@github.com/${OWNER}/${REPO}.git"

git add -A
if ! git diff --cached --quiet; then
  git -c user.name="UU Builder" -c user.email="builder@local" \
    commit -m "feat: complete UU accelerator chain (touch/lease/teardown/keepalive)"
fi

git remote remove origin 2>/dev/null || true
git remote add origin "$REMOTE_URL"
git push -u origin HEAD:main

# 清除 URL 中的明文令牌
git remote set-url origin "https://github.com/${OWNER}/${REPO}.git"
echo "PUSH_OK"
