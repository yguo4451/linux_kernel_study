# 43. CAN 模块架构：五个 .ko 与源码树对应关系

> 阶段六第二课。把上一课 `insmod` 进去的 `can.ko` / `can-dev.ko` / `can-raw.ko` / `vcan.ko` / `vxcan.ko` 逐一对应回源码文件，讲清「协议层 `net/can/`」与「设备层 `drivers/net/can/`」的分工、核心数据结构、模块加载流程，以及一帧数据如何在多个模块之间跳转。

## 一、CAN 子系统在源码树里的位置

CAN 没有像 TCP 那样单独占一层，而是**横跨两处**（协议栈 + 设备驱动）：

```
third_party/linux-6.12.112/
├── net/can/            ← 协议栈层（SocketCAN 核心，对应 can.ko / can-raw.ko ...）
│   ├── af_can.c        can.ko 的主文件：PF_CAN 协议族 + 收发分发
│   ├── proc.c          can.ko 的 /proc/net/can 统计
│   ├── raw.c           can-raw.ko：CAN_RAW 套接字
│   ├── bcm.c           can-bcm.ko：广播管理器
│   ├── gw.c            can-gw.ko：CAN 网关/路由
│   ├── isotp.c         can-isotp.ko：ISO-TP 传输层（诊断）
│   └── j1939/          can-j1939.ko：商用车协议
│
├── drivers/net/can/    ← 设备驱动层（对应 can-dev.ko / vcan.ko / 真实控制器）
│   ├── dev/            can-dev.ko：驱动公共框架（bittiming/dev/netlink/rx-offload）
│   ├── vcan.c          vcan.ko：虚拟 CAN（实验用）
│   ├── vxcan.c         vxcan.ko：虚拟 CAN 隧道（成对）
│   └── flexcan/ m_can/ sja1000/ ...   真实控制器（车载常用 flexcan、m_can）
│
└── include/
    ├── uapi/linux/can.h        用户态 API（can_frame/canid_t，uapi 可进 libc）
    └── linux/can/
        ├── core.h              协议层接口（can_proto/can_rx_register）
        ├── can-ml.h            多链接层数据（过滤表结构，★核心）
        └── dev.h               设备层接口（can_priv，★核心）
```

记住这个「两半」分工：**`net/can/` 管"协议与套接字"，`drivers/net/can/` 管"硬件与 net_device"**，中间靠 `include/linux/can/` 的头文件约定接口。

## 二、五个 .ko 各是什么（Makefile 是入口）

模块划分的直接证据在三个 Makefile 里：

- `net/can/Makefile`：`can-y := af_can.o`（+ `proc.o`）、`can-raw-y := raw.o`
- `drivers/net/can/dev/Makefile`：`can-dev-y := skb.o` + bittiming/dev/netlink 等
- `drivers/net/can/Makefile`：`obj-$(CONFIG_CAN_VCAN) += vcan.o`

| .ko | 来源 | 职责 |
|-----|------|------|
| `can.ko` | `net/can/af_can.c` + `proc.c` | **核心协议族**：注册 PF_CAN、收包分发、过滤表 |
| `can-raw.ko` | `net/can/raw.c` | **CAN_RAW 套接字**：用户态 `socket()` 真正用的那一层 |
| `can-dev.ko` | `drivers/net/can/dev/` | **驱动公共框架**：位时序计算、netlink 配置、echo 管理等 |
| `vcan.ko` | `drivers/net/can/vcan.c` | 虚拟网卡，不碰硬件 |
| `vxcan.ko` | `drivers/net/can/vxcan.c` | 虚拟成对隧道 |

**加载顺序就是依赖顺序**（上一课 `insmod can.ko → can-dev.ko → can-raw.ko → vcan.ko`）：

```mermaid
flowchart TB
    CAN["can.ko<br/>af_can.c：PF_CAN 协议族 + 收包分发"] --> RAW["can-raw.ko<br/>raw.c：CAN_RAW 套接字"]
    DEV["can-dev.ko<br/>dev/：驱动公共框架"] --> VCAN["vcan.ko<br/>vcan.c：虚拟网卡"]
    CAN --> VCAN
    RAW --> CAN
```

- `can-raw` 依赖 `can` 的 `can_proto_register()` 才能把 CAN_RAW 协议挂上去；
- `vcan` 依赖 `can` 的 `can_rcv()`（收包钩子）和 `can-dev` 的 netdev 框架。

## 三、核心数据结构（数据优先读法）

### 3.1 协议表项：`struct can_proto`（`include/linux/can/core.h:30`）

```c
struct can_proto {
	int type;              /* socket 类型，如 SOCK_RAW */
	int protocol;          /* 协议号，如 CAN_RAW */
	const struct proto_ops *ops;   /* sock->ops：sendmsg/recvmsg 实现 */
	struct proto *prot;            /* sk 分配器：obj_size、init */
};
```

`can.ko` 维护一张表 `proto_tab[CAN_NPROTO]`（`af_can.c:82`），每个协议模块（raw/bcm/isotp/j1939）加载时都往里面**注册一项**。这就是「一个核心、多种协议」的扩展点——**为什么你只 `insmod` 了 raw，却还能再加 bcm/isotp，而不用改 `af_can.c` 一行**。

### 3.2 过滤表：`struct can_dev_rcv_lists`（`include/linux/can/can-ml.h:55` ★最核心）

```c
#define CAN_SFF_RCV_ARRAY_SZ (1 << CAN_SFF_ID_BITS)  /* 1<<11 = 2048 */
#define CAN_EFF_RCV_HASH_BITS 10
#define CAN_EFF_RCV_ARRAY_SZ (1 << CAN_EFF_RCV_HASH_BITS)  /* 1024 */

enum { RX_ERR, RX_ALL, RX_FIL, RX_INV, RX_MAX };   /* can-ml.h:53 */

struct can_dev_rcv_lists {
	struct hlist_head rx[RX_MAX];              /* 4 条通用链表 */
	struct hlist_head rx_sff[CAN_SFF_RCV_ARRAY_SZ];  /* 2048 桶：标准 ID 直接下标 */
	struct hlist_head rx_eff[CAN_EFF_RCV_ARRAY_SZ];  /* 1024 桶：扩展 ID 哈希 */
	int entries;
};
```

每个 CAN 网卡都挂一个 `can_ml_priv`（`can-ml.h:62`），里面嵌着这个 `dev_rcv_lists`。**每个 socket 订阅（bind 的 can_filter）就变成表里的一个 `struct receiver` 节点**（`af_can.h:51`）：

```c
struct receiver {
	struct hlist_node list;
	canid_t can_id;      /* 过滤值 */
	canid_t mask;        /* 过滤掩码 */
	atomic_long_t matches;
	void (*func)(struct sk_buff *skb, void *data);  /* 命中回调 = raw_rcv() */
	void *data;
	struct sock *sk;
	struct rcu_head rcu; /* RCU 延迟删除 */
};
```

### 3.3 设备私有数据：`struct can_priv`（`include/linux/can/dev.h:44`）

```c
struct can_priv {
	struct net_device *dev;
	struct can_bittiming bittiming;      /* 位时序（波特率） */
	unsigned int echo_skb_max;
	struct sk_buff **echo_skb;           /* 回显帧队列 */
	enum can_state state;                /* error-active/passive/bus-off */
	u32 ctrlmode;                        /* FD/loopback/listen-only 等模式 */
	int (*do_set_bittiming)(struct net_device *dev);  /* 控制器要实现的回调 */
	int (*do_set_mode)(struct net_device *dev, enum can_mode mode);
	...
};
```

这是 `can-dev.ko` 给**所有真实控制器驱动**提供的公共骨架：驱动只需要 `alloc_candev()` 拿到 `can_priv`，再填几个 `do_*` 回调，剩下的位时序计算、netlink 配置、echo 管理都交给 can-dev。

## 四、模块加载时发生了什么

### 4.1 `can.ko`：`can_init()`（`net/can/af_can.c:870`）

```c
static __init int can_init(void)
{
	/* 校验 can_frame/canfd_frame/canxl_frame 内存布局一致 */
	BUILD_BUG_ON(offsetof(struct can_frame, len) !=
		     offsetof(struct canfd_frame, len) || ...);

	rcv_cache = kmem_cache_create("can_receiver", sizeof(struct receiver),
				      0, 0, NULL);          /* ① 建 receiver 缓存 */
	register_pernet_subsys(&can_pernet_ops);             /* ② 每个 netns 的过滤表 */
	sock_register(&can_family_ops);                      /* ③ 注册 PF_CAN 协议族 */
	dev_add_pack(&can_packet);                           /* ④ 注册收包钩子 */
	dev_add_pack(&canfd_packet);
	dev_add_pack(&canxl_packet);
	return 0;
}
```

四个动作里最值得记住的是 **④ `dev_add_pack`**：它把 `can_rcv` 注册成 `ETH_P_CAN` 这个包类型的处理函数，这样 `netif_rx()` 收到 CAN 帧后能自动路由过来。**CAN 完全复用以太网的分发机制**，这是第一课讲过的那个设计。

### 4.2 `can-raw.ko`：`raw_module_init()`（`net/can/raw.c:1083`）

```c
static __init int raw_module_init(void)
{
	register_netdevice_notifier(&canraw_notifier);   /* 监听网卡插拔 */
	can_proto_register(&raw_can_proto);              /* 把 CAN_RAW 挂进 proto_tab */
}
```

其中 `raw_can_proto`（`raw.c:1072`）是 `struct can_proto` 的一个实例，`ops` 指向 `raw_ops`（`raw.c:1045`，里面的 `.sendmsg = raw_sendmsg`、`.recvmsg = raw_recvmsg`）。

## 五、收发数据流：跨模块跳 4 次

发一帧（`can_test` 的 `write()`）：

```
用户态 write(can_frame)
  → raw_sendmsg()            net/can/raw.c:908   (can-raw.ko)
       skb->dev = dev（ifindex 找 net_device）
       → can_send(skb, loop) net/can/af_can.c:200 (can.ko)
            设置 skb->protocol = ETH_P_CAN
            非 IFF_ECHO → 自己 skb_clone 一份回环副本
            → dev_queue_xmit()  → vcan_tx()     vcan.c:86 (vcan.ko)
            → netif_rx(副本)    → __netif_receive_skb_core
  ←───────── 按 ETH_P_CAN 找到 can_rcv ←────────
  → can_rcv()    af_can.c:685   校验 dev->type == ARPHRD_CAN
  → can_receive() af_can.c:652  统计 + 过滤分发
  → can_rcv_filter() af_can.c:577  遍历 rx[RX_ALL/RX_FIL/RX_INV] + rx_sff[id]/rx_eff[hash]
  → deliver() af_can.c:571 → rcv->func() = raw_rcv()   raw.c:128 (can-raw.ko)
       → sock_queue_rcv_skb → 用户态 read() 取走
```

**注意模块边界在数据流里跳了 4 次**：`can-raw`(发) → `can`(分发) → `vcan`(网卡) → `can`(收包分发) → `can-raw`(收)。这就是为什么这几个 `.ko` 缺一不可——每一跳都跨一次模块边界，靠 `EXPORT_SYMBOL` 的接口对接：

- `can_send()` —— `EXPORT_SYMBOL`，供 raw/bcm/isotp 调用；
- `can_rx_register()` —— `EXPORT_SYMBOL`（`af_can.c:442`），供各协议注册过滤器；
- `can_rcv()` —— 通过 `dev_add_pack` 注册，供网络栈回调。

## 六、三个必须记住的设计点

1. **一套分发核心，多种协议**：`can.ko` 只负责"收包 → 按 ID/掩码过滤 → 回调"，不关心协议细节。CAN_RAW、BCM、ISO-TP、J1939 都是往 `proto_tab` + 过滤表里插自己的 `receiver`。新增协议**不用改 `af_can.c` 一行**。

2. **过滤表是性能核心**：11 位标准 ID 直接用 `rx_sff[can_id]` 下标 O(1) 定位（`can-ml.h:49` 的 2048 桶），29 位扩展 ID 用 `effhash()` 折叠到 10 位（`af_can.c:326`）。高频收帧时不用线性遍历所有 socket。

3. **RCU 保护读多写少的过滤表**：`can_rcv_filter()` 全程 `rcu_read_lock()`，注册/注销才用 `spin_lock_bh`。这套就是 `doc/06-module/20` 讲过的 RCU 实战场景——收包是热路径（每帧都要走），改表是冷路径（只在 bind/close 时发生）。

## 七、观测与对照

```bash
lsmod                                  # 看 5 个模块的引用计数与依赖（Used by）
cat /proc/net/can/rcvlist_all          # bind 后出现 receiver 条目，验证注册
cat /proc/net/can/stats                # rx_frames/matches/tx_frames 对账
```

- `can-raw.ko` 的 `Used by` 计数 = 用它 `socket()` 的进程数；`can.ko` 的计数 = 依赖它的协议模块数。
- `rcvlist_*` 直接对应 `can_dev_rcv_lists` 里的桶，`entries` 字段就是桶里的节点总数。

## 八、练习与下一课

**练习**

1. 用 `lsmod` 确认 5 个模块的 `Used by` 依赖链，画出与本文第二节 mermaid 图一致的依赖方向。
2. `insmod can.ko` 后、`insmod can-raw.ko` 前，`cat /proc/net/can/stats` 是否已存在？这证明 `/proc/net/can` 是哪个模块建的。
3. 找到 `gw.c` 里 `can_rx_register()` 的调用，说明 CAN 网关如何复用 `can.ko` 的过滤分发机制。

**下一课**：`can_rcv_filter` 的过滤桶细节 + `CAN_RAW_FILTER` 二进制过滤表；之后进入 `hello_can.ko`——用 `can_rx_register()` 在内核态截获 vcan0 的帧。
