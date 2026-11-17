#!/bin/bash
#Author：LiBO 2026/11/15
set -e

# ================= 配置区 =================
# 代码仓库工作区路径 (这个通常是固定的)
WORKSPACE_DIR="/home/libo/workspace_microduck/microduck"
# ==========================================

# 1. 检查命令行参数
if [ "$#" -ne 2 ]; then
    echo "用法: $0 <板端SSH地址> <私钥绝对路径>"
    echo "示例: $0 microduck@192.168.1.116 ~/robot-keys/mine.dev.key"
    exit 1
fi

BOARD="$1"
DEV_KEY_PATH="$2"

echo "==> 检查私钥文件..."
if [ ! -f "$DEV_KEY_PATH" ]; then
    echo "错误: 找不到私钥文件 $DEV_KEY_PATH"
    echo "请确认私钥路径正确。"
    exit 1
fi

echo "==> 进入工作区: $WORKSPACE_DIR"
cd "$WORKSPACE_DIR"

echo "==> 1. 加载交叉编译 sysroot 环境..."
# GStreamer/glib-sys 交叉编译需要，通过 eval 导出环境变量
eval "$(sh scripts/cross-sysroot.sh | grep '^export')"

echo "==> 2. 开始交叉编译二进制文件..."
# 编译目标为 aarch64-unknown-linux-gnu.2.31
DUCK_REVISION="$(git rev-parse HEAD)" cargo board --bins

echo "==> 3. 提取核心二进制文件到 staged/..."
BIN=target/aarch64-unknown-linux-gnu/release
rm -rf staged dist
mkdir -p staged
cp "$BIN"/updaterd "$BIN"/robotctl "$BIN"/robotd "$BIN"/configd "$BIN"/btd \
   "$BIN"/padd "$BIN"/mediad "$BIN"/sounds "$BIN"/pet-detect "$BIN"/pet-features \
   "$BIN"/tofd "$BIN"/nfcd staged/

echo "==> 4. 生成版本号并打包 (xtask package)..."
SHA="$(git rev-parse HEAD)"
# 提取 updater 的版本号，拼接时间戳与 git short hash
VERSION="$(cargo metadata --format-version 1 --no-deps | python3 -c 'import json,sys; print(next(p["version"] for p in json.load(sys.stdin)["packages"] if p["name"]=="updater"))')-dev.local.$(date +%s).g$(git rev-parse --short=7 HEAD)"

# 执行打包，长清单确保所有需要的服务、钩子和模型文件被纳入 tarball
cargo run -p xtask -- package \
    --version "$VERSION" --channel daemon --bin-dir staged --out dist \
    --revision "$SHA" --zstd-level 1 \
    --include "updater/systemd/updaterd.service=systemd/updaterd.service" \
    --include "updater/systemd/sysusers.d/robot.conf=systemd/sysusers.d/robot.conf" \
    --include "robotd/systemd/robotd.service=systemd/robotd.service" \
    --include "hooks/postinstall=hooks/postinstall" \
    --include "scripts/setup-gstreamer.sh=scripts/setup-gstreamer.sh" \
    --include "scripts/setup-npu.sh=scripts/setup-npu.sh" \
    --include "deploy/overlays/rk3568-npu-enable.dts=deploy/overlays/rk3568-npu-enable.dts" \
    --include "scripts/setup-rkaiq.sh=scripts/setup-rkaiq.sh" \
    --include "scripts/rkaiq-modinfo-shim.c=scripts/rkaiq-modinfo-shim.c" \
    --include "scripts/setup-login.sh=scripts/setup-login.sh" \
    --include "scripts/setup-quiet-boot.sh=scripts/setup-quiet-boot.sh" \
    --include "scripts/seed-policies.sh=scripts/seed-policies.sh" \
    --include "scripts/seed-detector.sh=scripts/seed-detector.sh" \
    --include "scripts/robot-rescue=scripts/robot-rescue" \
    --include "scripts/robot-boot-check=scripts/robot-boot-check" \
    --include "updater/systemd/robot-boot-check.service=systemd/robot-boot-check.service" \
    --include "updater/systemd/robot-boot-check.timer=systemd/robot-boot-check.timer" \
    --include "configd/systemd/configd.service=systemd/configd.service" \
    --include "btd/systemd/btd.service=systemd/btd.service" \
    --include "btd/systemd/sysusers.d/btd.conf=systemd/sysusers.d/btd.conf" \
    --include "padd/systemd/padd.service=systemd/padd.service" \
    --include "padd/systemd/sysusers.d/padd.conf=systemd/sysusers.d/padd.conf" \
    --include "mediad/systemd/mediad.service=systemd/mediad.service" \
    --include "mediad/systemd/sysusers.d/mediad.conf=systemd/sysusers.d/mediad.conf" \
    --include "tof/systemd/tofd.service=systemd/tofd.service" \
    --include "tof/systemd/sysusers.d/tofd.conf=systemd/sysusers.d/tofd.conf" \
    --include "nfc/systemd/nfcd.service=systemd/nfcd.service" \
    --include "nfc/systemd/sysusers.d/nfcd.conf=systemd/sysusers.d/nfcd.conf" \
    --include "deploy/journald.conf.d/10-robot.conf=deploy/journald.conf.d/10-robot.conf" \
    --include "docs/design/architecture.md=docs/architecture.md" \
    --include "docs/design/updater-design.md=docs/updater-design.md" \
    --include "deploy/README.md=docs/deploy.md" \
    --include "pet-detect/models/pet_detect.onnx=models/pet_detect.onnx" \
    --include "duck-control/models/pickup_detector.onnx=models/pickup_detector.onnx"

echo "==> 5. 补充引导文件 (bootstrap updaterd)..."
# install.sh 离线首装验证逻辑需要从 daemon/ 目录获取它
cp "$BIN"/updaterd dist/updaterd

echo "==> 6. 签名 (xtask sign)..."
# 使用传入的 dev 私钥 (未加密)，对 dist/ 下所有文件签名
cargo run -p xtask -- sign --dir dist --key "$DEV_KEY_PATH"

echo "==> 7. 传输物料到板端持久化目录..."
# 无需 sudo，/opt/microduck/offline/ 的属主已经是 microduck
ssh -o StrictHostKeyChecking=accept-new "$BOARD" 'mkdir -p /opt/microduck/offline/daemon'

# 传输前先清空板端旧的物料，防止多次运行导致文件堆积
ssh -o StrictHostKeyChecking=accept-new "$BOARD" 'rm -f /opt/microduck/offline/daemon/*'
scp -o StrictHostKeyChecking=accept-new dist/* "$BOARD":/opt/microduck/offline/daemon/

echo "==> 8. 验证预置结果..."
ssh -o StrictHostKeyChecking=accept-new "$BOARD" 'ls -l /opt/microduck/offline/daemon/'
echo "==> ✅ 离线 Release 已就绪，存放在板端: $BOARD:/opt/microduck/offline/daemon/"