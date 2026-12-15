# Linux Kernel Study

从 0 手把手搭建一个可运行的 ARM64 Linux 系统，并沿路深入内核四大核心子系统（文件系统、网络、进程调度、内存管理），最终延伸到汽车实时 Linux（PREEMPT_RT / 驱动 / 中间件）方向。

学习以**构建为主线、动手 + 源码并重**：先编译出自己的内核 + 根文件系统，再用 QEMU 跑起来，遇到哪个子系统就深挖哪个。

---

## 这是什么

- 一套可复现的「最小 Linux 系统」构建环境：**Docker 内编译 + 宿主机 QEMU 运行**
- 一份沉淀式学习笔记：每个知识点落到 `doc/` 的 Markdown（含真实命令、源码路径、实验现象）
- 一组可动手的实验程序：调度、内存、内核模块等（`experiments/`）

---

## 环境要求

| 项 | 说明 |
|----|------|
| 宿主机 | macOS（Apple Silicon / arm64）或 Linux（x86_64 / arm64） |
| Docker | Docker Desktop（macOS）或 `docker.io` + `docker-buildx`（Linux）；编译在容器内完成，绕开 Apple clang |
| QEMU | macOS `brew install qemu`；Ubuntu `apt install qemu-system-arm qemu-system-x86 qemu-utils` |
| Git | 仓库管理（可选） |

> 为什么用 Docker：macOS 自带的 `gcc` 是 Apple clang，无法编译 Linux 内核；Docker 内 Ubuntu 22.04 使用 GNU gcc。

> 目标架构随宿主自动选择：**macOS → arm64，Linux x86_64 → x86_64**（可用 `GUEST_ARCH=arm64|x86_64` 覆盖）。容器平台与目标架构一致，在对应架构容器内原生编译。
>
> - macOS（Apple Silicon）：arm64 guest，QEMU 用 `hvf`
> - Linux x86_64：x86_64 guest，原生编译，QEMU 用 `kvm`（有 `/dev/kvm` 时）或 `tcg`
> - 非 arm64 宿主强制 `GUEST_ARCH=arm64`：需要 qemu-user binfmt，且 QEMU 只能 `tcg`
>
> KVM/HVF 只能加速**同架构** guest。

---

## 快速开始

```bash
# 1. 构建：Docker 内编译内核 + BusyBox + rootfs + initramfs
./scripts/build.sh

# 2. 启动：宿主机 QEMU 运行（Ctrl+A 再按 X 退出）
./scripts/run_qemu.sh
```

### 进入系统

QEMU 启动后，可通过两种方式进入这个最小 Linux：

```bash
# 方式一：SSH（root 空密码，实验环境免密）
ssh -p 2222 root@127.0.0.1

# 方式二：telnet
telnet 127.0.0.1 2323
```

> 退出 QEMU：先按 `Ctrl+A`，再按 `X`。

> 安全提示：guest 内 root 为空密码，`run_qemu.sh` 默认只把 2222/2323 绑定到 `127.0.0.1`；确需外部访问时设 `BIND=0.0.0.0`，且仅限隔离的实验网络。

### 常用构建参数（环境变量）

```bash
# 指定内核 / BusyBox 版本（默认 6.12.112 / 1.36.1）
KERNEL_VERSION=6.12.112 BUSYBOX_VERSION=1.36.1 ./scripts/build.sh

# 指定目标架构（默认：macOS arm64 / Linux x86_64）
GUEST_ARCH=arm64 ./scripts/build.sh

# 调整 QEMU 内存 / 核数 / 端口
MEM=1G SMP=4 SSH_PORT=2222 ./scripts/run_qemu.sh

# 无 KVM 时显式使用纯模拟；允许局域网访问（慎用）
ACCEL=tcg CPU=max BIND=0.0.0.0 ./scripts/run_qemu.sh
```

---

## 日常使用

### 构建与增量编译

```bash
./scripts/build.sh                                # 内核/依赖有缓存则跳过，只重建 rootfs + initramfs
rm -f build/kernel/Image && ./scripts/build.sh    # 强制重编内核
```

日志：`build/build.log`、`build/kernel-build.log`、`build/experiments-build.log`。

### 从宿主机执行 guest 命令

```bash
python3 scripts/guest_exec.py 'uname -a'
python3 scripts/guest_exec.py 'cat /proc/swaps'
```

### 用户态实验

```bash
make -C experiments                              # arm64 容器内直接编译
make -C experiments CC=aarch64-linux-gnu-gcc     # x86 宿主机交叉编译
```

产物会自动打入 rootfs 的 `/usr/bin`：`pi_demo`、`watch_prio`、`dl_demo`、`latency_test`、`mem_hog`、`mlock_demo`、`huge_mmap`、`pagemap_demo`。

### 内核模块

模块需要内核构建树（`KDIR`，默认 `/tmp/kbuild`）。该目录位于构建容器内，因此要用常驻容器：

```bash
./scripts/enter_container.sh
# 容器内首次准备构建树：
rm -f /work/build/kernel/Image /work/build/kernel/bzImage
/work/scripts/build_in_container.sh      # 生成 /tmp/kbuild 与 Module.symvers
# 之后编译任意模块：
make -C /work/experiments/module/hello
```

复制到 guest 并加载：

```bash
scp -P 2222 experiments/module/hello/hello.ko root@127.0.0.1:/root/   # 密码直接回车
ssh -p 2222 root@127.0.0.1
insmod /root/hello.ko && dmesg | tail && rmmod hello
```

### 环境变量速查

| 变量 | 默认值 | 说明 |
|------|--------|------|
| `KERNEL_VERSION` / `BUSYBOX_VERSION` | `6.12.112` / `1.36.1` | 源码版本 |
| `LIBPCAP_VERSION` / `TCPDUMP_VERSION` / `RT_TESTS_VERSION` / `OPENSSH_VERSION` | 见 `scripts/versions.env` | 工具版本 |
| `GUEST_ARCH` | 随宿主：macOS→arm64，Linux x86_64→x86_64 | 目标架构 |
| `PLATFORM` | 随 `GUEST_ARCH`（`linux/arm64` / `linux/amd64`） | 构建容器平台 |
| `MEM` / `SMP` / `ISOLCPUS` | `512M` / `4` / `3` | QEMU 内存、核数与隔离核 |
| `ACCEL` / `CPU` | 自动探测 | 仅 arm64 宿主可用 `hvf`/`kvm`；x86_64 宿主为 `tcg` |
| `SSH_PORT` / `TELNET_PORT` / `BIND` | `2222` / `2323` / `127.0.0.1` | 端口转发 |

### 自检

```bash
python3 scripts/check_docs.py              # 文档链接与篇数一致性
shellcheck --severity=error scripts/*.sh   # 脚本静态检查
```

---

## 目录结构

```
Linux_kernel_study/
├── doc/            # 学习笔记（按子系统分目录，见下方导航）
├── experiments/    # 动手实验源码（C）
├── scripts/        # 构建 / 运行 / 工具脚本
├── third_party/    # 下载的内核与工具链源码（git 忽略，不入库）
├── build/          # 构建产物（git 忽略，不入库）
│   ├── kernel/Image|bzImage # 编译出的内核镜像（arm64 / x86_64）
│   ├── rootfs/             # 根文件系统
│   └── disk.img            # 数据磁盘（可 mount 到 /mnt 做实验）
└── initramfs.cpio.gz       # initramfs 包（git 忽略）
```

---

## 脚本说明

| 脚本 | 作用 | 运行环境 |
|------|------|----------|
| `scripts/build.sh` | 构建入口：build Docker 镜像 + 容器内编译 | 宿主机 |
| `scripts/build_in_container.sh` | 容器内实际构建逻辑（六步） | 容器内 |
| `scripts/versions.env` | 三方依赖版本与 sha256 校验清单 | 宿主机 / 容器内 |
| `scripts/run_qemu.sh` | QEMU 启动最小系统（arm64 宿主自动选 hvf/kvm，否则 tcg） | 宿主机 |
| `scripts/enter_container.sh` | 进入常驻容器 `linux-builder` | 宿主机 |
| `scripts/guest_exec.py` | 从宿主机执行 guest 内命令（走 telnet 通道） | 宿主机 |
| `scripts/netstat_stat.sh` | 模拟 `netstat -s`（解析 `/proc/net/snmp`） | guest 内 |
| `scripts/tcp_fin_server.py` | 制造标准四次挥手的 TCP server | 宿主机 |
| `scripts/telnet_verify.py` | 验证 telnet 通道可达 | 宿主机 |

---

## 学习文档导航（doc/）

| 目录 | 主题 | 篇数 |
|------|------|------|
| `01-build/` | 构建与环境（构建流程、initramfs、动态链接、SSH 集成） | 5 |
| `02-network/` | 网络协议栈（NAT → TCP → 拥塞控制 → 抓包实证） | 13 |
| `03-filesystem/` | 文件系统（VFS、ext4、procfs、sysfs、pstore） | 11 |
| `04-scheduling/` | 进程调度（CFS → EEVDF → RT → PREEMPT_RT） | 15 |
| `05-memory/` | 内存管理（Buddy → 页表 → 回收 → CMA/DMA-BUF/zram） | 21 |
| `06-module/` | 内核模块与驱动（字符设备 → platform → 并发 → 排查） | 22 |
| `07-can/` | CAN 总线与 SocketCAN（收发链路 → 模块架构 → 阶段小结） | 3 |
| `08-observability/` | 内核观测与追踪（ftrace） | 1 |

完整索引与学习路线见 [`doc/README.md`](doc/README.md)。

---

## 实验代码（experiments/）

| 目录 | 实验 |
|------|------|
| `pi_demo/` | 优先级反转实测（普通 mutex vs PI mutex） |
| `dl_demo/` | SCHED_DEADLINE 调度器 |
| `cpu_isol/` | CPU 隔离与实时性（latency_test） |
| `memory/` | mlock 锁页、巨页 mmap、mem_hog 内存压力 |
| `module/hello/` | 第一个内核模块（Makefile + hello.c） |

> 内核模块阶段的实验代码由学习者自己编写，AI 只讲解原理与提示，不直接改代码。

> 用户态实验统一构建：`make -C experiments`（静态链接；arm64 容器内直接执行，或宿主机交叉编译 `make -C experiments CC=aarch64-linux-gnu-gcc`）。模块实验进入对应目录 `make`，`KDIR` 可用命令行覆盖（默认容器内 `/tmp/kbuild`）。

---

## 构建流程概览

`build.sh` 在容器内完成六步：

1. 读取 `scripts/versions.env` 版本清单，按需下载源码并 sha256 校验（内核走阿里云镜像，回退 kernel.org）
2. 解压到容器 `/tmp`，再 `rsync -a` 回 `third_party/`（规避挂载盘 tar 竞态）
3. `make O=/tmp/kbuild ARCH=<arm64|x86_64> defconfig` + `make Image`（arm64）或 `make bzImage`（x86_64）
4. BusyBox **动态**编译（与 OpenSSH 共享 glibc，根文件系统只复制所需 `.so`）
5. 构建 rootfs + 写 `/init`（挂载虚拟文件系统 + 启动 sshd/telnetd + 创建数据盘 `build/disk.img`）
6. `find | cpio -H newc | gzip` → `initramfs.cpio.gz`

技术要点与踩坑记录详见 `doc/01-build/` 与 `scripts/build_in_container.sh` 注释。

---

## Git 说明

- 已纳入版本管理的内容：`doc/`、`experiments/`、`scripts/`、`.github/`、`README.md`
- 已忽略的内容：`third_party/`（三方源码，体积巨大）、`build/`（构建产物）、`initramfs.cpio.gz`、内核模块编译产物（`*.o` `*.ko` 等），见 `.gitignore`

日常提交：

```bash
git add -A && git commit -m "说明" && git push
```

## 迁移到新机器

三方源码不入库，版本与 sha256 校验清单在 `scripts/versions.env`，构建时自动下载：

1. **有网（推荐）**：`git clone` 后直接 `./scripts/build.sh`，脚本按清单从阿里云/kernel.org/清华等镜像下载源码。
2. **离线**：把本机 `third_party/` 目录（内含已下载的 tarball 缓存）随仓库一起拷贝到新机器，脚本检测到缓存会跳过下载。

> 无论哪种方式，下载/复用缓存时都会做 sha256 完整性校验。
