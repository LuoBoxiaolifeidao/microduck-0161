#!/bin/sh
# Author：LIBO 
# 清理板端上一次安装留下的所有状态，回到"可以跑 offline-preload.sh"的状态。
#
# 每块板装机前跑一次；装过旧版本、有人手工跑过 daemon 的板子必须跑。
#
#   scp scripts/offline-clean-board.sh duck@<IP>:/tmp/
#   ssh -t duck@<IP> 'sudo sh /tmp/offline-clean-board.sh'
#
# 会删掉：
#   /opt/robot /opt/microduck /var/lib/robot /etc/robot
#   /etc/systemd/system/robot-*.service /etc/systemd/system/robot-*.timer
#   /etc/systemd/system/robotd.service.d /etc/systemd/system/updaterd.service.d
#   /usr/local/sbin/robot-*
#   /etc/apt/sources.list.d/*microduck* /etc/apt/sources.list.d/*offline*
#   /run/robotd.sock
#   /tmp 下 preload/provision 的临时文件
#   任何不在 systemd 下、占着 /run/robotd.sock 或 /dev/ttyS2 的 robotd 进程
#
# 不会碰：
#   /dev/ttyS2 的 getty（setup-board.sh 负责 mask）
#   apt 主源（/etc/apt/sources.list.d/{armbian,debian}*）
#   用户的 home 目录
set -u

if [ "$(id -u)" != 0 ]; then
    echo "offline-clean-board: run as root" >&2
    exit 1
fi

say() { printf 'offline-clean-board: %s\n' "$*"; }

# 1. 停并 disable 所有我们的 unit，忽略不存在的
say "stopping and disabling robot units"
for u in robot-provision.service updaterd.service robotd.service configd.service \
         btd.service padd.service mediad.service tofd.service nfcd.service \
         robot-boot-check.timer; do
    systemctl stop "$u"    2>/dev/null || true
    systemctl disable "$u" 2>/dev/null || true
done

# 2. 杀掉手工跑的 robotd（/home/duck/robotd 不在 systemd 下，
#    先把 /run/robotd.sock 占了，systemd 的 robotd 起来就报
#    "another robotd owns this socket" 然后无限重启）
say "killing stray robotd processes"
pkill -TERM -f '/home/duck/robotd' 2>/dev/null || true
pkill -TERM -f 'bin/robotd'        2>/dev/null || true
sleep 1
pkill -KILL -f '/home/duck/robotd' 2>/dev/null || true
pkill -KILL -f 'bin/robotd'        2>/dev/null || true

# 3. 删 socket（kill 后可能残留）
rm -f /run/robotd.sock

# 4. 删目录和状态
say "removing install state"
rm -rf /opt/robot /opt/microduck /var/lib/robot /etc/robot
rm -rf /tmp/offline-bundle
# 不删 /var/tmp/offline-bundle：它是本次 preload 要用的，preload 跑完再由 preload 自己决定
rm -f  /tmp/setup-*.sh /tmp/install.sh /tmp/provision.sh /tmp/rkaiq-* \
       /tmp/offline-apt.tar.gz /tmp/offline-bundle.tar.gz /tmp/offline-clean-board.sh

# 5. 删 unit 和 drop-in
say "removing units and drop-ins"
rm -f /etc/systemd/system/robot-*.service /etc/systemd/system/robot-*.timer
rm -rf /etc/systemd/system/robotd.service.d /etc/systemd/system/updaterd.service.d
rm -f /usr/local/sbin/robot-*

# 6. 删离线 apt 源（只删指向 /opt/microduck 的那些）
say "removing offline apt sources"
rm -f /etc/apt/sources.list.d/*microduck* /etc/apt/sources.list.d/*offline*

# 7. daemon-reload + reset-failed
systemctl daemon-reload
for u in robot-provision.service updaterd.service robotd.service; do
    systemctl reset-failed "$u" 2>/dev/null || true
done

say "done — board is clean, run offline-preload.sh next"