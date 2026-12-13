# 内核模块构建公共规则
# 用法：模块 Makefile 里先写 `obj-m += foo.o`，再 `include ../common.mk`
#
# KDIR 可用环境变量或命令行覆盖：
#   容器内（默认）: /tmp/kbuild（scripts/build_in_container.sh 的 O= 输出目录）
#   宿主机编译    : make KDIR=/path/to/linux-6.12.112
KDIR ?= /tmp/kbuild
PWD := $(shell pwd)

all:
	$(MAKE) -C $(KDIR) M=$(PWD) modules

clean:
	$(MAKE) -C $(KDIR) M=$(PWD) clean

.PHONY: all clean
