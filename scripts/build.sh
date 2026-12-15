#!/usr/bin/env bash
# 使用 Docker 构建最小 Linux 系统：产物架构随宿主自动选择（macOS→arm64，Linux x86_64→x86_64）
# 可用 GUEST_ARCH=arm64|x86_64 覆盖；可用 PLATFORM 覆盖容器平台
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# 三方依赖版本与 sha256 校验清单（可用同名环境变量覆盖，如 KERNEL_VERSION=6.14）
source "$SCRIPT_DIR/versions.env"
IMAGE_NAME="build-linux-builder"
LOG_FILE="$ROOT_DIR/build/build.log"

HOST_OS="$(uname -s)"
HOST_ARCH="$(uname -m)"
# 目标架构：macOS 固定 arm64；Linux 跟随宿主（x86_64 → x86_64，其余 → arm64）
if [ -z "${GUEST_ARCH:-}" ]; then
  case "$HOST_OS" in
    Darwin) GUEST_ARCH=arm64 ;;
    *) if [ "$HOST_ARCH" = "x86_64" ]; then GUEST_ARCH=x86_64; else GUEST_ARCH=arm64; fi ;;
  esac
fi
# 容器平台与目标架构一致：容器内用对应架构的原生工具链编译
case "$GUEST_ARCH" in
  arm64)  PLATFORM="${PLATFORM:-linux/arm64}" ;;
  x86_64) PLATFORM="${PLATFORM:-linux/amd64}" ;;
  *) echo "不支持的 GUEST_ARCH: $GUEST_ARCH（可选 arm64 / x86_64）" >&2; exit 1 ;;
esac

command -v docker >/dev/null || { echo "缺少 docker，请先启动 Docker Desktop" >&2; exit 1; }
docker info >/dev/null 2>&1 || { echo "Docker 未运行，请先启动 Docker Desktop" >&2; exit 1; }

# 仅当需要以 arm64 容器跑在非 arm64 宿主上时，依赖 qemu-user binfmt 透明翻译
if [ "$PLATFORM" = "linux/arm64" ] && [ "$HOST_ARCH" != "aarch64" ] && [ "$HOST_ARCH" != "arm64" ]; then
  if [ ! -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]; then
    echo "宿主机是 $HOST_ARCH，运行 arm64 容器需要 qemu-user binfmt：" >&2
    echo "  apt-get install -y qemu-user-static binfmt-support" >&2
    echo "  systemctl restart systemd-binfmt" >&2
    exit 1
  fi
  echo "==> 宿主机 $HOST_ARCH，通过 qemu-user 以 $PLATFORM 运行构建容器（速度较慢）"
fi

echo "==> 目标架构: $GUEST_ARCH（容器平台 $PLATFORM）"
mkdir -p "$ROOT_DIR/build"

echo "==> 构建 builder 镜像（平台 $PLATFORM，首次较慢，之后有缓存）"
docker build -q --platform "$PLATFORM" -t "$IMAGE_NAME" "$SCRIPT_DIR"

echo "==> 在容器内编译内核 + BusyBox + initramfs（日志: build/build.log）"
docker run --rm --platform "$PLATFORM" \
  -v "$ROOT_DIR":/work \
  -e GUEST_ARCH="$GUEST_ARCH" \
  -e KERNEL_VERSION="$KERNEL_VERSION" \
  -e BUSYBOX_VERSION="$BUSYBOX_VERSION" \
  -e LIBPCAP_VERSION="$LIBPCAP_VERSION" \
  -e TCPDUMP_VERSION="$TCPDUMP_VERSION" \
  -e RT_TESTS_VERSION="$RT_TESTS_VERSION" \
  -e OPENSSH_VERSION="$OPENSSH_VERSION" \
  "$IMAGE_NAME" \
  /work/scripts/build_in_container.sh 2>&1 | tee "$LOG_FILE"
