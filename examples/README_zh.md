# 示例

[English](README.md) | 简体中文

每个示例都是一个可运行的 `WEAVE_TEST`，同时自带断言：任何错误值、丢帧或超时都会抛
错并使本次运行失败。下面的预期输出就是 `just example-all` 的对照基准——run"通过"但看着不
对劲时，拿它比对。

## 运行

```bash
just example-sc    # systemc 后端本地跑；末行 "WEAVE TEST PASSED"
just example-vcs   # svdpi 后端 + VCS；以 "SHUTTLE CPP DEMO PASSED" 为判据
```

svdpi 后端下，`shuttle_demo.sv`（`shuttle_demo_*.sv` 各模块之上的有序顶层）与 C++ 演示在同一个
仿真器、同一个 broker 上运行：SV 监视器订阅的 `uart0.tx` 同样会收到 C++ 发布，C++ 订阅者也会收到
SV 发布。systemc 后端只跑 C++ 演示，入口是 `tests/shuttle_tests_main.cpp`。

## 每个示例练什么

| 文件 | 语言 | 覆盖的 API 面 |
|---|---|---|
| `shuttle_demo_publish.cpp` | C++ | publisher + typed 订阅（blocking 与 `nb`）、三种发布方式、retained topic、通配符模式、`subscribe_bytes`、introspection（`topic_info`/`topics`）、`capability()`、`Meta::time_fs`、发布计数（`finished`/`skipped`/`deferred`）、多 publisher |
| `shuttle_demo_anytype.cpp` | C++ | 不带类型过滤的注册：通配 pattern 上的 `subscribe_bytes` 同时是两个不同消息类型的目标，同一 pattern 上的 `subscribe<UartTx>` 只收一种；字节回调只有 `Meta::type_tag` 能告诉它帧的类型 |
| `shuttle_demo_nested.cpp` | C++ | 嵌套消息类型（一个反射结构体内含两个同类型反射结构体） |
| `shuttle_demo_inherit.cpp` | C++ | 继承消息类型（`SHUTTLE_REFLECT_DERIVED`，每层把基类子对象委派给基类 codec） |
| `shuttle_demo_namespace.cpp` | C++ | 声明在命名空间里的消息类型：经全局非限定别名反射，`type_tag` 与 SV 类对得上 |
| `shuttle_demo_ref.cpp` | C++ | 只看到引用的线路形态（`struct RefId { uint32_t object; }`）：一个转发方，用 retained 帧报到、原样转发帧，并（有界地）等 SV 侧回报往返完成 |
| `shuttle_demo_mailbox.cpp` | C++ | 邮箱即订阅者、`recv(timeout)` 排空、有界队列（`drop_oldest`/`drop_newest`/`reject`）、构造时拒绝 `OverflowPolicy::block`、`publish_now` 把 `MailboxOverflowError` 抛回调用者、拷贝共享同一队列、`close()`/`closed()`、无关联号的请求/应答 |
| `shuttle_demo_requester.cpp` | C++ | `Requester`/`serve` 与 `corr_id` 去复用、三种发送方式（`send_now`/`send_serial`/`send_concurrent`）、`recv()`/`wait_for(n)`/`wait_all`、`next_corr_id`/`inflight`/`stale_responses`、`Call::revoke()`/`cancel()`、`serve_with_cleanup`、抛异常的响应者落为 `Failure` |
| `shuttle_demo_trigger.cpp` | C++ | `Trigger`：`after(Event)` / `after(Pulse)` / `after(sv::Edge)` / `after(duration)` / `after(Task)` / `after_all` / `after_any` / `Gate`（手动 `fire()`），句柄完成与触发解耦 |
| `shuttle_demo_revoke.cpp` | C++ | 撤销：`Publication::revoke()` 配 `subscribe_with_cleanup`、`revoke_requested()`/`revoked()`/`retired()`、批量 `revoke_topic(pattern)` / `revoke_all()` |
| `shuttle_demo_msgs.hpp` | C++ | 各对象文件共用的线路层消息类型（`shuttle_demo_msgs.sv` 的镜像） |
| `shuttle_demo.cpp` | C++（顶层） | 按顺序调用各对象文件，C++ 侧唯一的 `WEAVE_TEST` |
| `shuttle_demo_trigger.sv` | SV | `shuttle_trigger`：`after_delay` / `after_pub` / `after_edge`（weave_edge）、`shuttle_posedge_watch_class` 生成的 watcher（`after(n)` 产出等 n 个上升沿的触发器）、发布时刻快照语义 |
| `shuttle_demo_revoke.sv` | SV | 撤销：`shuttle_publication::revoke()` 配 `shuttle_subscribe_with_cleanup`/`shuttle_cleanup_sink`、`revoke_requested()`/`revoked()`/`first_error()`、批量 `shuttle_revoke_topic` / `shuttle_revoke_all` |
| `shuttle_demo_anytype.sv` | SV | `"*"` 标签：一个 `shuttle_subscribe_nb(topic, sink, "*")` 收到两种类型的帧并按 `meta.type_tag` 分派；同一 pattern 上带 `UartTx::type_tag` 的注册只收到一种 |
| `shuttle_demo.sv` | SV | `shuttle_publisher`/`shuttle_subscription`/`shuttle_subscribe_nb`、一个类挂两个入口、`publish_now`/`publish_serial`/`publish_concurrent`、邮箱（纯 SV）、多 publisher、不带类型过滤的 `"*"` 注册、嵌套消息类型、继承消息类（`` `shuttle_base ``）、命名空间消息类、对象引用（`shuttle_ref_publisher`/`shuttle_ref_mailbox`/`shuttle_ref_subscription` 共用一个对象，经 C++ 转发方回环后解回同一个句柄）、经 `shuttle_ref_codec` 在请求/应答里携带引用（`shuttle_requester`/`shuttle_serve` 原样使用）、纯 SV 请求者（`shuttle_requester`/`shuttle_call` 对接 nonblocking 响应者的 `shuttle_publisher::reply`）、退订；并经 `weave_run` 启动 C++ 演示 |

C++ 侧与之一一对应：`shuttle_demo_msgs.hpp`（线路层类型）、每个演示一个对象文件
（`shuttle_demo_publish.cpp`、`_anytype.cpp`、`_nested.cpp`、`_inherit.cpp`、`_namespace.cpp`、`_ref.cpp`、
`_mailbox.cpp`、`_requester.cpp`、`_trigger.cpp`、`_revoke.cpp`），`shuttle_demo.cpp` 作为
C++ 侧唯一的 `WEAVE_TEST` 按顺序调用它们。
SV 侧一个对象一个文件：`shuttle_demo_msgs.sv`（线路层消息类），之后是 `shuttle_demo_publish.sv`、
`shuttle_demo_anytype.sv`、
`shuttle_demo_nested.sv`、`shuttle_demo_inherit.sv`、`shuttle_demo_namespace.sv`、
`shuttle_demo_ref.sv`、`shuttle_demo_mailbox.sv`、`shuttle_demo_requester.sv`、
`shuttle_demo_trigger.sv`、`shuttle_demo_revoke.sv`。每个模块自带它所演示的类，可单独运行；
`shuttle_demo.sv` 只负责实例化、调用顺序与启动 C++ 演示。

## 预期输出（svdpi 后端）

SV 与 C++ 回调的交错是调度出来的、不固定——每块内的 `[monitor]` 行相对顺序可能不同，
下面的确切计数也取决于跑了哪些演示。必须成立的是：

### uart 主题（`shuttle_demo_publish.cpp` + `shuttle_demo_publish.sv`）

```
[monitor] seq=2 addr=0x00000011 data=0x0000005a   ← SV 订阅者收到 SV 的 serial 发布
[monitor] seq=4 addr=0x00000011 data=0x0000005a   ← SV 订阅者收到 C++ 发布（同一 broker）
[async]   seq=4 addr=0x00000011 data=0x0000005a   ← C++ nb 订阅者收到 C++ 发布
[raw] topic=uart0.tx payload=8 bytes
[broker] topic=uart0.tx type=UartTx subs=6 published=8 delivered=20
```

`seq` 是按 topic 编号的 `topic_seq`，跨语言单调：跳号即丢帧。`subs=6` 数的是快照时刻
`uart0.tx` 上活着的每次注册，包括同一个 SV 类的两个入口（两次注册，与 C++ 一致）；
`delivered` 由这些注册与它们各自在场的帧数决定。

### 任意类型（`shuttle_demo_anytype.cpp` + `shuttle_demo_anytype.sv`）

```
[anytype] wildcard saw 2 frame(s): UartTx, UartBurst (25 bytes); typed UartTx saw 1
[anytype] sv wildcard saw 2 frame(s): UartTx, UartBurst; typed UartTx saw 1
```

每种语言各一个注册同时是两个类型的目标，因为它不带类型过滤（SV 侧写成 `"*"`）；同一 pattern 上
带 tag 的注册只收到一帧——另一类型根本不进它的目标集，因此也不会计入 skipped 或 dropped。
`25 bytes` 是两个编码后载荷之和（8 + 17）：字节订阅者拿到的就是发布出去的那段字节，不做解码。

### `shuttle_demo_mailbox.cpp`

```
[mailbox] publish_now filled it synchronously: size=3 received=3
[mailbox] drained 3 frame(s) (sum=6), then recv(1ms) returned empty
[mailbox] recv() got data=7 seq=4
[capped] drop_oldest: capacity=2 received=5 overflowed=3 survivors=4,5
[capped] drop_newest: capacity=2 received=2 overflowed=3 survivors=1,2
[reject] subscriber cpp sub N -> shuttle: mailbox overflowed (capacity 1)
[block] rejected at construction: ...
[alias] a copy reads the same queue (data=9, 0 left in the original)
[close] drains to 11, then recv() throws: ...
[rpc] request data=21 -> reply ch=3 data=42
```

`received` 数的是被队列接下的帧（所以 `drop_oldest` 会显示 `received=5` 而只剩 2 帧
存活）；`overflowed` 数的是挤出/拒收。`reject` 复用常规 `Failure` 通道——不另开记账——
句柄里的 `N` 是注册顺序的订阅者 id。

### `shuttle_demo_requester.cpp`

```
[driver] addr=0x04 corr_id=1 -> 2 resp(s), 2 target(s)
[driver]   status=0 value=0x01004
[driver]   status=1 value=0x00000
[driver] demux ok: A=0x01006 B=0x01002
[driver] observer: 2 resp(s), 3 target(s), observed=1
[driver] no responder: 0 resp(s), subscribers=0
[driver] responder cpp sub ... failed: device is not responding
```

一次请求扇出到两个寄存器块；因为 `corr_id` 全程挂在回执 topic 上，各块回自己的裁
决。旁观者场景说明为什么有非应答订阅者时不能用 `wait_all`：该用
`wait_for(<响应者数>)`。

### `shuttle_demo_trigger.cpp`

```
[alarm] code=1
[alarm] code=2
[alarm] code=3
[alarm] code=4
[alarm] code=5
[alarm] code=6
[alarm] code=7
[alarm] code=8
[alarm] code=9
```

顺序不固定——`code=2` 要等事件 set、`code=3` 要等 worker 任务结束、`code=5` 要等脉冲
fire、`code=6` 要等命名跨界边沿 fire、`code=7` 要等两个赛跑事件里先到的那一个——但
必须恰好跑九个回调，且九个 `result()` 都返回。`code=8` 与 `code=9` 是 `Gate`：`code=8`
在 1ms 条件远未到达时就由 `fire()` 启动，`code=9` 在这次 fire 之后发布、立刻启动——
放行是闩锁，不是边沿。

### 撤销（`shuttle_demo_revoke.cpp` + `shuttle_demo_revoke.sv`）

```
[revoke] one frame: hook ran, target settled revoked, no failure
[revoke] batch: revoke_topic swept 2, revoke_all swept the last 1
[revoke] retired: a target unsubscribed after the snapshot settles retired
```

两半各打印前两行（`retired` 只有 C++ 侧有，无 SV 镜像）。`revoke_topic("rev.batch.*")`
恰好返回 2——前缀下两帧——重复调用返回 0；`revoke_all()` 对剩下的一帧返回 1。被撤销
的目标落为 `revoked`（计入 `finished()`），不留 `Failure`。

### SV 触发（`shuttle_demo_trigger.sv`）

```
[trigger] after_pub: second frame followed the first to completion
[trigger] after_edge: callback started when the edge fired
[trigger] watch: two posedges, then the callback started
```

`after_delay` 让帧在回调开始前空等 100ns；`after_pub` 把第二帧拴在第一帧的终态之后；
`after_edge` 在 `weave_edge` fire 时启动回调。

## 工作约定

每个示例文件开头都有一块注释说明场景；代码随后断言注释里写的值，注释因此不会悄悄
漂移。新增示例遵循同样的形状（注释 → 场景 → 断言），并在上面的表格里加一行；新增对象
需要 C++ 侧一个 `void shuttle_demo_<subject>()` 文件（由 `shuttle_demo.cpp` 调用）、一个 SV 模块、
`xmake.lua` 里 `shuttle_examples_svdpi_vcs` 的编译清单行，以及本文件的一行。
