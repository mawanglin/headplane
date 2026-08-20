#!/bin/bash
# 上传文件到当前仓库的 Release（GitHub Actions 与 Gitea Actions 通用）
# 用法: bash .github/scripts/upload-release.sh <file> [file...]
# 环境变量: GITHUB_TOKEN(必), GITHUB_REF_NAME(tag), GITHUB_REPOSITORY,
#           GITHUB_SERVER_URL / GITHUB_API_URL（平台自动识别）
set -euo pipefail

TAG="${GITHUB_REF_NAME:-}"
[ -n "$TAG" ] || { echo "错误: GITHUB_REF_NAME 未设置" >&2; exit 1; }
[ -n "${GITHUB_TOKEN:-}" ] || { echo "错误: GITHUB_TOKEN 未设置" >&2; exit 1; }
[ $# -gt 0 ] || { echo "用法: $0 <file> [file...]" >&2; exit 1; }

# 平台自适应 API 地址
SERVER_URL="${GITHUB_SERVER_URL:-}"
if [ -n "$SERVER_URL" ] && [ "$SERVER_URL" != "https://github.com" ]; then
	# Gitea 实例：创建 release 和上传资产走同一个 API 域名
	API="${GITHUB_API_URL:-${SERVER_URL}/api/v1}"
	UPLOAD_API="$API"
	ACCEPT="application/json"
else
	# GitHub：上传资产必须走独立的 uploads.github.com，api.github.com 上没有这个路径
	API="${GITHUB_API_URL:-https://api.github.com}"
	UPLOAD_API="https://uploads.github.com"
	ACCEPT="application/vnd.github+json"
fi
REPO="${GITHUB_REPOSITORY}"
AUTH="Authorization: token ${GITHUB_TOKEN}"

echo "==> 平台 API: $API (repo: $REPO, tag: $TAG)"

# 1. 创建 Release（已存在则复用）
RELEASE_ID=""
CREATE_RESP=$(curl -sS -X POST "$API/repos/$REPO/releases" \
	-H "$AUTH" -H "Accept: $ACCEPT" \
	-d "{\"tag_name\":\"$TAG\",\"name\":\"$TAG\",\"generate_release_notes\":true}" 2>/dev/null || true)
RELEASE_ID=$(echo "$CREATE_RESP" | python3 -c "import json,sys
try: print(json.load(sys.stdin).get('id',''))
except Exception: print('')" 2>/dev/null || true)

if [ -z "$RELEASE_ID" ]; then
	echo "==> Release 已存在，获取现有 ID"
	GET_RESP=$(curl -sS "$API/repos/$REPO/releases/tags/$TAG" -H "$AUTH" -H "Accept: $ACCEPT" 2>/dev/null || true)
	RELEASE_ID=$(echo "$GET_RESP" | python3 -c "import json,sys
try: print(json.load(sys.stdin)['id'])
except Exception: print('')" 2>/dev/null || true)
fi

if [ -z "$RELEASE_ID" ]; then
	echo "错误: 无法创建/获取 Release（检查 token 权限）" >&2
	echo "响应: $CREATE_RESP" >&2
	exit 1
fi
echo "==> Release ID: $RELEASE_ID"

# 2. 上传资产
FAILED=0
for f in "$@"; do
	[ -f "$f" ] || { echo "跳过(不存在): $f"; continue; }
	NAME=$(basename "$f")
	echo "==> 上传 $NAME"
	CODE=$(curl -sS -o /dev/null -w "%{http_code}" -X POST \
		"$UPLOAD_API/repos/$REPO/releases/$RELEASE_ID/assets?name=$NAME" \
		-H "$AUTH" -H "Accept: $ACCEPT" \
		-H "Content-Type: application/octet-stream" \
		--data-binary "@$f" || true)
	echo "   HTTP $CODE"
	# 409 = 同名资产已存在（重跑场景），视为成功
	[ "$CODE" = "201" ] || [ "$CODE" = "200" ] || [ "$CODE" = "409" ] || FAILED=1
done

[ "$FAILED" -eq 0 ] || { echo "有资产上传失败" >&2; exit 1; }
echo "✅ Release 资产上传完成"
