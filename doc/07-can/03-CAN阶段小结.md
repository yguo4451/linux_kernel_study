# 44. CAN 阶段小结：SocketCAN 核心机制

> 阶段六第一块「SocketCAN 核心机制」的收尾课。把 `07-can/01`、`07-can/02` 两篇 + 全程 QEMU 实测，整理成一张知识地图、一张链路总图、一张 API 速查、一份实测数字、一份踩坑清单、一份能力自检。之后进入 `hello_can.ko`（内核态截获）与 CAN FD/真实控制器。

## 一、阶段定位

CAN 学习复用 `net_device` 抽象，是「网络协议栈（阶段二）+ 设备驱动（阶段五）」两条主线的交汇点：

```
阶段二（网络）      netif_rx / dev_add_pack / ptype_base  ──┐
                                                          ├─→ CAN 收发链路
阶段五（模块驱动）  net_device / EXPORT_SYMBOL / RCU / 模块编译 ──┘
```

学完这块，你对 `doc/06-module/00` 那张「用户态→VFS→cdev→platform→硬件」图之外，补上了「网络设备驱动」这条平行支线。

## 二、模块架构地图

```
net/can/          协议层（SocketCAN 核心）
  af_can.c + proc.c   can.ko      PF_CAN 协议族 + 收包分发 + /proc/net/can
  raw.c               can-raw.ko  CAN_RAW 套接字
  bcm.c / gw.c / isotp.c / j1939/ 其他协议（未展开）

drivers/net/can/  设备层
  dev/               can-dev.ko  驱动公共框架（bittiming/dev/netlink/rx-offload）
  vcan.c             vcan.ko     虚拟网卡
  vxcan.c            vxcan.ko    虚拟成对隧道
  flexcan/ m_can/ sja1000/ ...   真实控制器（车载常用 flexcan、m_can）

include/
  uapi/linux/can.h   用户态 API（can_frame/canid_t/can_filter）
  linux/can/core.h   协议层接口（can_proto/can_rx_register/can_send）
  linux/can/can-ml.h 多链接层数据（过滤表 ★）
  linux/can/dev.h    设备层接口（can_priv ★）
```

核心分工：**`net/can/` 管协议与套接字，`drivers/net/can/` 管硬件与 net_device**，中间靠 `include/linux/can/` 约定接口。

## 三、核心数据结构速查

| 结构 | 位置 | 关键字段 | 作用 |
|------|------|---------|------|
| `struct can_proto` | `core.h:30` | type/protocol/ops/prot | 协议注册表项 |
| `struct can_dev_rcv_lists` | `can-ml.h:55` | `rx[4]` + `rx_sff[2048]` + `rx_eff[1024]` | 每个网卡的过滤表 |
| `struct receiver` | `af_can.h:51` | can_id/mask/func/data/sk | 一个订阅 = 一个节点 |
| `struct can_ml_priv` | `can-ml.h:62` | 内嵌 dev_rcv_lists | 挂在 net_device 上的 CAN 私有数据 |
| `struct can_priv` | `dev.h:44` | bittiming/echo_skb/state/ctrlmode/do_* | 驱动公共数据 |
| `struct can_frame` | `uapi/can.h` | can_id/len/data[8] | 经典 CAN 帧 |
| `struct can_filter` | `uapi/can.h:287` | can_id/can_mask | 过滤器 |
| `struct can_pkg_stats` | `af_can.h:66` | rx/tx/matches + 三套速率 | `/proc/net/can/stats` 数据源 |

## 四、收发链路总图

```
用户态 write(can_frame)
  → raw_sendmsg()          net/can/raw.c:908   (can-raw.ko)
       skb->dev = dev
  → can_send(skb, loop)    net/can/af_can.c:200 (can.ko)
       skb->protocol = ETH_P_CAN；非 IFF_ECHO → skb_clone 造回环副本
  → dev_queue_xmit → vcan_tx()  vcan.c:86      (vcan.ko)
  → netif_rx(副本) → __netif_receive_skb_core → 按 ETH_P_CAN 找到 can_rcv
  → can_rcv()              af_can.c:685  校验 ARPHRD_CAN
  → can_receive()          af_can.c:652  统计 + rcu_read_lock + 过滤分发
  → can_rcv_filter()       af_can.c:577  按桶匹配
  → deliver()              af_can.c:571  rcv->func + matches++
  → raw_rcv()              raw.c:128     recv_own_msgs 判定 → 入队列
用户态 read() 取走
```

跨 4 次模块边界：`can-raw → can → vcan → can → can-raw`，对接点：

| 接口 | 方式 | 位置 |
|------|------|------|
| `can_send` | `EXPORT_SYMBOL` | `af_can.c:280` |
| `can_rx_register` | `EXPORT_SYMBOL` | `af_can.c:442` |
| `can_rcv` | `dev_add_pack` 注册 | `af_can.c:894` |

## 五、过滤分发机制速查

### 注册侧决策树 `can_rcv_list_find`（`af_can.c:364`）

```
mask 含 CAN_ERR_FLAG → RX_ERR（错误帧）
can_id 含 CAN_INV_FILTER → RX_INV（取反）
mask == 0            → RX_ALL（收所有）
单 ID 精确订阅        → rx_sff[id] / rx_eff[effhash(id)]（O(1)）
其余                 → RX_FIL（掩码匹配）
```

### 收包侧匹配顺序 `can_rcv_filter`（`af_can.c:577`）

```
① entries==0 返回 ② 错误帧→RX_ERR ③ RX_ALL ④ RX_FIL ⑤ RX_INV ⑥ rx_sff/rx_eff
```

### 性能与并发

- 标准帧 11 位直接数组下标 O(1)；扩展帧 `effhash`（`af_can.c:326`）折 10 位
- 全程 RCU：读热路径 `rcu_read_lock`，写冷路径 `spin_lock_bh`（注册/注销 socket）

## 六、过滤语义与套接字选项

| 项 | 值/语义 | 位置 |
|----|---------|------|
| 匹配式 | `received_can_id & mask == can_id & mask` | `uapi/can.h:281` |
| `MASK_ALL` | **0**（不是全 1！默认过滤器"收所有"） | `raw.c:66` |
| `CAN_INV_FILTER` | `0x20000000` 置在 can_id | `uapi/can.h:292` |
| `CAN_RAW_FILTER_MAX` | 512 条 | `raw.h:54` |
| 多过滤器默认 | OR（`raw_rcv` per-CPU 去重防重复投递） | `raw.c:169` |
| `CAN_RAW_JOIN_FILTERS` | 变 AND（join_rx_count 计数） | `raw.c:179` |

## 七、实测数字总表

| 观测 | 结果 | 结论 |
|------|------|------|
| vcan UP 后 flags | `0x81`（IFF_UP\|IFF_NOARP） | CAN 无 ARP，`IFF_ECHO=0x40000` 仅 echo=1 时置位 |
| `can_test send 123` | `id=0x07B` | `strtoul(base=0)` 十进制解析（进制坑） |
| 单 socket 自收自发 | 收 0 帧 | `recv_own_msgs` 默认关（`raw.c:386`） |
| `rcvlist_all` bind 后 | 出现 `vcan0 000 00000000 ... raw` | 默认 filter mask=0 落 RX_ALL |
| `rcvlist_all` 进程退出后 | `(vcan0: no entry)` | receiver 随 socket 生命周期 |
| `matches` | 0 → 1 | `deliver()` 里 `atomic_long_inc`（`af_can.c:571`） |
| `stats` | TXF=1 RXF=1 RXMF=1 MRCV=2 | MRCV=2 证明 recv+send 两 socket 曾同时 bind |
| `stats` total vs max rate | TXR=0 但 MTXR=1 | 统计窗口不同：全生命周期 vs 1s 峰值 |

## 八、踩坑清单

1. **进制坑**：`strtoul(base=0)` 无 `0x` 前缀按十进制解析——`123` 变 `0x07B`（两次复现）
2. **`recv_own_msgs` 默认关**：`raw_rcv` 开头 `if (!recv_own_msgs && oskb->sk == sk) return`
3. **回环两条路**：`echo=0` 核心造副本 vs `echo=1` 驱动回环；`echo` 是只读模块参数（`vcan.c:68`）
4. **`/proc/net/can` 在 guest**：宿主 macOS 无 `/proc`，必须 ssh 进 guest
5. **scp 端口大写 `-P`**：小写 `-p` 是保留时间戳
6. **vcan 不在 defconfig**：需 `scripts/config -m CAN_VCAN -m CAN_VXCAN` + 增量 `make modules`（不重编 Image）

## 九、能力自检清单

- [ ] 能画出 5 个 `.ko` 与源码文件的对应关系及依赖方向
- [ ] 能默写收发链路 7 个函数的调用顺序与所在文件
- [ ] 能解释 `can_rcv_list_find` 的决策树（一个 filter 进哪个桶）
- [ ] 能解释 `can_rcv_filter` 的匹配顺序（一帧先查哪个桶）
- [ ] 能说清 `MASK_ALL = 0` 为什么"收所有"
- [ ] 能解释 `recv_own_msgs` 默认关闭的源码依据
- [ ] 能解释 `stats` 里 total / current / max 三套口径的差异
- [ ] 能解释 `/proc/net/can/rcvlist_*` 每列对应 `struct receiver` 的哪个字段
- [ ] 能说出内核模块用 `can_rx_register(sk=NULL)` 与 socket 订阅的区别

## 十、缺口清单（后续路线）

| 主题 | 说明 |
|------|------|
| `hello_can.ko` | 内核态 `can_rx_register` 截获帧（已讲原理，待写代码） |
| CAN FD / CAN XL | `canfd_frame`(64B)、`canxl_frame`(2048B)，`CAN_RAW_FD_FRAMES` 默认关 |
| `can-dev` 位时序 | `bittiming.c` / `calc_bittiming.c`，波特率计算 |
| 错误处理 | bus-off / error-passive，`CAN_ERR_FLAG` 错误帧 |
| 真实控制器 | flexcan / m_can 驱动，接真实硬件 |
