#!/usr/bin/env bash
# 使用 Docker 构建最小 Linux 系统（arm64），产物输出到工作区 build/ 与 initramfs.cpio.gz
# 原因：Apple Silicon 上的 Apple clang 无法编译 Linux 内核，需在 Linux 容器内用 GNU 工具链构建
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# 三方依赖版本与 sha256 校验清单（可用同名环境变量覆盖，如 KERNEL_VERSION=6.14）
source "$SCRIPT_DIR/versions.env"
IMAGE_NAME="build-linux-builder"
LOG_FILE="$ROOT_DIR/build/build.log"
# 产物是 arm64：arm64 宿主机原生运行，x86_64 宿主机借 qemu-user binfmt 透明运行 arm64 容器
# （二进制翻译让容器内仍是原生 arm64 工具链，脚本无需交叉编译改造）
PLATFORM="${PLATFORM:-linux/arm64}"
HOST_ARCH="$(uname -m)"

command -v docker >/dev/null || { echo "缺少 docker，请先启动 Docker Desktop" >&2; exit 1; }
docker info >/dev/null 2>&1 || { echo "Docker 未运行，请先启动 Docker Desktop" >&2; exit 1; }

if [ "$PLATFORM" = "linux/arm64" ] && [ "$HOST_ARCH" != "aarch64" ] && [ "$HOST_ARCH" != "arm64" ]; then
  if [ ! -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]; then
    echo "宿主机是 $HOST_ARCH，运行 arm64 容器需要 qemu-user binfmt：" >&2
    echo "  apt-get install -y qemu-user-static binfmt-support" >&2
    echo "  systemctl restart systemd-binfmt" >&2
    exit 1
  fi
  echo "==> 宿主机 $HOST_ARCH，通过 qemu-user 以 $PLATFORM 运行构建容器（速度较慢）"
fi

mkdir -p "$ROOT_DIR/build"

echo "==> 构建 builder 镜像（平台 $PLATFORM，首次较慢，之后有缓存）"
docker build -q --platform "$PLATFORM" -t "$IMAGE_NAME" "$SCRIPT_DIR"

echo "==> 在容器内编译内核 + BusyBox + initramfs（日志: build/build.log）"
docker run --rm --platform "$PLATFORM" \
  -v "$ROOT_DIR":/work \
  -e KERNEL_VERSION="$KERNEL_VERSION" \
  -e BUSYBOX_VERSION="$BUSYBOX_VERSION" \
  -e LIBPCAP_VERSION="$LIBPCAP_VERSION" \
  -e TCPDUMP_VERSION="$TCPDUMP_VERSION" \
  -e RT_TESTS_VERSION="$RT_TESTS_VERSION" \
  -e OPENSSH_VERSION="$OPENSSH_VERSION" \
  "$IMAGE_NAME" \
  /work/scripts/build_in_container.sh 2>&1 | tee "$LOG_FILE"
