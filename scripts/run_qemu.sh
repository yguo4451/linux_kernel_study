#!/usr/bin/env bash
# 在 QEMU 中启动 build.sh 构建出的最小 Linux 系统（arm64）
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
IMAGE="${IMAGE:-$ROOT_DIR/build/kernel/Image}"
INITRAMFS="${INITRAMFS:-$ROOT_DIR/initramfs.cpio.gz}"
MEM="${MEM:-512M}"
SMP="${SMP:-4}"
ISOLCPUS="${ISOLCPUS:-3}"
# 加速器自动探测：KVM/HVF 只能加速同架构 guest（本项目 guest 固定 arm64）
# - arm64 宿主：macOS 用 hvf；Linux 有 /dev/kvm 用 kvm；否则 tcg
# - 非 arm64 宿主（如 x86_64）：无法硬件加速 arm64 guest，只能 tcg
HOST_ARCH="$(uname -m)"
if [ -z "${ACCEL:-}" ]; then
  case "$HOST_ARCH" in
    arm64|aarch64)
      case "$(uname -s)" in
        Darwin) ACCEL=hvf ;;
        *) if [ -e /dev/kvm ]; then ACCEL=kvm; else ACCEL=tcg; fi ;;
      esac
      ;;
    *) ACCEL=tcg ;;
  esac
fi
# CPU 随加速器：硬件加速用 host，纯软件模拟用 max
if [ -z "${CPU:-}" ]; then
  case "$ACCEL" in
    hvf|kvm) CPU=host ;;
    *) CPU=max ;;
  esac
fi
PCAP="${PCAP:-$ROOT_DIR/build/dump.pcap}"
TELNET_PORT="${TELNET_PORT:-2323}"
SSH_PORT="${SSH_PORT:-2222}"
# 端口转发默认只监听回环：guest 内是空密码 root，禁止暴露到局域网
BIND="${BIND:-127.0.0.1}"
BOOT_LOG="${BOOT_LOG:-$ROOT_DIR/build/boot.log}"
DISK="${DISK:-$ROOT_DIR/build/disk.img}"

command -v qemu-system-aarch64 >/dev/null || {
  echo "缺少 qemu-system-aarch64：macOS 用 brew install qemu；Ubuntu 用 apt install qemu-system-arm" >&2
  exit 1
}

[ -f "$IMAGE" ] || { echo "未找到内核 Image: $IMAGE (先运行 scripts/build.sh)" >&2; exit 1; }
[ -f "$INITRAMFS" ] || { echo "未找到 initramfs: $INITRAMFS (先运行 scripts/build.sh)" >&2; exit 1; }
[ -f "$DISK" ] || { echo "未找到数据盘: $DISK (重新运行 scripts/build.sh 会自动创建)" >&2; exit 1; }

echo "启动 QEMU (arm64 virt, $SMP 核, 加速: $ACCEL, 隔离 CPU: $ISOLCPUS)，退出请按 Ctrl+A 再按 X"
echo "网络抓包将写入: $PCAP"
echo "启动日志备份到: $BOOT_LOG"
echo "telnet 端口转发: $BIND:$TELNET_PORT -> guest 23 (在 guest 内先启动 telnetd)"
echo "ssh 端口转发:    ssh -p $SSH_PORT root@$BIND (仅回环；如需外部访问设 BIND=0.0.0.0，慎用)"
echo "数据磁盘: $DISK (guest 内 /dev/vda，可 mount 到 /mnt 做页缓存实验)"
rm -f "$PCAP"
: > "$BOOT_LOG"
exec qemu-system-aarch64 \
  -machine virt \
  -accel "$ACCEL" \
  -cpu "$CPU" \
  -smp "$SMP" \
  -nographic \
  -no-reboot \
  -m "$MEM" \
  -kernel "$IMAGE" \
  -initrd "$INITRAMFS" \
  -drive file="$DISK",format=raw,if=virtio \
  -append "console=ttyAMA0 isolcpus=${ISOLCPUS} nohz_full=${ISOLCPUS} rcu_nocbs=${ISOLCPUS} irqaffinity=0-2" \
  -netdev user,id=net0,hostfwd=tcp:${BIND}:${TELNET_PORT}-:23,hostfwd=tcp:${BIND}:${SSH_PORT}-:22 \
  -device virtio-net-pci,netdev=net0 \
  -object filter-dump,id=dump0,netdev=net0,file="$PCAP" 2>&1 | tee "$BOOT_LOG"
