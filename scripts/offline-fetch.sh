#!/bin/sh 
#Author: LiBO 2026/11/18
# 提前下载 OTA preinstall 钩子本来要自己下的 GitHub/Radxa 产物，
# 让那些网络到不了这些主机的板子也能离线完成预置。
#
# 跑在*笔记本*上（或任何能通过 OFFLINE_PROXY 上 GitHub 的机器），不是板子上。
# 板子的 preinstall 钩子运行在清空的环境里——没有代理、没有 token——所以它的下载
# 没法走代理，只能提前放好。本脚本是"下载"那一半；offline-preload.sh 是"放到板子上"
# 那一半，本脚本会把后者一并打进 bundle，让 bundle 自包含。
#
#   scripts/offline-fetch.sh                 # 写出 ./offline-bundle/ + ./offline-bundle.tar.gz
#   scp offline-bundle.tar.gz ts@BOARD:/tmp/
#   ssh ts@BOARD 'tar -xzf /tmp/offline-bundle.tar.gz -C /tmp'
#   ssh ts@BOARD 'sudo sh /tmp/offline-bundle/offline-preload.sh --install'
#
# 版本号在这里不写死。ONNX Runtime、NPU 运行时和 GStreamer 插件来自 Cargo.toml 的
# [workspace.metadata.*]——和钩子模板用的是同一个 pin；rkaiq 的 .deb 来自
# scripts/setup-rkaiq.sh，MPP/RGA 的来自 scripts/setup-gstreamer.sh，那是它们唯一被
# pin 的地方。让本脚本和这些文件待在同一个仓库里。
#
#   OFFLINE_PROXY       下载用的代理（默认 http://127.0.0.1:7897）；端口不通或设为空则直连
#   OFFLINE_LAN_IP      板子连这台笔记本用的地址——WSL2 下必填，其它环境自动探测
#   OFFLINE_PROXY_PORT  代理端口（默认 7897）
#   OFFLINE_NO_PROXY    设为 1 时不计算板端代理（bundle 带 apt 本地包时用）
#   OFFLINE_APT_TARBALL 若指向 offline-fetch-apt.sh 的产物，就并进 bundle 的 apt/
#   OUT                 bundle 输出目录（默认：./offline-bundle）
#   BOARD               若设置，把 tarball scp 到这里，例如 ts@192.168.1.60
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

OFFLINE_PROXY="${OFFLINE_PROXY-http://127.0.0.1:7897}"
OUT="${OUT:-$ROOT/offline-bundle}"
BOARD="${BOARD:-}"

say() { printf 'offline-fetch: %s\n' "$*"; }
die() { printf 'offline-fetch: %s\n' "$*" >&2; exit 1; }

# 代理端口通就走代理；不通（或 OFFLINE_PROXY 显式设为空）就直连。
# 直连必须带 --noproxy '*'：shell 里可能残留一个指向已关闭代理的 http_proxy，
# 不加的话 curl 会继续走那个死代理。
proxy_reachable() {
    [ -n "$OFFLINE_PROXY" ] || return 1
    rc=0
    curl -s -o /dev/null --noproxy '*' --connect-timeout 2 --max-time 3 "$1" || rc=$?
    # 7 = 连不上（端口没人监听），28 = 超时；其余（含 Clash 对裸请求回 400）都算端口可用。
    [ "$rc" -ne 7 ] && [ "$rc" -ne 28 ]
}

if proxy_reachable "$OFFLINE_PROXY"; then
    say "using proxy $OFFLINE_PROXY"
    CURL_PROXY=1
else
    if [ -n "$OFFLINE_PROXY" ]; then
        say "proxy $OFFLINE_PROXY unreachable — downloading directly"
    else
        say "OFFLINE_PROXY is empty — downloading directly"
    fi
    CURL_PROXY=0
fi

curl_proxy() {
    if [ "$CURL_PROXY" = 1 ]; then
        curl --proxy "$OFFLINE_PROXY" "$@"
    else
        curl --noproxy '*' "$@"
    fi
}

# 笔记本的局域网 IPv4——*板子*连这台机器用的地址。在 NAT 过的虚拟机里猜不到：
# WSL2 给的是板子永远够不到的 NAT 地址，所以那里我们拒绝去猜、要求改用 OFFLINE_LAN_IP。
lan_ip() {
    if grep -qi microsoft /proc/version 2>/dev/null; then
        return 0
    fi
    ip -4 route get 1.1.1.1 2>/dev/null \
        | awk '{for (i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}' \
        || hostname -I 2>/dev/null | awk '{print $1}'
}

# 同一个 Clash 实例同时服务本地下载（127.0.0.1）和板子（局域网地址），
# 所以一个端口两边都覆盖。用 OFFLINE_PROXY_PORT 覆盖。
#
# 板端代理是可选的：bundle 里带了 apt 本地包时，板子不需要代理。
# OFFLINE_NO_PROXY=1 跳过代理计算（也就不要求 OFFLINE_LAN_IP）；默认仍按老办法
# 从笔记本 LAN 地址推算，行为不变。
PROXY_PORT="${OFFLINE_PROXY_PORT:-7897}"
if [ "${OFFLINE_NO_PROXY:-0}" = 1 ]; then
    BOARD_PROXY=""
    NO_PROXY_BOARD=""
else
    LAN_IP="${OFFLINE_LAN_IP:-$(lan_ip)}"
    [ -n "$LAN_IP" ] || die "could not detect this laptop's LAN IP (or this is WSL2, which cannot).
  Set OFFLINE_LAN_IP=<the-address-the-board-reaches>, or OFFLINE_NO_PROXY=1 if the bundle
  carries an apt bundle and the board needs no proxy."
    LAN_SUBNET="$(printf '%s' "$LAN_IP" | sed 's/[0-9][0-9]*$/0\/24/')"
    BOARD_PROXY="http://${LAN_IP}:${PROXY_PORT}"
    NO_PROXY_BOARD="api.github.com,127.0.0.1,localhost,${LAN_SUBNET}"
fi

# 打印 Cargo.toml 里 TOML 段 `[section]` 中 `key` 的值。
toml_get() {
    section="$1" key="$2"
    awk -v sec="[$section]" -v k="$key" '
        $0 == sec { insec = 1; next }
        /^\[/ && insec { exit }
        insec && $0 ~ "^" k "[[:space:]]*=" {
            line = $0
            sub(/^[^"]*"/, "", line)
            sub(/".*/, "", line)
            print line
            exit
        }
    ' Cargo.toml
}

ONNX_VERSION="$(toml_get workspace.metadata.onnxruntime target)"
NPU_RUNTIME="$(toml_get workspace.metadata.rknpu runtime)"
GST_REPO="$(toml_get workspace.metadata.gst-plugins repo)"
GST_VERSION="$(toml_get workspace.metadata.gst-plugins version)"

# rkaiq 没有 workspace metadata；它的 pin 只存在于 setup-rkaiq.sh。eval 这三行
# 字面赋值（它们是静态的、可信的），让 URL 和它保持同步。
eval "$(sed -n '/^POOL=/p; /^RKAIQ_DEB=/p; /^IQ_DEB=/p' scripts/setup-rkaiq.sh)"

# MPP/RGA 的 pin 同理，只存在于 setup-gstreamer.sh。
eval "$(sed -n '/^MPP_VERSION=/p; /^RGA_VERSION=/p; /^RADXA_POOL=/p' scripts/setup-gstreamer.sh)"

[ -n "$ONNX_VERSION" ] && [ -n "$NPU_RUNTIME" ] && [ -n "$GST_REPO" ] && [ -n "$GST_VERSION" ] \
    || die "could not read pins from Cargo.toml"
[ -n "${RKAIQ_DEB:-}" ] && [ -n "${IQ_DEB:-}" ] \
    || die "could not read rkaiq pins from scripts/setup-rkaiq.sh"
[ -n "${MPP_VERSION:-}" ] && [ -n "${RGA_VERSION:-}" ] && [ -n "${RADXA_POOL:-}" ] \
    || die "could not read MPP/RGA pins from scripts/setup-gstreamer.sh"

rm -rf "$OUT"
mkdir -p "$OUT"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# 1) ONNX Runtime——唯一的致命依赖。只保留真正的共享库，方式和
#    setup-board.sh 的 install_onnxruntime 一样（`find ... -type f` 跳过软链）。
ONNX_TGZ="onnxruntime-linux-aarch64-${ONNX_VERSION}.tgz"
ONNX_URL="https://github.com/microsoft/onnxruntime/releases/download/v${ONNX_VERSION}/${ONNX_TGZ}"
say "fetching ${ONNX_URL}"
curl_proxy -fsSL --max-time 300 -o "$work/$ONNX_TGZ" "$ONNX_URL"
tar -xzf "$work/$ONNX_TGZ" -C "$work"
ONNX_SO="$(find "$work" -name 'libonnxruntime.so*' -type f | head -1)"
[ -n "$ONNX_SO" ] || die "no libonnxruntime.so in $ONNX_TGZ"
install -m 0644 "$ONNX_SO" "$OUT/$(basename "$ONNX_SO")"

# 2) GStreamer 插件 + 它发布的 sha256（钩子校验的是同一个和）。
GST_TGZ="microduck-gst-plugins-${GST_VERSION}-aarch64.tar.gz"
GST_BASE="https://github.com/${GST_REPO}/releases/download/${GST_VERSION}"
say "fetching ${GST_BASE}/${GST_TGZ}"
curl_proxy -fsSL --max-time 300 -o "$OUT/$GST_TGZ" "$GST_BASE/$GST_TGZ"
curl_proxy -fsSL --max-time 60 -o "$OUT/$GST_TGZ.sha256" "$GST_BASE/$GST_TGZ.sha256"
( cd "$OUT" && sha256sum -c "$GST_TGZ.sha256" )

# 3) rkaiq 相机引擎 + IQ 调优数据。
for url in "$RKAIQ_DEB" "$IQ_DEB"; do
    say "fetching $url"
    curl_proxy -fsSL --max-time 300 -o "$OUT/$(basename "$url")" "$url"
done

# 4) Rockchip MPP/RGA userspace——GStreamer 的 mpph264enc 链接的就是它们，Debian 没有。
#    setup-gstreamer.sh 里这两条 curl 不走代理，所以必须提前放好；缺了插件会静默不注册。
MPP_DEB="librockchip-mpp1_${MPP_VERSION}_arm64.deb"
RGA_DEB="librga2_${RGA_VERSION}_arm64.deb"
for url in "$RADXA_POOL/m/mpp/$MPP_DEB" "$RADXA_POOL/libr/librga/$RGA_DEB"; do
    say "fetching $url"
    curl_proxy -fsSL --max-time 300 -o "$OUT/$(basename "$url")" "$url"
done

# 5) NPU 运行时。钩子会检查它是超过 1MB 的真 aarch64 ELF，所以这里也用同样的
#    方式校验，而不是把代理错误页打包进去。
NPU_URL="https://raw.githubusercontent.com/airockchip/rknn-toolkit2/${NPU_RUNTIME}/rknpu2/runtime/Linux/librknn_api/aarch64/librknnrt.so"
say "fetching $NPU_URL"
curl_proxy -fsSL --max-time 300 -o "$OUT/librknnrt.so" "$NPU_URL"
case "$(head -c 20 "$OUT/librknnrt.so" | od -An -tx1 | tr -d ' \n')" in
    7f454c46*) ;;
    *) die "librknnrt.so is not an ELF object — a proxy error page, most likely" ;;
esac
[ "$(wc -c < "$OUT/librknnrt.so")" -gt 1000000 ] || die "librknnrt.so came back too small"

# 把 pin 记下来给 offline-preload.sh 去盖章，让章永远不会偏离这个 bundle 真正下载到的东西——
# 外加板端代理，它由本机 LAN 地址推出来，这样 bundle 换台笔记本也能用，而不是烙死一个 IP。
{
    echo "ONNX_SO=$(basename "$ONNX_SO")"
    echo "GST_VERSION=$GST_VERSION"
    echo "NPU_RUNTIME=$NPU_RUNTIME"
    echo "RKAIQ_DEB=$(basename "$RKAIQ_DEB")"
    echo "IQ_DEB=$(basename "$IQ_DEB")"
    echo "MPP_DEB=$MPP_DEB"
    echo "RGA_DEB=$RGA_DEB"
    echo "OFFLINE_BOARD_PROXY=$BOARD_PROXY"
    echo "OFFLINE_NO_PROXY=$NO_PROXY_BOARD"
} > "$OUT/manifest.env"
if [ -n "$BOARD_PROXY" ]; then
    say "board proxy will be $BOARD_PROXY (set OFFLINE_LAN_IP on this machine to change it)"
else
    say "no board proxy (OFFLINE_NO_PROXY=1)"
fi

# 让 bundle 自包含：带上它配套的 preload 脚本。
install -m 0755 "$ROOT/scripts/offline-preload.sh" "$OUT/offline-preload.sh"

# 板子的 raw.githubusercontent.com 连不上，provision.sh / setup-board.sh 要 fetch 的
# 兄弟脚本和 deploy/audio 源码必须跟着 bundle 走，否则全新板子会卡在第一个 fetch。
mkdir -p "$OUT/repo/scripts" "$OUT/repo/deploy/audio/aic3x-dkms"
for f in setup-board.sh migrate-network.sh setup-gstreamer.sh setup-rkaiq.sh install.sh; do
    install -m 0755 "$ROOT/scripts/$f" "$OUT/repo/scripts/$f"
done
install -m 0644 "$ROOT/scripts/rkaiq-modinfo-shim.c" "$OUT/repo/scripts/rkaiq-modinfo-shim.c"
for f in i2c3-pihat.dts aic3104-i2c3.dts aic3104-init.sh \
         aic3x-dkms/dkms.conf aic3x-dkms/Makefile aic3x-dkms/tlv320aic3x.c \
         aic3x-dkms/tlv320aic3x.h aic3x-dkms/tlv320aic3x-i2c.c; do
    install -m 0644 "$ROOT/deploy/audio/$f" "$OUT/repo/deploy/audio/$f"
done
say "repo files: scripts + deploy/audio"

# install.sh 在验证第一个 release 之前必须先拿到信任公钥和两份配置，它从
# raw.githubusercontent.com 取——板子上那个域名连不上。带上它们，让 install.sh
# 的 fetch 能走本地副本（见 scripts/install.sh 的 fetch_repo_file）。
mkdir -p "$OUT/repo/deploy/trusted_keys"
install -m 0644 "$ROOT/deploy/updater.toml" "$ROOT/deploy/robotd.toml" "$OUT/repo/deploy/"
for f in "$ROOT"/deploy/trusted_keys/*.pub; do
    install -m 0644 "$f" "$OUT/repo/deploy/trusted_keys/$(basename "$f")"
done
say "repo files: deploy keys + config"

# 可选的 apt 离线包：把 offline-fetch-apt.sh 的产出（一个 offline-apt/ 目录的 tarball）
# 并进 bundle 的 apt/。有它时 preload 走本地源，不需要板端代理。
if [ -n "${OFFLINE_APT_TARBALL:-}" ]; then
    [ -f "$OFFLINE_APT_TARBALL" ] || die "OFFLINE_APT_TARBALL is not a file: $OFFLINE_APT_TARBALL"
    mkdir -p "$OUT/apt"
    tar -xzf "$OFFLINE_APT_TARBALL" -C "$OUT/apt" --strip-components=1
    say "apt bundle merged: $(du -sh "$OUT/apt" | cut -f1)"
fi

tar -czf "$OUT.tar.gz" -C "$(dirname "$OUT")" "$(basename "$OUT")"
say "bundle ready: $OUT (packed as $OUT.tar.gz)"

if [ -n "$BOARD" ]; then
    say "scp to $BOARD"
    scp "$OUT.tar.gz" "$BOARD:/tmp/"
fi
