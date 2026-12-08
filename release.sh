#!/usr/bin/env bash
# UU加速器 · 一键闭环：推送 → GitHub Actions 编译 → 下载 IPA 产物
# 用法：
#   REPO_OWNER=<owner> REPO_NAME=<repo> github_token_2=<token> bash release.sh
#   （若 python3 不在 PATH，可加 PYTHON=<python可执行文件路径>）
set -euo pipefail
cd "$(dirname "$0")"

: "${github_token_2:?请设置环境变量 github_token_2}"
OWNER="${REPO_OWNER:?请设置 REPO_OWNER}"
REPO="${REPO_NAME:?请设置 REPO_NAME}"
BRANCH="${BRANCH:-main}"
PY="${PYTHON:-$(command -v python3 || command -v python || echo python)}"
AUTH="Authorization: Bearer ${github_token_2}"
API="https://api.github.com"

json_get() {
  # $1=json 字符串  $2=python 表达式（从变量 d 取值）
  printf '%s' "$1" | "$PY" -c "import sys,json; d=json.load(sys.stdin); print($2)" 2>/dev/null || true
}

# 1. 推送代码
if [ ! -d .git ]; then
  git init -q
  git symbolic-ref HEAD refs/heads/main
fi
git add -A
git -c user.name="UU Builder" -c user.email="builder@local" \
  commit -m "release: build UU加速器 IPA" 2>/dev/null || true

REMOTE="https://x-access-token:${github_token_2}@github.com/${OWNER}/${REPO}.git"
git remote remove origin 2>/dev/null || true
git remote add origin "$REMOTE"
git push -u origin "$BRANCH"
git remote set-url origin "https://github.com/${OWNER}/${REPO}.git"
echo "PUSHED"

# 2. 等待 Actions 构建完成
echo "等待 GitHub Actions 编译 IPA..."
RUN_ID=""
CONCLUSION=""
for i in $(seq 1 90); do
  RUNS=$(curl -sS -H "$AUTH" "$API/repos/${OWNER}/${REPO}/actions/runs?branch=${BRANCH}&per_page=1")
  RUN_ID=$(json_get "$RUNS" 'd["workflow_runs"][0]["id"] if d.get("workflow_runs") else ""')
  STATUS=$(json_get "$RUNS" 'd["workflow_runs"][0]["status"] if d.get("workflow_runs") else ""')
  CONCLUSION=$(json_get "$RUNS" 'd["workflow_runs"][0].get("conclusion") or "" if d.get("workflow_runs") else ""')
  if [ -n "$RUN_ID" ] && [ -n "$CONCLUSION" ]; then
    break
  fi
  sleep 10
done

if [ -z "$RUN_ID" ]; then
  echo "ERROR: 未找到 workflow run，请确认仓库已启用 Actions" >&2
  exit 1
fi
if [ "$CONCLUSION" != "success" ]; then
  echo "ERROR: Actions 构建未成功（$CONCLUSION），日志：https://github.com/${OWNER}/${REPO}/actions/runs/${RUN_ID}" >&2
  exit 1
fi

# 3. 下载 IPA artifact
ARTS=$(curl -sS -H "$AUTH" "$API/repos/${OWNER}/${REPO}/actions/runs/${RUN_ID}/artifacts")
URL=$(json_get "$ARTS" 'next((a["archive_download_url"] for a in d.get("artifacts",[]) if a["name"]=="UU加速器-IPA"), "")')
if [ -z "$URL" ]; then
  echo "ERROR: 未找到 UU加速器-IPA artifact" >&2
  exit 1
fi

mkdir -p build
curl -sSL -H "$AUTH" -o build/artifact.zip "$URL"
"$PY" - <<'PY'
import os, zipfile
base = os.getcwd()
out = os.path.join(base, "build", "ipa_out")
os.makedirs(out, exist_ok=True)
with zipfile.ZipFile(os.path.join(base, "build", "artifact.zip")) as z:
    z.extractall(out)
for root, _, files in os.walk(out):
    for f in files:
        if f.lower().endswith(".ipa"):
            print(os.path.join(root, f))
PY
