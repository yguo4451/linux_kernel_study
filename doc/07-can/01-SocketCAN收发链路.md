# 42. SocketCAN 收发链路：从 write() 到 raw_rcv()

> 阶段六第一课。用 QEMU 里的 vcan 虚拟 CAN 网卡，把一帧 CAN 报文从用户态 `write()` 一路追到 `raw_rcv()`。全程贴 6.12.112 真实源码行号，并实测两个坑：**CAN ID 进制**、**`CAN_RAW_RECV_OWN_MSGS` 默认关闭导致自己收不到自己发的帧**。

## 一、为什么 CAN 被抽象成 net_device

SocketCAN 没有另造一套 IO 模型，而是把 CAN 控制器做成 **`net_device`**（`ARPHRD_CAN`），于是：

```
你以为只属于以太网的东西，CAN 全部复用：
  网卡抽象 net_device     → can0 / vcan0 就是一个网络接口
  收包入口 netif_rx()     → CAN 帧也走这条主路径
  协议分发 dev_add_pack() → CAN 注册 ETH_P_CAN 包类型
  ip link / ifconfig      → 建接口、起接口、看统计
  PF_PACKET (tcpdump)     → 理论上也能抓 CAN 帧
```

这就是为什么学 CAN 能把 `06-module` 的模块/设备/并发知识一次性串起来，同时补上「网络设备驱动」这块空白。

### 分层结构

```mermaid
flowchart TB
    A["用户态 write()/read()"] --> B["SocketCAN 协议族 PF_CAN"]
    B --> C["net/can/raw.c<br/>CAN_RAW 套接字"]
    C --> D["net/can/af_can.c<br/>ID 过滤分发 + 注册 ETH_P_CAN"]
    D --> E["net_device 抽象"]
    E --> F["drivers/net/can/vcan.c<br/>虚拟 CAN（实验用）"]
    E --> G["真实 CAN 控制器驱动<br/>flexcan / m_can ..."]
```

## 二、环境：vcan 从 0 到 UP

### 2.1 内核要有 vcan（arm64 defconfig 没有！）

```
$ grep CONFIG_CAN build/kernel/.config
CONFIG_CAN=m
CONFIG_CAN_RAW=m
CONFIG_CAN_DEV=m
# CONFIG_CAN_VCAN is not set     ← ★ defconfig 默认关，必须手动开
```

开启（已写入 `scripts/build_in_container.sh`，保证可复现）：

```bash
scripts/config --file /tmp/kbuild/.config -m CAN_VCAN -m CAN_VXCAN
make -C third_party/linux-6.12.112 O=/tmp/kbuild ARCH=arm64 olddefconfig
make -C third_party/linux-6.12.112 O=/tmp/kbuild ARCH=arm64 -j8 modules
```

> **增量编译技巧**：vcan 是 tristate，改成 `=m` 后只需 `make modules`，**不用重编 Image**（Image mtime 不变），几秒钟出 `drivers/net/can/vcan.ko`。前提是 `/tmp/kbuild` 里 `vmlinux.o` 和 `Module.symvers` 还在——没有 `Module.symvers` 会导致 modpost 报 `_printk undefined`。

### 2.2 加载与建接口（guest 内）

```bash
insmod can.ko && insmod can-dev.ko && insmod can-raw.ko && insmod vcan.ko
ip link add dev vcan0 type vcan
ip link set vcan0 up
```

`ip link add ... type vcan` 的机制：BusyBox `iplink.c: do_add_or_delete()` 解析 `type` 关键字，构造 `IFLA_INFO_KIND="vcan"` 的 netlink 消息，内核用 `rtnl_link_ops` 按 kind 匹配到 `vcan.c: vcan_link_ops`（`.kind = "vcan"`）。**不需要 iproute2**。

### 2.3 坑：BusyBox `ip` 没有 `-d`

```
/tmp # ip -d link show vcan0
Usage: ip [OPTIONS] address|route|link|tunnel|neigh|rule [ARGS]
OPTIONS := -f[amily] inet|inet6|link | -o[neline]
```

`ip.c` 里 `ip_parse_common_args()` 只认 `-family` / `-oneline`。查看 CAN 接口改用：

```bash
ip link show vcan0
ifconfig vcan0                              # BusyBox ifconfig 信息更全
cat /sys/class/net/vcan0/flags               # 位掩码，见下
cat /sys/class/net/vcan0/type                # 280 = ARPHRD_CAN
```

`flags` 位值（`include/uapi/linux/if.h`）：

| 标志 | 位值 | vcan 默认 |
|---|---|---|
| `IFF_UP` | `1<<0` = 0x1 | `ip link set up` 后置位 |
| `IFF_NOARP` | `1<<7` = 0x80 | 恒置位（CAN 没有 ARP） |
| `IFF_ECHO` | `1<<18` = 0x40000 | **仅 `echo=1` 加载时置位** |

## 三、报文结构 `struct can_frame`

```c
struct can_frame {
	canid_t can_id;   /* 32 位：低 11 位标准 ID / 29 位扩展 ID + 标志位 */
	__u8    len;      /* 数据长度 0~8（经典 CAN） */
	__u8    __pad;
	__u8    data[8];
};
```

`can_id` 的标志位（`include/uapi/linux/can.h`）：

| 标志 | 含义 |
|---|---|
| `CAN_EFF_FLAG` 0x80000000 | 扩展帧（29 位 ID） |
| `CAN_RTR_FLAG` 0x40000000 | 远程请求帧 |
| `CAN_ERR_FLAG` 0x20000000 | 错误帧 |
| `CAN_SFF_MASK` 0x000007FF | 标准帧 ID 掩码 |

## 四、完整收发链路（发一帧，收一帧）

```
write(can_frame)
 │
 ├─[1] raw_sendmsg()                    net/can/raw.c:979
 │        can_send(skb, ro->loopback)      ro->loopback 默认 1（raw.c:385）
 │
 ├─[2] can_send()                       net/can/af_can.c
 │        skb->protocol = ETH_P_CAN        ← 关键：伪装成以太网协议号
 │        skb->pkt_type = PACKET_LOOPBACK  ← 告诉驱动「这帧要回环」
 │        vcan 没置 IFF_ECHO → 核心自己造副本：
 │            newskb = skb_clone(skb)
 │            can_skb_set_owner(newskb, skb->sk)   ← sk 被继承！
 │        dev_queue_xmit(skb) ─────────► vcan_tx()：!echo → 只计数 + consume_skb
 │        netif_rx(newskb) ─────────────┐
 │                                      │
 ├─[3] __netif_receive_skb_core()  ◄────┘  按 skb->protocol=ETH_P_CAN 查 ptype_base
 │        找到 af_can.c:898 dev_add_pack(&can_packet) 注册的 can_rcv
 │
 ├─[4] can_rcv()                        net/can/af_can.c:685
 │        校验 dev->type == ARPHRD_CAN
 │
 ├─[5] can_receive()                    net/can/af_can.c:652
 │        统计 rx_frames；can_set_skb_uid()
 │        rcu_read_lock()
 │        can_rcv_filter(net->can.rx_alldev_list)   ← 监听所有设备的 socket
 │        can_rcv_filter(dev_rcv_lists)             ← 本设备的过滤表
 │
 ├─[6] can_rcv_filter()                 net/can/af_can.c:577
 │        按桶遍历：RX_ALL / RX_FIL / RX_INV / rx_sff[id] / rx_eff[hash]
 │        deliver(skb, rcv) → rcv->func(skb, rcv->data)
 │
 └─[7] raw_rcv()                        net/can/raw.c:137
          if (!ro->recv_own_msgs && oskb->sk == sk)
                  return;              ← ★ 自己发的帧在这里被丢掉（见第六节）
          skb_clone → sock_queue_rcv_skb → read() 取走
```

### 三个值得记住的设计点

1. **`skb->protocol = ETH_P_CAN`**：CAN 把自己伪装成一种链路层协议号，从而完整复用 `netif_rx` → `__netif_receive_skb_core` → `ptype_base` 的分发机制。这是「用一个包类型注册钩子」的经典用法，和 `ETH_P_IP`、`ETH_P_ARP` 平级。
2. **过滤表分桶**：`rx_sff[2048]` 直接按 11 位标准 ID 做哈希下标（O(1)），扩展帧用 `effhash()`；`RX_ALL/RX_FIL/RX_INV` 三个链表处理通配/掩码/取反匹配。这是 CAN 高频收帧的性能基础。
3. **RCU 保护过滤表**：`can_rcv_filter` 全程在 `rcu_read_lock()` 里遍历 `hlist_for_each_entry_rcu`——读多写极少（注册/注销 socket）的典型场景，正是 `doc/06-module/20` 讲的那套。

## 五、坑一：CAN ID 的进制

```c
/* can_test.c */
do_send(s, strtoul(argv[3], NULL, 0), argv[4]);
                        /* ↑ base=0：带 0x 才按十六进制解析 */
```

传 `123` 没有 `0x` 前缀 → 解析成**十进制 123 = 0x7B**：

```
[user  ] sent  id=0x07B len=3     ← 你以为发的是 0x123
```

修法：`strtoul(argv[3], NULL, 16)`，或传 `0x123`。

> 这类「静默语义错误」不会报错，只能靠**打印输出对账**发现。凡是「按数值语义读参数」，都要在打印里把进制写清楚（`%03X` + 注释）。

## 六、坑二（核心）：`recv_own_msgs` 默认关闭

### 现象

```
/tmp # ./can_test both vcan0 123 AABBCC
interface vcan0 -> ifindex 3
[user  ] sent  id=0x07B len=3
[user  ] timeout, got 0 frame(s)      ← 发出去了，收不到
```

接口是 UP 的，`write()` 返回成功，帧也走完了整条链路——但收不到。

### 根因（源码铁证）

```c
/* net/can/raw.c:386 —— 默认关闭「接收自己发的帧」 */
ro->recv_own_msgs    = 0;

/* net/can/raw.c:137 —— raw_rcv() 第一件事就判这个 */
static void raw_rcv(struct sk_buff *oskb, void *data)
{
	...
	/* check the received tx sock reference */
	if (!ro->recv_own_msgs && oskb->sk == sk)
		return;
```

`oskb->sk` 为什么等于 `sk`？`can_send()` 的注释直接给了答案：

> The reference to the originating sock may be required by the receiving socket to check whether the frame is its own. Example: can_raw sockopt `CAN_RAW_RECV_OWN_MSGS`. Therefore we have to ensure that `skb->sk` remains the reference to the originating sock...

而且回环副本是 `can_skb_set_owner(newskb, skb->sk)` 造的——**发送者身份被显式继承到回环帧上**。

uapi 文件的注释也写得很清楚（`include/uapi/linux/can/raw.h:63`）：

```c
CAN_RAW_LOOPBACK,       /* local loopback (default:on)       */
CAN_RAW_RECV_OWN_MSGS,  /* receive my own msgs (default:off) */
```

### 两个修法

**A. 打开 `recv_own_msgs`（一行）**

```c
int one = 1;
setsockopt(s, SOL_CAN_RAW, CAN_RAW_RECV_OWN_MSGS, &one, sizeof(one));
```

**B. 收发用两个 socket（更贴近真实）**——`cansend` 和 `candump` 是两个进程、两个 socket：

```
socket_tx  → write()            # 发送者
socket_rx  → bind() + read()    # 接收者，不是「自己」，不会被丢
```

> **这解释了 SocketCAN 世界的常识**：`candump` 能看到 `cansend` 发的帧，不是因为它特殊，而是因为**它不是那个 socket 自己**。单 socket 想自收自发，必须显式打开 `CAN_RAW_RECV_OWN_MSGS`。

### 修好后的实测

```
interface vcan0 -> ifindex 3
[user  ] sent  id=0x07B len=3
[user  ] recv  id=0x07B len=3 data=AABBCC
[user  ] timeout, got 1 frame(s)          ← 最后一行的 timeout 是 do_recv(s,4) 等第 2 帧超时，正常
```

## 七、两条回环路径：核心模拟 vs 驱动 echo

`vcan` 的 echo 是**模块参数且默认关闭**：

```c
/* drivers/net/can/vcan.c:68 */
static bool echo; /* echo testing. Default: 0 (Off) */
module_param(echo, bool, 0444);
```

| | `echo=0`（默认） | `echo=1` |
|---|---|---|
| `IFF_ECHO` | 不置位 | `vcan.c:167` 置位 |
| 谁做回环 | **CAN 核心**：`can_send()` 里 `skb_clone` + `netif_rx(newskb)` | **驱动**：`vcan_tx()` 里 `can_create_echo_skb()` + `vcan_rx()` |
| `vcan_tx` 行为 | `!echo` 分支：只加 `rx_packets` 统计，`consume_skb()` | `loop` 分支：造 echo skb 再进接收路径 |
| 观测点 | `can_send` 的 `netif_rx` | `vcan_tx` 的 `vcan_rx` |

`vcan_tx` 里那句注释把逻辑说透了：

```c
if (!echo) {
	if (loop) {
		/* only count the packets here, because the
		 * CAN core already did the echo for us */
		stats->rx_packets++;
	}
	consume_skb(skb);
	return NETDEV_TX_OK;
}
```

**对照实验**：

```bash
rmmod vcan
insmod vcan.ko echo=1        # 0444 只读，只能加载时指定
ip link add dev vcan1 type vcan && ip link set vcan1 up
cat /sys/class/net/vcan1/flags     # 应多出 0x40000 (IFF_ECHO)
```

真实 CAN 控制器驱动通常**自己做硬件回环**并置 `IFF_ECHO`（有些硬件支持 listen-only / loopback 模式），核心层就不再造副本——所以两条路径都得懂。

## 八、观测工具：`/proc/net/can/`

`net/can/proc.c` 注册了 8 个文件：

| 文件 | 内容 |
|---|---|
| `stats` | 全局收发/匹配计数（`rx_frames`、`matches`、`tx_frames`、drops） |
| `reset_stats` | 写任意值清零计数 |
| `rcvlist_all` | `RX_ALL` 桶：绑定到该设备的所有接收者 |
| `rcvlist_fil` | `RX_FIL` 桶：`can_id + mask` 精确/掩码过滤 |
| `rcvlist_inv` | `RX_INV` 桶：取反过滤 |
| `rcvlist_sff` | 标准帧按 ID 索引的桶 |
| `rcvlist_eff` | 扩展帧按 hash 索引的桶 |
| `rcvlist_err` | 错误帧接收者 |

```bash
cat /proc/net/can/rcvlist_all     # bind 之后才有条目，可验证「socket 注册成功」
cat /proc/net/can/stats           # matches 增长与否，判断 distributor 层是否分发出去
```

排查价值：**`matches` 增长但用户态读不到** → 问题在 socket 层（如本节 `recv_own_msgs`）；**`rx_frames` 增长但 `matches` 不涨** → 问题在过滤表（filter/mask 不匹配）。

## 九、排查方法论（本例的五步复盘）

| 步 | 本例做法 |
|---|---|
| ① 现象 | `sent` 成功但 `recv` 超时 0 帧；先把「假问题」剔掉（`ip -d` 是 BusyBox 不支持，不是接口异常） |
| ② 信息源 | `/proc/net/can/stats`、`/proc/net/can/rcvlist_all`、`dmesg`、`lsmod`、`cat /sys/class/net/vcan0/flags` |
| ③ 判断链 | 接口 UP → `write` 返回成功 → 说明发送路径通 → 反查**接收**路径 → 定位到 `raw_rcv` 第一个 `if` |
| ④ 坑 | 只看「发送成功」就以为整条链路通了；把 `ip -d` 的 usage 当成驱动故障 |
| ⑤ 通用方法 | **「发成功≠收成功」时，从接收链路的第一个 `return` 往回读**——内核的丢弃点永远是函数开头那几个 `if` |

**怎么想到去查 `recv_own_msgs`**：`write()` 成功 + 接口 UP + 没有 `dev_queue_xmit` 丢包 → 帧必然进了接收路径；CAN 收包入口只有 `can_rcv` 一个，顺着读到 `raw_rcv` 第一行就看到「自己发的帧」判定。**内核里 90% 的「收不到」都是某个 `if (...) return;`**。

## 十、练习与下一课

**练习**

1. 用 `echo=1` 重做一遍，用 `cat /sys/class/net/vcanX/flags` 证明 `IFF_ECHO` 置位，并说明这次回环发生在哪一层。
2. 改成方案 B（两个 socket），再验证一遍「发的人收不到、旁观的人收得到」。
3. 给 `can_test` 加 `filter` 模式：`setsockopt(CAN_RAW_FILTER)` 只收 `0x123`，用 `rcvlist_fil` 验证注册生效。
4. 抓一次 `cat /proc/net/can/stats` 前后差值，把 `rx_frames`/`matches`/`tx_frames` 的变化与你的收发次数对上账。

**下一课**：`can_rcv_filter` 的过滤桶与 `CAN_RAW_FILTER` 二进制过滤表；之后进入 `hello_can.ko`——用 `can_rx_register()` 在内核态截获 vcan0 的帧。
