#!/bin/sh   
#Author: LiBO 2026/11/20
# 把 offline-fetch.sh 下载到的产物放到板子上，让 OTA preinstall 钩子的"已装好"检查
# 全部短路，安装流程永远不用去碰 GitHub。幂等——可放心重复运行。
#
#   scp offline-bundle.tar.gz ts@BOARD:/tmp/
#   ssh ts@BOARD 'tar -xzf /tmp/offline-bundle.tar.gz -C /tmp'
#   ssh ts@BOARD 'sudo sh /tmp/offline-bundle/offline-preload.sh --install'
#
# 不带 `--install` 时它只预置、并打印安装命令。apt 有两条路，按 bundle 内容自动选：
#
#   - bundle 里有 apt/（offline-fetch-apt.sh 的产出）→ 装本地源，全程不联网、不用代理；
#   - 没有 → 用 `BOARD_PROXY`：笔记本允许局域网访问的代理。apt 从配置文件（而不是环境
#     变量）读这个代理，所以即便在钩子被清空的环境里也能生效。
#
#   BOARD_PROXY     板端代理；bundle 里带着 offline-fetch 算好的值，在这里显式设置会覆盖它
#                   （让某块板子指向另一台笔记本）。有 apt 包时可以为空。
#   DUCK_REPO       给了 --install 时传给 install.sh（必填）
#   DUCK_DEV_KEY    给了 --install 时传给 install.sh（必填）
set -eu

BUNDLE="$(cd "$(dirname "$0")" && pwd)"
ONNX_LIB_DIR=/usr/local/lib
GST_EXTRA_PLUGIN_DIR=/usr/local/lib/gstreamer-1.0
# 持久路径：/tmp 重启会没，而 provision phase 2 在重启之后才跑。
OFFLINE_ROOT=/opt/microduck/offline
DO_INSTALL=0

for a in "$@"; do
    case "$a" in
        --install) DO_INSTALL=1 ;;
        *) printf 'offline-preload: unknown argument: %s\n' "$a" >&2; exit 1 ;;
    esac
done

[ "$(id -u)" = 0 ] || { printf 'offline-preload: run as root: sudo sh %s [--install]\n' "$0" >&2; exit 1; }

. "$BUNDLE/manifest.env"

# 板端代理是 offline-fetch.sh 从笔记本 LAN 地址算好、烙进 bundle 的，所以本脚本自己
# 不写死任何 IP。这里显式设 BOARD_PROXY 会覆盖 bundle 里的值，这样一块板子可以
# 指向另一台笔记本而不用重新 fetch。
BOARD_PROXY="${BOARD_PROXY:-${OFFLINE_BOARD_PROXY:-}}"
NO_PROXY="${NO_PROXY:-${OFFLINE_NO_PROXY:-}}"
# 代理和 apt 本地包二选一：bundle 里带了 apt/debs，板子就不需要代理。
[ -n "$BOARD_PROXY" ] || [ -d "$BUNDLE/apt/debs" ] \
    || { printf 'offline-preload: no BOARD_PROXY and no apt bundle.\n  Re-fetch with OFFLINE_LAN_IP set, pass BOARD_PROXY=http://<laptop-ip>:<port>, or put an apt bundle in %s/apt/debs.\n' "$BUNDLE" >&2; exit 1; }

say() { printf 'offline-preload: %s\n' "$*"; }

# 1) ONNX Runtime——致命；必须在钩子运行前就位（不低于最低版本）。
install -m 0644 "$BUNDLE/$ONNX_SO" "$ONNX_LIB_DIR/$ONNX_SO"
ln -sf "$ONNX_SO" "$ONNX_LIB_DIR/libonnxruntime.so"
ldconfig || true
say "onnx: $ONNX_SO"

# 2) GStreamer 插件 + 钩子从 .version 读的版本章。
install -d "$GST_EXTRA_PLUGIN_DIR"
tmp="$(mktemp -d)"
DKMS_HOOKS=""
cleanup() {
    rm -rf "$tmp"
    # 中断时也要把 dkms 钩子恢复可执行
    for h in $DKMS_HOOKS; do chmod +x "$h" 2>/dev/null || true; done
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
tar -xzf "$BUNDLE/microduck-gst-plugins-${GST_VERSION}-aarch64.tar.gz" -C "$tmp"
for so in "$tmp"/microduck-gst-plugins-${GST_VERSION}-aarch64/*.so; do
    [ -e "$so" ] || continue
    install -m 0644 "$so" "$GST_EXTRA_PLUGIN_DIR/$(basename "$so")"
done
printf '%s\n' "$GST_VERSION" > "$GST_EXTRA_PLUGIN_DIR/.version"
say "gst-plugins: $GST_VERSION"

# 3) rkaiq 引擎 + IQ 数据。钩子查 `dpkg -s`，即使只是 unpacked（未配置）也判通过，
#    所以缺依赖只会留下"能用但未配置"的状态，而不会重新触发下载。
dpkg -i "$BUNDLE/$RKAIQ_DEB" "$BUNDLE/$IQ_DEB" || true
say "rkaiq: $RKAIQ_DEB + $IQ_DEB"

# 3b) Rockchip MPP/RGA userspace。setup-gstreamer.sh 靠 `dpkg -s` 短路——先就位即可。
#     缺它们 mpph264enc 会静默不注册（插件在，dlopen 失败）。
if [ -n "${MPP_DEB:-}" ] && [ -f "$BUNDLE/$MPP_DEB" ] && [ -n "${RGA_DEB:-}" ] && [ -f "$BUNDLE/$RGA_DEB" ]; then
    dpkg -i "$BUNDLE/$MPP_DEB" "$BUNDLE/$RGA_DEB" || true
    say "mpp/rga: $MPP_DEB + $RGA_DEB"
else
    say "mpp/rga: not in this bundle — setup-gstreamer.sh will fetch them"
fi

# 4) NPU 运行时 + 版本章。
install -m 0644 "$BUNDLE/librknnrt.so" /usr/lib/librknnrt.so
printf '%s\n' "$NPU_RUNTIME" > /usr/lib/librknnrt.version
ldconfig || true
say "npu: $NPU_RUNTIME"

# 4b) 兄弟脚本 + deploy/audio 放到持久路径，让 provision.sh 和 setup-board.sh 的 fetch
#     走本地而不是 raw.githubusercontent.com（板子上那个域名连不上）。
if [ -d "$BUNDLE/repo" ]; then
   # rm -rf "$OFFLINE_ROOT"
    mkdir -p "$OFFLINE_ROOT"
    # 板端 SSH 用户（sudo 的调用者）拥有 $OFFLINE_ROOT：下一步 build_offline_release.sh
    # 以该用户、不带 sudo 把 daemon/ 推进来。写死 duck 在这块板（peb）上没有这个用户，
    # `set -e` 会让 preload 在这里直接退出。
    chown "${SUDO_USER:-root}:${SUDO_USER:-root}" "$OFFLINE_ROOT"
    cp -a "$BUNDLE/repo/." "$OFFLINE_ROOT/"
    say "offline repo: $OFFLINE_ROOT"
fi

# 4c) daemon release：装机不再需要 GitHub（manifest/sig/tarball + 装配用的 updaterd）。
if [ -d "$BUNDLE/daemon" ]; then
    cp -a "$BUNDLE/daemon" "$OFFLINE_ROOT/daemon"
    say "offline release: $OFFLINE_ROOT/daemon"
fi

# 5) VPU/RGA udev 规则，让非 root 的 mediad 能打开编码器节点。
mkdir -p /etc/udev/rules.d
cat > /etc/udev/rules.d/99-robot-mpp.rules <<'RULE'
KERNEL=="mpp_service", GROUP="video", MODE="0660"
KERNEL=="rga", GROUP="video", MODE="0660"
RULE
udevadm control --reload-rules 2>/dev/null || true
say "udev: 99-robot-mpp.rules"

# 6) apt：两条路二选一。
#    有 apt 本地包 → 装本地源，全程不联网、不用代理；
#    没有 → 沿用原来的代理方式：apt 读的是这个配置文件、不是环境变量，
#    所以在钩子被清空的环境里也能生效。
if [ -d "$BUNDLE/apt/debs" ]; then
    OFFLINE_APT="$OFFLINE_ROOT/apt"
    rm -rf "$OFFLINE_APT"
    mkdir -p "$OFFLINE_APT"
    cp -a "$BUNDLE/apt/." "$OFFLINE_APT/"
    printf 'deb [trusted=yes] file:%s/debs ./\n' "$OFFLINE_APT" \
        > /etc/apt/sources.list.d/offline.list
    # 本地源用不上代理；没显式给代理时，顺手清掉可能残留的旧配置。
    [ -n "$BOARD_PROXY" ] || rm -f /etc/apt/apt.conf.d/95proxy

    # 只指本地源、其它源一概不碰：离线时不会卡在超时上。
    apt_local() {
        apt-get -o Dir::Etc::sourcelist=/etc/apt/sources.list.d/offline.list \
                -o Dir::Etc::sourceparts=- -o APT::Get::List-Cleanup=0 "$@"
    }

    # 镜像里注册的 DKMS 模块（aic8800-sdio、v4l2loopback）在这版内核头文件上编不过，
    # 内核包的 postinst 会因此返回非零，把整个 apt 事务打断（2026-11-03 在 192.168.1.76 实测）。
    # 两个模块都无关紧要：aic8800 由内核包自带，v4l2loopback 没人用；音频的 aic3x 由
    # setup-board.sh 显式 `dkms install`，不依赖这个钩子。装内核期间让钩子不参与。
    for h in /etc/kernel/postinst.d/dkms /etc/kernel/header_postinst.d/dkms \
             /etc/kernel/postrm.d/dkms; do
        [ -x "$h" ] || continue
        chmod -x "$h"
        DKMS_HOOKS="$DKMS_HOOKS $h"
    done

    apt_local update -qq || true
    if [ -f "$OFFLINE_APT/named.txt" ]; then
        # 3b 用 dpkg -i 装的 MPP/RGA 不解析依赖（librga2 要 libdrm2）。apt 3.x（trixie）
        # 遇到系统里已有未满足依赖会拒绝执行，而不是顺带修复，所以先显式修一次。
        # 没有坏包时它是空操作。
        apt_local --fix-broken install -y -qq || true
        # shellcheck disable=SC2046  # 包名列表就是要按空白拆开
        apt_local install -y -qq $(cat "$OFFLINE_APT/named.txt") \
            || say "apt: local install failed — see above"
    fi
    say "apt: local repo $OFFLINE_APT/debs"
else
    mkdir -p /etc/apt/apt.conf.d
    cat > /etc/apt/apt.conf.d/95proxy <<APT
Acquire::http::Proxy "${BOARD_PROXY}";
Acquire::https::Proxy "${BOARD_PROXY}";
APT
    apt-get update -qq || true
    say "apt proxy: $BOARD_PROXY"
fi

if [ "$DO_INSTALL" = 1 ]; then
    [ -n "${DUCK_REPO:-}" ] || DUCK_REPO="local/offline"
    # [ -n "${DUCK_REPO:-}" ] || { printf 'offline-preload: DUCK_REPO is required with --install (e.g. <owner>/<fork>)\n' >&2; exit 1; }
    [ -n "${DUCK_DEV_KEY:-}" ] || { printf 'offline-preload: DUCK_DEV_KEY is required with --install (path to the dev .pub on the board)\n' >&2; exit 1; }
    say "running install.sh"
    INSTALL_SH=/tmp/install.sh
    # bundle 里带了 install.sh 就不必先 scp 一份到 /tmp。
    if [ ! -f "$INSTALL_SH" ] && [ -f "$OFFLINE_ROOT/scripts/install.sh" ]; then
        INSTALL_SH="$OFFLINE_ROOT/scripts/install.sh"
        say "using bundled install.sh"
    fi
    if [ -n "$BOARD_PROXY" ]; then
        no_proxy="$NO_PROXY" \
            https_proxy="$BOARD_PROXY" http_proxy="$BOARD_PROXY" all_proxy="$BOARD_PROXY" \
            DUCK_OFFLINE_ROOT="$OFFLINE_ROOT" \
            DUCK_REPO="$DUCK_REPO" \
            DUCK_DEV_KEY="$DUCK_DEV_KEY" \
            sh "$INSTALL_SH"
    else
        # 没有代理（走本地 apt 包时）就不注入代理变量，install.sh 直连。
        DUCK_OFFLINE_ROOT="$OFFLINE_ROOT" \
            DUCK_REPO="$DUCK_REPO" \
            DUCK_DEV_KEY="$DUCK_DEV_KEY" \
            sh "$INSTALL_SH"
    fi
else
    say "preload done. Run the install with:"
    if [ -n "$BOARD_PROXY" ]; then
        printf 'sudo no_proxy=%s https_proxy=%s http_proxy=%s all_proxy=%s DUCK_OFFLINE_ROOT=%s DUCK_REPO=%s DUCK_DEV_KEY=%s sh /tmp/install.sh\n' \
            "$NO_PROXY" "$BOARD_PROXY" "$BOARD_PROXY" "$BOARD_PROXY" "$OFFLINE_ROOT" \
            "${DUCK_REPO:-<owner>/<fork>}" "${DUCK_DEV_KEY:-<path-to-dev.pub>}"
    else
        printf 'sudo DUCK_OFFLINE_ROOT=%s DUCK_REPO=%s DUCK_DEV_KEY=%s sh /tmp/install.sh\n' \
            "$OFFLINE_ROOT" "${DUCK_REPO:-<owner>/<fork>}" "${DUCK_DEV_KEY:-<path-to-dev.pub>}"
    fi
fi
