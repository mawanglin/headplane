#!/bin/bash
# headplane 安装包构建脚本（deb + rpm，捆绑 Node 24）
# 用法:
#   ./scripts/package.sh [--arch amd64|arm64] [--node-arch x64|arm64] \
#                        [--version 0.7.0] [--out dist]
# 默认: amd64 / x64 / 版本取自 package.json / dist/
set -euo pipefail

# ---- 参数解析 ----
GO_ARCH=amd64
NODE_ARCH=x64
VERSION=""
OUT_DIR="dist"
while [ $# -gt 0 ]; do
	case "$1" in
		--arch) GO_ARCH=$2; shift 2 ;;
		--node-arch) NODE_ARCH=$2; shift 2 ;;
		--version) VERSION=$2; shift 2 ;;
		--out) OUT_DIR=$2; shift 2 ;;
		*) echo "未知参数: $1" >&2; exit 1 ;;
	esac
done

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# 宿主机架构：Go/Node/nfpm 这些构建工具要在 runner 本机上执行，必须匹配宿主 CPU，
# 不能用 --arch/--node-arch（那是交叉编译的目标架构，产物给别的机器跑）
case "$(uname -m)" in
	x86_64) HOST_GO_ARCH=amd64; HOST_NODE_ARCH=x64 ;;
	aarch64|arm64) HOST_GO_ARCH=arm64; HOST_NODE_ARCH=arm64 ;;
	*) echo "不支持的宿主架构: $(uname -m)" >&2; exit 1 ;;
esac

NODE_VER=v24.19.0
HOST_NODE_DIR=node-$NODE_VER-linux-$HOST_NODE_ARCH
TARGET_NODE_DIR=node-$NODE_VER-linux-$NODE_ARCH
GO_VER=1.25.1
NFPM_VER=2.47.0
[ -n "$VERSION" ] || VERSION=$(python3 -c "import json;print(json.load(open('$REPO_ROOT/package.json'))['version'])")

log() { echo "==> $*"; }

# rpm 架构名映射
RPM_ARCH=$GO_ARCH
[ "$GO_ARCH" = "amd64" ] && RPM_ARCH=x86_64
[ "$GO_ARCH" = "arm64" ] && RPM_ARCH=aarch64

WORK="$(mktemp -d /tmp/hp-pkg.XXXXXX)"
# go mod cache 目录是只读的，直接 rm 会刷屏报错；先放开写权限再清理
trap 'chmod -R u+w "$WORK" 2>/dev/null || true; rm -rf "$WORK" 2>/dev/null || true' EXIT
B="$WORK"
mkdir -p "$B"/tools "$B"/scripts "$B"/empty

log "[1/8] 下载工具链 (宿主执行: Node/$HOST_NODE_ARCH Go/$HOST_GO_ARCH；目标运行时: Node/$NODE_ARCH)"
# download <url> <fallback_url> <out> —— 官方源失败时回退镜像（兼容受限网络）
download() {
	curl -fsSL --retry 2 -o "$3" "$1" 2>/dev/null || curl -fsSL --retry 2 -o "$3" "$2"
}
download "https://nodejs.org/dist/$NODE_VER/$HOST_NODE_DIR.tar.xz" \
	"https://npmmirror.com/mirrors/node/$NODE_VER/$HOST_NODE_DIR.tar.xz" \
	"$B/tools/node-host.tar.xz"
download "https://go.dev/dl/go$GO_VER.linux-$HOST_GO_ARCH.tar.gz" \
	"https://mirrors.aliyun.com/golang/go$GO_VER.linux-$HOST_GO_ARCH.tar.gz" \
	"$B/tools/go.tar.gz"
# 目标运行时与宿主一致时（原生构建）复用同一份下载，避免重复拉取
if [ "$NODE_ARCH" != "$HOST_NODE_ARCH" ]; then
	download "https://nodejs.org/dist/$NODE_VER/$TARGET_NODE_DIR.tar.xz" \
		"https://npmmirror.com/mirrors/node/$NODE_VER/$TARGET_NODE_DIR.tar.xz" \
		"$B/tools/node-target.tar.xz"
fi

log "[2/8] 解压工具链"
tar -xJf "$B/tools/node-host.tar.xz" -C "$B/tools"
tar -xzf "$B/tools/go.tar.gz" -C "$B/tools"
if [ "$NODE_ARCH" = "$HOST_NODE_ARCH" ]; then
	TARGET_NODE_DIR="$HOST_NODE_DIR"
else
	tar -xJf "$B/tools/node-target.tar.xz" -C "$B/tools"
fi
export PATH="$B/tools/$HOST_NODE_DIR/bin:$B/tools/go/bin:$PATH"
export HOME="$B/home" GOCACHE="$B/gocache" GOPATH="$B/gopath" GOMODCACHE="$B/gomod"
# GOARCH 交叉编译目标产物架构；只影响 go build 输出，Go 工具链本身仍是宿主架构可执行
export CGO_ENABLED=0 GOARCH="$GO_ARCH"
# 把 npm/pnpm/npx 的缓存与全局目录全部钉在临时目录，避免写入 $HOME（沙箱/受限环境会拒绝）
export XDG_CACHE_HOME="$B/xdg-cache"
export npm_config_cache="$B/npm-cache"
export npm_config_prefix="$B/npm-prefix"
export npm_config_store_dir="$B/pnpm-store"
export PATH="$B/npm-prefix/bin:$PATH"
echo "   node(host): $(node --version) | go: $(go version) | target: GOARCH=$GO_ARCH node-runtime=$NODE_ARCH"

log "[2.5/8] 安装 nfpm (go install, GOPROXY 自动回退 goproxy.cn)"
# GitHub release 下载端点在中国网络/Gitea runner 常不可达，故用 Go 模块代理安装
export GOPROXY="https://proxy.golang.org,https://goproxy.cn,direct"
mkdir -p "$B/tools/nfpm"
# nfpm 是打包阶段要在宿主机上执行的工具，必须编成宿主架构——覆盖上面导出的目标 GOARCH，
# 否则交叉编译目标为 arm64 时会产出一个在 amd64 runner 上无法执行的 nfpm 二进制
GOARCH="$HOST_GO_ARCH" GOBIN="$B/tools/nfpm" go install github.com/goreleaser/nfpm/v2/cmd/nfpm@v$NFPM_VER
echo "   nfpm: $("$B/tools/nfpm/nfpm" --version)"

log "[3/8] 配置 pnpm (node-linker=hoisted)"
printf 'side-effects-cache = false\npublic-hoist-pattern[]=vue\nnode-linker=hoisted\n' > "$REPO_ROOT/.npmrc"
# npm registry 检测：npmjs.org 不可达时回退 npmmirror（兼容中国网络/Gitea runner）
if ! curl -fsI --max-time 8 https://registry.npmjs.org/ >/dev/null 2>&1; then
	export npm_config_registry="https://registry.npmmirror.com"
	echo "   npm registry: npmmirror.com (npmjs.org 不可达)"
else
	echo "   npm registry: registry.npmjs.org"
fi
if ! npm install -g pnpm@10.4.0 --no-fund --no-audit >"$B/npm-install.log" 2>&1; then
	echo "!!! npm install -g pnpm 失败:" >&2
	tail -30 "$B/npm-install.log" >&2
	exit 1
fi
echo "   pnpm: $(pnpm --version)"

log "[4/8] 构建全部组件 (wasm / app / agent / healthcheck)"
cd "$REPO_ROOT"
if ! ./build.sh --wasm --app --agent --healthcheck >"$B/build.log" 2>&1; then
	echo "!!! build.sh 失败，最后 80 行日志:" >&2
	tail -80 "$B/build.log" >&2
	exit 1
fi
tail -15 "$B/build.log"

log "[5/8] 精简捆绑 Node 运行时"
mkdir -p "$B/node/bin"
cp "$B/tools/$TARGET_NODE_DIR/bin/node" "$B/node/bin/node"

log "[6/8] 组装打包目录"
PKG="$B/pkg"
mkdir -p "$PKG/app"
cp -a build        "$PKG/app/build"
cp -a node_modules "$PKG/app/node_modules"
cp -a drizzle      "$PKG/app/drizzle"
mkdir -p "$PKG/bin"
mv "$PKG/app/build/hp_agent"       "$PKG/bin/hp_agent"
mv "$PKG/app/build/hp_healthcheck" "$PKG/bin/hp_healthcheck"
echo "   app: $(du -sh "$PKG/app" | cut -f1) | agent: $(du -h "$PKG/bin/hp_agent" | cut -f1)"

log "[7/8] 生成 systemd unit / 默认配置 / nfpm 配置 / 安装脚本"
cat > "$B/headplane.service" <<'SERVICE_EOF'
[Unit]
Description=Headplane - Headscale Web UI
Documentation=https://headplane.net
Wants=network-online.target
After=network-online.target headscale.service

[Service]
Type=simple
User=headplane
Group=headplane
WorkingDirectory=/usr/lib/headplane/app
Environment=HEADPLANE_CONFIG_PATH=/etc/headplane/config.yaml
ExecStart=/usr/lib/headplane/node/bin/node /usr/lib/headplane/app/build/server/index.js
Restart=on-failure
RestartSec=5s
TimeoutStopSec=30s

# Hardening
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ProtectControlGroups=true
ProtectKernelModules=true
ProtectKernelTunables=true
ReadWritePaths=/var/lib/headplane

[Install]
WantedBy=multi-user.target
SERVICE_EOF

cat > "$B/config.yaml" <<'CONFIG_EOF'
# Headplane default configuration (installed by the headplane package)
# Edit this file and restart the service: systemctl restart headplane

server:
  host: "0.0.0.0"
  port: 3000

  # The public URL of Headplane (without the /admin prefix).
  # Set this to your real domain / reverse proxy URL.
  base_url: "http://localhost:3000"

  # MUST be changed to a random 32-character string.
  # Generate one with: openssl rand -base64 24 | tr -d '=+/' | cut -c1-32
  cookie_secret: "<change_me_to_something_secure!>"

  # Set to true when serving over HTTPS (reverse proxy with TLS).
  cookie_secure: false
  cookie_max_age: 86400

  # Persistent data directory (created by the package).
  data_path: "/var/lib/headplane"

# The Headplane Agent (bundled) connects to your tailnet to fetch
# node information that the Headscale API does not expose.
integration:
  agent:
    enabled: true
    host_name: "headplane-agent"
    executable_path: "/usr/libexec/headplane/agent"
    work_dir: "/var/lib/headplane/agent"

  # Native (non-container) integration: lets Headplane manage
  # Headscale's config file. Enable when both run on this host.
  proc:
    enabled: false
  docker:
    enabled: false
  kubernetes:
    enabled: false

# Connection to your Headscale server.
# Create an API key with:
#   headscale apikeys create --expiration 90d
headscale:
  url: "http://localhost:8080"
  api_key: "<your-headscale-api-key>"
  # Path to the Headscale config file (for the proc integration above).
  config_path: "/etc/headscale/config.yaml"
CONFIG_EOF

cat > "$B/scripts/postinst" <<'SCRIPT_EOF'
#!/bin/sh
# postinst (deb) / postinstall (rpm) for headplane
set -e

case "$1" in
	configure|1|2)
		;;
	abort-upgrade|abort-remove|abort-deconfigure)
		exit 0
		;;
	*)
		;;
esac

# Create the dedicated system user
if command -v getent >/dev/null 2>&1 && ! getent passwd headplane >/dev/null 2>&1; then
	if command -v useradd >/dev/null 2>&1; then
		useradd --system --home-dir /var/lib/headplane --shell /usr/sbin/nologin headplane 2>/dev/null || true
	fi
fi

# Ensure the data directory exists and is owned by the service user
mkdir -p /var/lib/headplane/agent
chown -R headplane:headplane /var/lib/headplane 2>/dev/null || true
chmod 750 /var/lib/headplane 2>/dev/null || true

# Make sure binaries are executable
chmod 755 /usr/lib/headplane/node/bin/node 2>/dev/null || true
chmod 755 /usr/libexec/headplane/agent /usr/libexec/headplane/healthcheck 2>/dev/null || true

# Register the service
if command -v systemctl >/dev/null 2>&1; then
	systemctl daemon-reload >/dev/null 2>&1 || true
fi

exit 0
SCRIPT_EOF

cat > "$B/scripts/prerm" <<'SCRIPT_EOF'
#!/bin/sh
# prerm (deb) / preremove (rpm) for headplane
set -e

case "$1" in
	remove|0|1)
		;;
	upgrade|2)
		# Keep the service running across upgrades
		exit 0
		;;
	*)
		;;
esac

# Stop the service before removal
if command -v systemctl >/dev/null 2>&1; then
	systemctl stop headplane.service >/dev/null 2>&1 || true
	systemctl disable headplane.service >/dev/null 2>&1 || true
fi

exit 0
SCRIPT_EOF
chmod +x "$B/scripts/postinst" "$B/scripts/prerm"

cat > "$B/nfpm.yaml" <<NFPM_EOF
name: headplane
arch: $GO_ARCH
platform: linux
version: "$VERSION"
section: net
priority: optional
maintainer: Headplane Community Packaging <packaging@headplane.invalid>
description: |
  A feature-complete web UI for Headscale.
  Bundles the Node.js 24 runtime, the Headplane agent and the
  WebSSH WASM module. Manage via: systemctl start headplane
homepage: https://headplane.net
license: MIT

contents:
  - src: $PKG/app/build/
    dst: /usr/lib/headplane/app/build
  - src: $PKG/app/node_modules/
    dst: /usr/lib/headplane/app/node_modules
  - src: $PKG/app/drizzle/
    dst: /usr/lib/headplane/app/drizzle
  - src: $B/node/bin/node
    dst: /usr/lib/headplane/node/bin/node
    file_info:
      mode: 0755
  - src: $PKG/bin/hp_agent
    dst: /usr/libexec/headplane/agent
    file_info:
      mode: 0755
  - src: $PKG/bin/hp_healthcheck
    dst: /usr/libexec/headplane/healthcheck
    file_info:
      mode: 0755
  - src: $B/config.yaml
    dst: /etc/headplane/config.yaml
    type: config|noreplace
  - src: $B/headplane.service
    dst: /usr/lib/systemd/system/headplane.service
  - src: $B/empty
    dst: /var/lib/headplane
    type: dir

# 通用维护脚本（deb 的 postinst/prerm、rpm 的 postinstall/preremove 共用）
scripts:
  postinstall: $B/scripts/postinst
  preremove: $B/scripts/prerm

deb:
  compression: xz

rpm:
  compression: xz
NFPM_EOF

log "[8/8] nfpm 打包 deb + rpm"
mkdir -p "$OUT_DIR"
"$B/tools/nfpm/nfpm" package --config "$B/nfpm.yaml" --packager deb --target "$OUT_DIR/headplane_${VERSION}_${GO_ARCH}.deb"
"$B/tools/nfpm/nfpm" package --config "$B/nfpm.yaml" --packager rpm --target "$OUT_DIR/headplane-${VERSION}-1.${RPM_ARCH}.rpm"

echo "✅ 完成:"
ls -la "$OUT_DIR"
