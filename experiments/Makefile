# 用户态实验统一构建：静态链接，便于直接拷进 guest 运行
#   make            # 编译全部
#   make clean      # 清理
# 容器内（arm64 原生）直接 make；宿主机交叉编译可传 CC=aarch64-linux-gnu-gcc
CC ?= gcc
CFLAGS ?= -O2 -static -pthread

BINS := pi_demo/pi_demo pi_demo/watch_prio \
        dl_demo/dl_demo \
        cpu_isol/latency_test \
        memory/mlock_demo memory/huge_mmap memory/mem_hog memory/pagemap_demo

all: $(BINS)

%: %.c
	$(CC) $(CFLAGS) -o $@ $<

clean:
	rm -f $(BINS)

.PHONY: all clean
