#!/bin/sh  
#Author: LiBO 2026/11/25 
#在板子上抓 provision.sh 需要的 apt 依赖闭包，产出可离线安装的 .deb 集。
# 
# 跑在板子上（root），不是笔记本上：闭包里含 Armbian 专有的 vendor kernel 包，
# 只有板子自己的 apt 源能解析，而且必须和机队同一架构（aarch64）、同一发行版快照。
#
#   sudo sh offline-fetch-apt.sh            # 只下本机缺的——在**刚刷好的裸镜像**上跑，得到最小集
#   sudo sh offline-fetch-apt.sh --all      # 下「闭包 ∩ 本机已装」——已在用的板子上跑，得到安全超集
#
# 产出（默认 /tmp/offline-apt）：
#   debs/*.deb        要装的包
#   debs/Packages(.gz) 本地源索引，装机端不需要 dpkg-dev
#   named.txt         provision 真正会 apt-get install 的那 20 个包名
#   pkgs.txt          完整闭包
#   download.txt      本次实际下载的清单
#   meta.env          打包时的系统版本 / 模式 / 时间
#
# 打包：
#   tar -czf offline-apt.tar.gz -C /tmp offline-apt
#
# 然后把它并进 bundle（笔记本上）：
#   OFFLINE_APT_TARBALL=/path/offline-apt.tar.gz scripts/offline-fetch.sh
# 或者直接 scp 到板子，解到 /tmp/offline-bundle/apt/ 下。
set -eu

OUT="${OUT:-/tmp/offline-apt}"
ALL=0

for a in "$@"; do
    case "$a" in
        --all) ALL=1 ;;
        --help|-h)
            sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) printf 'offline-fetch-apt: unknown argument: %s\n' "$a" >&2; exit 1 ;;
    esac
done

# provision.sh / install.sh 需要的全部包名。改这几个脚本的 apt 调用时，这里要同步。
# 末尾两个不是 apt-get install 出来的，而是脚本的前置检查（provision.sh 的 `command -v curl`、
# install.sh 访问 api.github.com 的 TLS）：参考板上已装、但不在上面那 18 个包的依赖闭包里，
# 不显式列出就永远进不了 bundle——2026-11-03 在 192.168.1.76 上就是这样缺的。
PKGS="gstreamer1.0-tools gstreamer1.0-plugins-base gstreamer1.0-plugins-good
gstreamer1.0-plugins-bad gstreamer1.0-nice libnice10 gstreamer1.0-plugins-ugly
v4l-utils alsa-utils device-tree-compiler dkms gcc make i2c-tools
linux-image-vendor-rk35xx linux-dtb-vendor-rk35xx linux-headers-vendor-rk35xx
network-manager curl ca-certificates"

say() { printf 'offline-fetch-apt: %s\n' "$*"; }
die() { printf 'offline-fetch-apt: %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die "run as root"

# 系统 apt 里可能配着一个已经死掉的代理（95proxy）。下载时按命令清掉，不动系统配置。
apt_direct() {
    apt-get -o Acquire::http::Proxy="" -o Acquire::https::Proxy="" "$@"
}

say "refreshing apt lists"
apt_direct update -qq

rm -rf "$OUT"
mkdir -p "$OUT/debs"
printf '%s\n' $PKGS > "$OUT/named.txt"

say "resolving dependency closure"
# Armbian 默认 Install-Recommends=0，所以 --no-recommends 和真实安装一致。
# `apt-cache depends --recurse` 会把 OR-依赖的备选全列出来（声音字体之类），
# 单靠它抓会多出近 1GB 的虚包——所以下面再用「本机已装」做一次经验过滤。
apt-cache depends --recurse --no-recommends --no-suggests --no-conflicts \
    --no-breaks --no-replaces --no-enhances $PKGS 2>/dev/null \
  | grep -E '^[A-Za-z0-9]' | sed 's/:.*//' | grep -v '<' | sort -u > "$OUT/pkgs.txt"

dpkg-query -W -f='${Package}\n' | sort -u > "$OUT/installed.txt"

if [ "$ALL" = 1 ]; then
    # 超集：闭包里本机已装的。本机是 apt 在这块板子上实际选择的结果，正好滤掉虚依赖。
    comm -12 "$OUT/pkgs.txt" "$OUT/installed.txt" > "$OUT/download.txt"
    say "mode: --all (closure ∩ installed, a safe superset)"
else
    # 最小集：闭包里本机缺的。在裸镜像上跑，这就是 provision 真正会装的那批。
    comm -23 "$OUT/pkgs.txt" "$OUT/installed.txt" > "$OUT/download.txt"
    say "mode: missing (closure − installed, for a bare image)"
fi

count="$(wc -l < "$OUT/download.txt")"
say "$count packages to download"
[ "$count" -gt 0 ] || { say "nothing to download — is this a bare image? use --all on a provisioned board"; }

cd "$OUT/debs"
if [ "$count" -gt 0 ]; then
    xargs -a "$OUT/download.txt" sh -c \
        'apt-get -o Acquire::http::Proxy="" -o Acquire::https::Proxy="" download "$@"' _
fi

# 本地源索引。装机端只用 apt 读 Packages，不需要 dpkg-dev。
# 必须和 .deb 同目录：preload 写的源是 `deb file:<root>/debs ./`，flat 源只认
# debs/ 下的 Packages，放上一级会 404。
if [ ! -d "$OUT/debs" ] || [ -z "$(ls -A "$OUT/debs" 2>/dev/null)" ]; then
    say "no .deb downloaded — nothing to index"
else
    command -v dpkg-scanpackages >/dev/null 2>&1 \
        || apt_direct install -y -qq dpkg-dev \
        || die "dpkg-scanpackages is missing and dpkg-dev could not be installed"
    dpkg-scanpackages . /dev/null > "$OUT/debs/Packages"
    gzip -kf "$OUT/debs/Packages"
fi

# 自检：provision 要的那 20 个包，必须要么已装、要么在 bundle 里。
missing_named=""
for p in $(cat "$OUT/named.txt"); do
    if dpkg -s "$p" >/dev/null 2>&1; then
        continue
    fi
    if ! ls "$OUT/debs/$p"_*.deb >/dev/null 2>&1; then
        missing_named="$missing_named $p"
    fi
done
[ -z "$missing_named" ] \
    || say "WARNING: neither installed nor bundled:$missing_named"

{
    echo "OS_PRETTY=$(. /etc/os-release 2>/dev/null; printf '%s' "${PRETTY_NAME:-unknown}")"
    echo "ARCH=$(dpkg --print-architecture)"
    echo "MODE=$([ "$ALL" = 1 ] && echo all || echo missing)"
    echo "CREATED=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "DEB_COUNT=$(ls -1 "$OUT/debs" 2>/dev/null | wc -l)"
} > "$OUT/meta.env"

say "done: $OUT ($(du -sh "$OUT" | cut -f1))"
say "pack it: tar -czf offline-apt.tar.gz -C $(dirname "$OUT") $(basename "$OUT")"
