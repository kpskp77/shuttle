# shuttle 架构

写给要理解或改动 shuttle 实现的人：broker 模型、三条发布路径，以及代码为什么长成这样。
逐条对照 diff 的操作约束在 [AGENTS.md](../AGENTS.md)；svdpi/systemc 的后端边界与完整 DPI
协议在 [backends.md](backends.md)；定位在 [README](../README.md)，概念、术语与公开 API 在
[用户指南](user-guide_zh.md)。

## 一切推导所依赖的模型

**仿真进程是协程，不是 OS 进程**（这条继承自 weave）：任一时刻只有一个进程在跑 C++ 代
码，它不被抢占，只在 weave 的显式阻塞点挂起。本文的每条保证都能从这里推出来；抓住这条
模型，没写出来的规则大致也能自己推。

模型之外，shuttle 只多了一件事：**发布 = 快照 + 预约交接**。发布调用在那一刻就把载荷与
目标集合锁死（一份不可变的*帧*），之后每个目标的帧都交给它在注册时就已定死的回调入口。帧
在调用返回后不再变化；框架要回答的只剩三个问题：每个目标的回调何时跑、从哪个入口跑、这
次尝试落在哪个终态。仿真时间是稀缺资源，所以真正有意思的决策都在同一个问题上打转：哪些
回调可以花仿真时间，允许在哪里花。

后面到处要用这几条推论：

- broker 状态（`topics` / `subs` / `pubs`）是无锁的普通数据；一段 check-modify 序列只要
  中间不挂起，就是原子的。`shared_ptr` 的引用计数能安全跨语言边界，也是同一个道理。
- 所有"后台"投递都跑在 weave 任务里，broker 不引入线程。跨订阅者并行、FIFO 顺序，都是
  weave 调度器的性质，不是 broker 代码的性质。
- 要活过挂起点的状态，必须在挂起点*之前*就一致——从那一刻起，别的进程随时可能来读。

## 边界与契约

```
                      ┌──────────────────────────── user code ────────────────────────────┐
                      │  C++: Publisher<T> subscribe<T> Publication Subscription Trigger  │
                      │  SV : shuttle_publisher #(T) shuttle_subscribe sink(_nb) handle   │
                      └───────────────┬────────────────────────────────────────┬──────────┘
                                      │ public headers (include/shuttle/*.hpp) │ SV package (sv/shuttle_pkg.sv)
        ┌─────────────────────────────▼───────────┐         ┌──────────────────▼────────────┐
        │  broker core (src/broker/)              │         │ shuttle_pkg.sv                │
        │  Topic table / wildcards / type binding │         │  registry / sub / handle      │
        │  three publish schedulings / retained   │<──DPI──>│  trigger / event / publisher  │
        │  C++ API and handles: src/*.cpp         │         │  frame pull + {>>{}} packing  │
        └───────┬────────────────────────▲────────┘         └───────────────────────────────┘
                │ backend-agnostic       │ backend boundary (7-entry detail::backend facade,
     ┌──────────▼─────────┐   ┌──────────┴─────────┐          src/backend/backend.hpp)
     │ backend/svdpi/     │   │ backend/systemc/   │
     │ bridge + DPI face  │   │ no SV bridge:      │
     │ FrameContext+scope │   │ dispatch* throws   │
     └──────────┬─────────┘   └────────────────────┘
                ▼
        weave (task/event/port; both backends)  ← concurrency, single-active-process contract
```

- broker 核心不认识 DPI，也不认识 SystemC。它与外部只经 `src/backend/backend.hpp` 里那七
  个入口的 `detail::backend` 门面打交道（`available` / `dispatch` / `dispatch_nb` /
  `revoke` / `note_retired_delivery` / `take_retired_delivery` / `frame_revoked`）。时间**不在**
  门面里：`Meta::stamp` 和所有超时算术直接读 `weave::now()`。
- `src/backend/<backend>/` 各目录互不 include，也没有 `SHUTTLE_BACKEND_*` 宏。换后端就是
  换目录（选谁由 `xmake.lua` 的 `add_files("src/backend/<backend>/**.cpp")` 决定）。后端
  隔离只有一处例外：svdpi 是唯一带 FFI 通道的后端，所以只有它的 `facade.cpp` 额外看得见
  broker 内部（`broker/broker.hpp`、`detail/publication.hpp`）。FFI 不会长出第二个调用方。
- C++ ↔ SV 的边界本身——载荷怎么传、作用域怎么算、import/export 表、字节布局——以
  [backends.md](backends.md) 为准。
- `include/shuttle/detail/abi.hpp` 是第二层公开接口（稳定 ABI）：随包安装，按版本管理。但
  用户代码只经 `publisher.hpp` / `subscription.hpp` 间接包含它，因为 `Publisher<T>` /
  `subscribe<T>` 这些公开模板必须在用户的翻译单元里看见 `pub_*` / `sub_*` 的声明。
- `mailbox.hpp` 与 `requester.hpp` 是纯头文件组件：没有 `.cpp`，没有导出符号，broker 里不
  留状态。状态都在头文件对象自己身上。

## 术语

下文用到的术语——帧、目标、入口、投递、链、终态——定义见[用户指南的术语表](user-guide_zh.md#术语表)，
各条决策直接引用它们。只有两个实现层术语是本文档自己的：**delivery unit** 是投递的后台执行者
（`serial` 每帧一个 weave 任务，`concurrent` 每订阅者一个）；**bookkeeping** 是这些终态在每帧 /
每订阅者 / 每 topic 上的计数器。

## 关键设计决策

### 一次注册 = 一个订阅者 = 一个入口

订阅者走哪个入口，由注册时调用的那个函数决定：C++ `subscribe(fn)` / SV
`shuttle_subscribe` 给 blocking 入口，C++ `subscribe(nb(fn))` / SV `shuttle_subscribe_nb`
给 nonblocking 入口；`serve(...)` 同样一分为二。公开 API 里没有运行时的 `Capability`
参数，也永远不用 `$cast` 探一探类实现了哪些 interface class，再顺手登记两个入口。

理由：入口是*注册*的属性，不是类的属性，而且必须在调用处一眼看见。做成运行时参数，入口
就在调用处隐形，两种语言的 `subscriber_count()` / `publish_now` 也会跟着错位。要两个入口的
订阅者注册两次。另一个备选是按类自动登记两个入口，这个方案已经删掉，正因为它把能力变成
了类级属性——在 C++ 的模型里说不通。

可观察的后果：`Subscriber` 只存一个 `Capability cap`，`deliver` 只读它。SV 桥的 `caps`
参数只收 1 或 2，别的一律拒绝。

### blocking / nonblocking 说的是回调，不是调用

`blocking` / `nonblocking` 描述*回调*能不能消耗仿真时间，不是入口是否阻塞它的调用方。
`publish_now` 的同步段只调用 nonblocking 入口；默认 `defer` 策略下，同一次发布的 blocking
目标照样执行，但从后台链上、在 `publish_now` 返回之后。

`NowPolicy` 只对 blocking 目标生效：

| 策略 | 行为 | 时间后果 |
|---|---|---|
| `reject` | 抛 `CapabilityError`（C++）/ 返回 null + last_error（SV） | 该帧从未发布：`seq`、retained 与计数器都不前进 |
| `skip` | 丢掉这些目标，计入 `skipped()` | 其余目标不受影响 |
| `defer`（默认） | 把帧里的 blocking 目标交给该 topic 的串行链（nonblocking 目标当场跑完） | 这些回调在 `publish_now` 返回后执行 |

对 nonblocking 目标，`skip` 与 `defer` 分辨不出来：两者都在 `publish_now` 返回前做完。真正
的约束来自 DPI：export *task* 不能跑在 import *function* 的调用链里（`Error-[DPI-INCDIC]`），
所以 `dispatch_now` 先按能力给目标分组，同步循环里只剩 nonblocking。

### 链尾在发布时交接——或在触发时交接

`publish_serial` 与 `publish_now(defer)` 共用每 topic 一条 FIFO 链，于是有了一条能验证的定
律：**同一 topic 的后台投递顺序 = 入队顺序**——立即触发的帧在发布调用内入队，延迟帧在触发
时刻入队。`publish_concurrent` 在同一规则上给每 `<topic, subscriber>` 一条链：订阅者之间并
行，每个订阅者自己的连续帧严格 FIFO。两条链互不混入：`serial` 帧永不进入 per-订阅者链，反
之亦然，跨发布方式之间不保序。

交接本身不可交换，必须发生在同一个不挂起的段里。每帧捕获自己排在其后的那个链尾链接，再把自
己装成新的链尾：

```cpp
// 立即帧：交接发生在发布调用内
ChainLinkPtr prev = chain_join(topic, 0, mine);  // 本帧排在其后的链接
if (prev) pub->blocked_by.push_back(prev);       // 链尾为空 = 之前没有在途帧

// 延迟帧：先 wait_trigger，任务内做同一步
```

投递单元等 `prev` 的任务，自己走到终态就把 `mine` 放行——成不成都一样。最初的 bug 是在*完成*
时去读 `topics[topic].chain`，而不是在入队时就捕获：一次并发发布把别帧的链尾装了上去，本帧
该做的放行永远不发生，此后该 topic 的每一帧都永久阻塞——现象是仿真时间停在最后一个事件上、
一句报错都没有。放行靠的是单元自己的任务终态，不是函数体里的某一句，所以失败或被取消的单元
照样放行：没有任何出口能跳过它。

延迟帧不许在发布那一瞬间就占住链尾。`after(Event)` 这类延迟没有上界；占住链尾会连同 topic
后续的每一帧（包括根本没有触发器的帧）一起扣下，`publish_serial(...).wait()` 因此永久死
锁——最坏的情况是触发器要由*排在后面的同 topic 帧的回调*来满足，那就成了真死锁。

串行链的代价是跨订阅者的队头阻塞：一个订阅者的回调必须整个跑完，下一个才开始。这是明码标
价的取舍；要绕开它只有一个出口，`publish_concurrent`——只保留每订阅者 FIFO，放弃跨订阅者
顺序。

链尾是 `shared_ptr` 持有的 `ChainLink{task}`，因为等待方必须看见**活值**：按值拷贝会把句柄
冻在交接那一刻。`task` 是放行这条链接的投递任务，取自 `weave::create_task` 返回的句柄、只写
一次：帧在建立投递单元的那一刻就知道它是谁，而一条停在链里却没有句柄的链接会被读成“没有什
么可等”。旁边不再另存一个 id——这个句柄既是放行信号，又是自等待判定要比的身份，而已经终态
的任务 await 会立即返回，所以放行之后才到的等待方也漏不掉它。`Broker::remove_sub` 会擦掉该
订阅者的链尾槽，所以退订永远不会让链链接在 `topics` 里越堆越多。

等任务而不等私有事件，多出一个事件没有的风险：前驱的*结局*会顺着 await 传过来。
`Task::await()` 对失败的前驱重抛它的异常，对被取消的前驱抛 `CancelledError`，而排在它后面的
这一帧仍然欠着自己的投递。所以 `await_chain` 只把链接当顺序读：失败早已记在前驱自己的
`PubState` 上，`cancelled()` 用来区分是链接自己被取消、还是取消落在了等待方自己身上，后者照
样重抛。两者谁先到终态不改变任何计数：前驱怎么做完的，本帧都照样投递、照样记在自己的账上。

### 自等待在等待处诊断，不在入队处

在回调里对本 topic 发布，再 `wait()` 新帧，任何 FIFO 设计都会死锁：`serial` 里内层帧排在本
帧后面；`concurrent` 下只要目标集里包含发布者自己的注册，结论一样。诊断靠
`ChainLink::task`：`detail::check_self_blocked` 在挂起**之前**运行于
`Publication::wait()` / `wait(timeout)` / SV `shuttle_c_wait_pub_`，`blocked_by` 里任何一条链
链接属于调用中的任务，就经 `weave::fatal` 结束仿真。

为什么放在等待处：对本 topic 只发布不等待（中继、转发）是合法用法，而那时链尾确实握在发起
这一帧的投递任务手里——同一个观察如果放到入队处判定，必然误报。为什么是致命而不是异常：这
一帧永远产不出一个能交回的结果，能 catch 只会把诊断变成静默挂死。报告走核心判定契约违例的
同一个 `weave::fatal`，带等待图，两个后端分别以 `$fatal` / `SC_REPORT_FATAL` 收尾。仍然诊
断不出来的是两个*无关*任务之间的环：链所有权只能证明"在等自己"，证明不了任意等待图。

### 批量等待只认快照，调用者也不例外

`wait_topic(pattern)` / `wait_all()` 与 `revoke_topic` / `revoke_all` 用的是同一张在途快照，
区别只在于前者等、后者撤销。调用时复制 `Broker::active_pubs`，等这份副本里的每一帧结束；
快照之后才发布的帧不在等待范围。计数形式返回快照里的帧数，带超时形式在到期时返回 false。
被撤销的帧仍然会完成，因此也满足等待——撤销改变的是帧的结果，不是它是否完成。失败不在
这里汇总：这里只等完成，不做 `result_all()`；要读失败，仍从自己保留的句柄上取
`failures()`。

快照语义有一个绕不开的后果：在投递回调里调 `wait_all()`，快照必然包含这个回调
正在投递的帧，而该帧要等回调返回才可能完成。`wait_topic(pattern)` 只在 pattern 命中当前投递帧
时才会遇到同样的问题；等一个无关 topic 是合法且有用的。这里的取舍是把这种永远等不完的
调用判为致命错误，而不是把调用者自己的帧从集合里去掉：一个悄悄把调用者正在投递的帧排除
在外的 `all`，已经不是 all，而 catch 只会把诊断变成静默挂死。因此仍用上面自等待的
`weave::fatal` 报告。

检查要覆盖两种情况，因为帧可能以两种方式落在调用任务的栈上。serial/concurrent 帧的投递
任务保存在 `PubState::units` 里（serial 一个，concurrent 每个目标一个）；`publish_now` 的
同步段没有 unit，所以用 `PubState::sync_owner` 在这段前后记录任务 id，并在返回前恢复。
`check_batch_self_wait` 同时检查这两处；`wait_matching` 随后对快照里的每一帧执行
`check_self_blocked`，也覆盖那些排在调用者持有的链后面的帧。`sync_owner == 0` 对应没有 weave
任务的 SV 零延时回调；普通 `initial` 块不在同步段里，因此不会命中。

这里刻意不用全局投递栈。回调可以停在 weave 阻塞点上；如果所有任务共用一份栈，一帧就会被
算在已经不再投递它的任务头上，两个无关任务互相等对方的帧时就会误报。按帧记录开销也更小：
`deliver` 的热路径没有多出 `current_task()` 调用，只有批量等待本身会查一次。边界与上面的
自等待相同——无关任务之间的环仍然诊断不出来。

### quiesce 反复取快照，而不是取一张更大的快照

`quiesce_topic(pattern)` / `quiesce_all()` 等到在途集合为空。它不能只取一次快照：
调用者挂起期间发布的帧不在那张快照里；如果只等完手头这张就返回，后来的帧仍在运行。
因此每一轮都重新取快照并等完，下一轮再检查这期间新增的帧；只有某一轮看到匹配集合
为空才返回。在这个协作模型里，从观察到空集合到返回之间没有挂起点，别的任务插不进来发布，也不需要 active-set
变化事件或全局代数计数器。

这也意味着 quiesce 不返回帧数：它看到多少帧，取决于系统在等待期间发布了多少。
无超时形式不返回值；带超时形式在截止前看到空集合就返回 true，截止时仍有匹配帧在途则返回
false。持续发布的系统可以让无超时形式一直等下去；带超时形式仍会在截止时返回 false。这正是
quiescence 的含义，不是漏掉唤醒。

自等待诊断与批量等待相同：投递回调里的 `quiesce_all()`，以及 pattern 覆盖当前投递帧的
`quiesce_topic()`，永远等不到空集合，会在第一次挂起之前就经 `weave::fatal` 结束运行。回调
可以 quiesce 一个无关 topic；每一轮仍对快照执行 `check_self_blocked`，因为一帧完成可能释放
一条链，而后面几轮本来要等这条链。

### 退订立即生效；在途投递记为 retired

快照只保证*谁被选中*，不保证*一定会被调用*。两个来源都必须记成 `retired` 终态（计入
`dropped`，永不进 `delivered`，不产生 `Failure`）：

- C++ 侧：`Broker::remove_sub` 置 `Subscriber::removed`，`deliver` 在按 kind 分发**之前**查
  这个标志。这一查是必须的，因为快照握着 `shared_ptr`——漏掉它，已退订的回调真的会跑。
- SV 侧：`shuttle_registry_` 用 `retired_[id]` 静默丢弃（只有从未登记过的 id 才在
  `shuttle.sub` 上写一行 `error`），丢弃时调 `shuttle_c_sub_retired_`；`Broker::deliver` 在
  export 返回后通过 `take_retired_delivery()` 把这次投递转成 retired。

两个来源互不相交，谁也替代不了谁：C++ 的标志看不见 SV 侧
`shuttle_subscription::unsubscribe()`（它直接删注册表条目），SV 的报告也覆盖不到 C++ 订阅者。
早年只有 SV 来源产生 `retired`，C++ 却真的投给了已退订的回调——一种后端专属终态，在模型里
说不通。反过来的方案——SV 侧也把帧留住——代价更大：要跨语言的在途引用计数，还要
`unsubscribe()` 返回之后仍有回调在跑，两样都比丢一帧更糟。

### 撤销是帧在途时做的决定，不是一条新的投递路径

`unsubscribe()` 说的是"这个订阅者走了"；`revoke()` 说的是"这一帧不该到达"。两者正交：撤销
的对象是 `Publication`，退订的对象是 `Subscriber`；已经退订的订阅者在被撤销的帧里仍然记
retired，不记 revoked。

撤销不是新的投递路径，而是第二个终态来源，所以它沿用同一套记账。目标是记账单位，撤销动作落
在*投递单元*上，而这两者不是同一个数：

- `concurrent`：每个订阅者一个 task，一个目标一个单元；
- `serial`、以及 `now(defer)` 的后台半段（它的 blocking 目标交给一条独立的串行帧）：
  **整个帧就一个** task，取消它等于取消帧，而不是取消"当前这个目标"。所以
  `PubState::slots` 逐目标记录它此刻是否正在回调里（`TargetSlot::active`）、撤销是否在它 active
  时被接受（`TargetSlot::revoke_seen`），以及它的终态（`TargetSlot::end`）；正在跑的串行目标交给
  自己收到的 `CancelledError` 了结，它后面的目标因为永远不会启动，直接结算成 `revoked`。

存在哪些时间窗、撤销能打断什么、够不到什么、之后计数器怎么记，这些是对用户的契约，写在
[用户指南](user-guide_zh.md) 的“撤销一帧的语义”一节。这里只留让它成立的机制：
`Broker::revoke_pub` 对还没启动的目标立即结算，对停在 weave 阻塞点上的目标取消投递单元的 task，
并在那一刻 active 的每个槽位上记下撤销先到（`TargetSlot::revoke_seen`）——有没有钩子都记。
`Broker::deliver` 在回调返回时读这个槽位事实，所以处在 shield 后面、外部区域里或 nonblocking
入口中的目标，即使 weave 从未打断它，也结算成 `revoked`：结算记录的是哪个终态先成立，不是代码
遭遇了什么。

为什么非得有清理钩子：`Task::cancel` 是协作式的，它只能在阻塞点停下回调，撤不回回调已经改
过的东西（弹掉的队列槽、写进 scoreboard 的条目、驱动过的 SV 信号）。钩子是收拾这一帧残留
的唯一地方，而且它跑在取消**之前**——取消之后回调已经在退栈，晚跑的清理会和它要修补的代码
互相踩。

钩子是注册的属性，不是帧的属性：它在订阅时传入（`subscribe_with_cleanup<T>(topic, cb,
on_cleanup)`、`shuttle_subscribe_with_cleanup`），因此静态可知、只跑一次、且写在订阅者的
类型里。一帧的每个目标都会被撤销，有没有钩子都一样；钩子只决定这帧残留的清理跑在哪里。于是
它**只**对撤销时处于 `active` 的目标调用——没启动的目标没有残留要收，已经返回的目标
早就收完了；它拿到的就是帧载荷本身（raw 帧给的是原始字节流，不会递一个空指针），不是回调解
码出来的那份。

只有 blocking 入口能带钩子，理由来自取消机制，不来自注册面。`Task::cancel` 只在 weave 阻塞
点停下回调，所以钩子只在存在这种阻塞点的地方才有意义：它必须在这个点被允许抛异常之前跑完。
nonblocking 回调没有这种点——取消注入不进去，而且它跑的时候别的协程也跑不了（单活跃进程），
所以撤销要看到它正在运行，只可能来自压在同一个栈上层的回调：`publish_now` 的同步段没有投递
单元可取消，而确实会调用 nonblocking 入口的 `serial` / `concurrent` 单元在那个位置永远不可中
断。挂在它上面的钩子只可能对着一个还在继续跑的回调执行，比没有钩子更糟。因此能力由登记那次
调用定死，一个注册 = 一个入口仍然成立：带钩子的注册就是一个 blocking 注册。

响应方一侧是同一个注册：`serve_with_cleanup<Req, Resp>(req_pattern, resp_topic, handler,
on_cleanup)` 复用 `serve` 的 body，走 `subscribe_with_cleanup`，因为 C++ 的 responder 就是普通
可调用对象，可以阻塞。SV 侧同一个注册写作 `shuttle_serve::with_cleanup`，它的 handler 实现
`shuttle_cleanup_responder`（`task` 形态再加一个 `cleanup(TReq, meta)`——参数已解码，与 C++ 的
`const Req&` 一致，因为持有这个接口的 adapter 本身带类型参数）：`serve` 自己持有订阅，钩子必须
穿过工厂交给它替用户建立的那次注册，而工厂是唯一能把它命名出来的地方。异步应答的服务——等一段
延迟之后、从另一个进程里——仍然手写组合：用 `shuttle_cleanup_sink` 加
`shuttle_subscribe_with_cleanup` 登记，稍后再用 `shuttle_publisher::reply` 应答，因为没有任何
adapter 能替它决定“什么时候算答完”。两条路都受支持，谁也不是权宜之计。

export task 同样没法从 C++ 侧展开：它就是 C++ 调用方的那一帧栈，它不返回，C++ 就拿不回控制权。
撤销还是进得去，因为 SV 代码真正睡下去的等待点是框架自己的：`shuttle_c_wait_pub_` 挂在一个 weave
`Event` 上，而调用进程是 weave 任务时这次等待带中止腿。取消投递单元就取消了那次等待，入口回答
`SHUTTLE_WAIT_CANCELLED` 并把取消重挂到调用任务上，于是 SV 回调余下部分在它下一个 C++ 侧等待点
被中断。卡在 weave 看不见的地方——普通 `#delay`、等一个 SV event——的回调中断不了，撤销只能等它
返回。

帧的撤销标志仍然在整次派发期间被*发布*（`backend::FrameScope`，读的就是帧自己的
`revoke_requested`），responder adapter 在应答前问的是同一个事实（`shuttle_c_frame_revoked_`），
所以被撤销的请求永远不会被回答：撤销之后才算出来的答案谁也收不到。

这个标志按投递任务发布，不是按进程：blocking 入口在 export 里挂起，同时可以有好几个这样的投
递挂在半路，恢复顺序由调度器决定，不是后进先出——只留一个格子，就会把一帧的标志交给另一帧的
回调。它也不是终态通道，所以任何后端都不许自造终态；后端唯一上报的仍然是 retired 通道（在途
退订只有 SV 注册表知道）。

### 撤销只落在 weave 看得见的地方

`Task::cancel` 是协作式的，而且同一时刻只有一个协程在跑，所以撤销唯一能打断的东西，是停在（或
者走到）weave 阻塞点上的回调；其余形态都会跑完它所在的那段区域。这是 weave 模型的推论，不是
broker 的缺陷，broker 把这件事讲清楚，而不是一带而过——有哪几种形态、shield 这条让一段逻辑保持原子的
边界、每种形态的结算方式，都列在[用户指南](user-guide_zh.md)里。broker 保证的是结果始终可数、
不撒谎：钩子对撤销时 active 的每个目标只跑一次，而撤销在它完成之前就够到的目标，永远不会被记成
`delivered`。

一次撤销的作用域是快照，不是策略：

- `Publication::revoke()`——这一帧；
- `revoke_topic(pattern)`——所有在途帧中 `meta.topic_name` 具体名匹配该模式的帧（NATS 语
  法，与订阅用同一个匹配器）。它匹配的是帧的主题名，不是订阅模式，所以形参用 `string_view`
  就够，broker 的状态也不用跟着动；
- `revoke_all()`——所有在途帧。

两个批量形式都返回"本次调用新推进到撤销中的帧数"，所以第二次调用返回 0、什么都不会重跑；
它们都不等待（等待仍然由 `wait()` 负责），也不碰 retained 值、topic 序号、topic 生命期，更
不阻止后续发布。匹配需要一张在途发布登记表（`Broker::active_pubs`，发布时加入、`pub_complete`
里删除），批量调用先取它的快照再逐个撤销——钩子可能自己发布或完成帧，直接遍历活表等于自己
把迭代器弄失效。

两个特例是模型的推论，不需要各自的规则：

- `publish_now` 的同步段从外面撤不了——调用还在发布方的栈帧里，别人根本没机会跑。同步段里的
  回调可以撤销它自己所属的帧，这时适用普通规则：那个目标在撤销时是 active 的，结算成 `revoked`，
  它后面的目标不会再跑。它的 defer 半段是一个完整的后台发布，所以句柄上的撤销转发给它
  （`PubState::deferred_pub`），计数在完成时合并回来，`publish_now` 句柄上的 `revoked()` 才对得
  上账。
- `Requester::call()` 是一次发布加一个回执订阅；撤销不会悄悄取消这次调用，而
  `Call::revoke()` 是唯一把两侧一起做完的动词（`publication().revoke()` 加 `cancel()`），
  返回值就是帧给出的答复。手写两步仍然可以——句柄本来就暴露这两半——只是“这个请求不要了”
  的调用方不该被迫记住两件事。

### 目标集 = 名字 ∩ 类型，快照时定死；类型不相交即非目标

目标选择在发布调用时一次做完（`Broker::match_subs(topic, tag)`，拿 `Subscriber::filter_tag`
和帧的 `meta.type_tag` 求交）。类型不相交的订阅者不是目标：没有 `target_count`，没有投递单
元，没有 `dropped`，也不出现在 `subscriber_count()` 里。所以 `deliver` 从不复检标签。

理由：`subscribe<T>("uart.*")` 订阅的是 *`uart.*` 下的 T 类事件*；别的类型的帧从来不是它的
帧。标签写错了更早就会炸——订阅时由 `Broker::check_filter_early`、首次绑定时由
`Broker::check_bind_compat` 抛 `TypeMismatchError`。后者存在，是因为 SV 订阅者带着标签却不
声明绑定；没有它，写错的标签会按注册顺序把订阅者静默排除在每一帧之外。`deliver` 里还有最后
一道防线：`raw_ops` 帧（topic 未绑定、纯字节）碰上 typed 订阅者时抛 `PublishError`，而不是
把 `vector<byte>` 强转成 `T`。

`Subscriber::filter_tag` 为空不是“类型不相交”：它对名字匹配的每一帧都成立，`subscribe_bytes`
与 SV 的字节 sink 就是这样注册的。但它只在内部存在，用户侧的入口没有一个能直接写出空 tag。
通配有自己的拼写 `"*"`（与 topic pattern 里的 `*` 同一个符号），由 `svdpi` 翻成空 filter：
`subscription_tag` 接受 `"*"`、拒掉 `""`，`publication_tag` 两个都拒（一帧只属于一个类型）。
SV 的订阅入口把 tag 当必填实参，能省略的地方默认取 `$typename(T)`，绝不默认 `""`：默认空串
会让“忘了写 tag”和“要所有类型”变成同一个表达式，下游无法区分，而外部载荷从不被重新解释，
错误只会在 SV 回调里以解错的数据出现，离真正写错的那行很远。

### 完成只在一个地方推进

`Publication::finished()` 的含义是"已经到达终态的目标数"，按目标推进它只有一处：
`Broker::target_finished()`：

```cpp
void target_finished(const std::shared_ptr<PubState>& pub) {
  if (++pub->finished == pub->target_count && !pub->done_flag) pub_complete(pub);
}
```

每条按目标结算的路径都得走它——投递成功、retired 跳过、回调抛异常、串行单元的单元级失败（没
尝试到的目标也要补齐计数）。没有"单元末尾一次把 `finished` 置成 `target_count`"的分支；那样
写会让 `done()` 在真完成之前就成立。唯一一次批量推进是 `publish_now(defer)` 的合并：这些目标
没有自己的 slot，所以延迟链的 `on_complete` 一步加上它的 `target_count`
（`pub->finished += n`），然后调 `pub_complete`。`pub_complete()` 先跑钩子再 set `done_ev`，所以被事件唤醒的等
待方永远看不到"SV 进程还没被唤醒"这种中间态。零目标的发布立即完成（`publish_serial` 也要
短路）。所有"没收到"都必须可数：策略 `skip` 落 `skipped()`，快照后退订落 `retired()`，类型
不相交的根本进不了目标集。

六种终态：

| 终态 | 含义 | 计在 |
|---|---|---|
| delivered | 回调在撤销被接受之前完整执行（SV：export 返回） | `Topic::delivered`、`Subscriber::received` |
| retired | 没进回调、无人过错：快照后、回调前被退订 | `Publication::retired()`、`Topic::retired`、`Subscriber::retired` |
| failed | 投递没干净完成：回调抛异常、帧物化失败、被取消、单元级失败 | `Topic::failed`、`Subscriber::failed`、`failures()` |
| revoked | 目标还没结束时撤销被接受：它没进回调，或者当时正 active，之后无论回调做了什么，都结算成 revoked | `Publication::revoked()`、`Topic::revoked`、`Subscriber::revoked` |
| deferred | 返回时还没启动（仅 `now` 的 defer 段）；之后落入上面四者之一 | `Publication::deferred()`（一个标记） |
| skipped | 没进回调、无人过错：被策略从帧级目标集里拿掉（仅 `now` + `skip`） | `Publication::skipped()`、`Topic::skipped`、`Subscriber::skipped` |

记账不变量（topic 与订阅者两级都是 `dropped = retired + skipped + failed + revoked`）：

1. 三种方式都无例外：`done()` 当且仅当 `finished() == subscriber_count()`；
2. `subscriber_count() + skipped()` = 本帧的目标订阅者数（名字 ∩ 类型，快照时固定）；
3. `finished()` 只算 delivered + retired + failed + revoked，故 `finished() ≤ subscriber_count()`；
4. 订阅者级的 `received() + dropped()` 统计每一帧名字 ∩ 类型匹配上它的帧——注意帧级与订阅
   者级的分母差一步 `skip`：`dropped()` 算上被策略跳过的帧，`subscriber_count()` 不算。

每个结算状态只在一个地方产生：`Broker::settle_target(pub, idx, end)`，它读的是该目标的 slot。
这让同一个目标不可能被结算两次，也让上面几条计数在四种调度方式下都成立。没有 slot 的两个状
态——`skipped`（策略）与 `deferred`（延迟标记）——由 `dispatch_now` 在分组时就计上，因为它们
根本不在帧的 slot 列表里。

### 通配符只属于订阅模式

发布、`topic_declare`、`topic_set_retained` 只收具体名字；`>` 必须独占模式的末段，`*` 必须
独占某一段；两侧都拒绝空段与空字符串（`TopicPatternError`）。校验在**建任何状态之前**跑。

发布侧为什么必须拒绝：路由是字符串比对，允许 `publish_serial("uart.*")` 就会在 `topics` 表
里立起一个叫 `uart.*` 的幻影 topic——自带 `seq`、绑定与 retained 槽——而且真的会扇出给
`uart.*`、`uart.>`、`>` 三类订阅者。看着像向子树广播，实际只是名字碰巧相同，`uart0.*` 的订阅者
收不到它。更糟的是 `check_bind_compat` 会跳过通配符订阅者，连标签写错都不会露头。订阅侧为
什么必须校验：`match` 遇到 `>` 就放行剩余模式，于是 `a.>.b` 静默退化成 `a.>`；`a.rx*` 只
能匹配字面量 `a.rx*`。两种都是"注册成功、永远收不到"，一声不响。

只读查询（`topic_retained`）不校验：非法名字读作"从未绑定"。`now_preflight` 里名字校验排在
策略判定之前——同一个非法名字不该因为 `NowPolicy` 不同而换一种报错。

### `topic_name` 与 `topic_seq` 是两条正交轴，发布方看不到自己的 seq

`Meta::topic_name` 回答"哪条信道"（一个 topic 的所有帧都共享它，所以单靠它标不出一帧）；
`Meta::topic_seq` 回答"这条信道上的第几帧"（按 topic 从 1 编，所以 `a.1` 与 `b.1` 并存）。
两者合起来，在 broker 存活期内能唯一标识一帧。缺哪个都不行：

- 只留一个全局序号，同一 topic 相邻帧之间的间隔就没了意义，而所有计数器都是按 topic 的，
  `topic_seq` 存在的意义正是能和它们对上（跳号 = 丢帧；`serial` 链上必须严格递增）；
- 光有名字分不清帧——retained 补发帧与实时帧无从辨别（迟到的订阅者先看到*旧的*
  `topic_seq`，随后实时帧接着往前走：这一跳就是"补发的历史"的信号）；
- 名字也去不得：一个通配符注册能匹配多个具体名字，回调必须知道具体来源；`topics` 表还拿它
  做键。帧永远携带具体名字，模式从不进入 `Meta`。

`topic_seq` 原样跨过 DPI（`longint topic_seq`），C++ 日志与 SV `$display` 按
`(topic_name, topic_seq)` 对齐。它永远当不了请求-应答的关联号，因为发布方看不到自己帧的
`topic_seq`（见下面的关联号决策）。字段名带着作用域前缀，正是因为裸 `seq` 曾被误当成全局
序号。

### `publish_now` 有重入上限

回调跑在发布者的栈上，所以订阅者再 `publish_now` 是递归，不是挂起；两个互相发布的订阅者
会一声不响地爆栈。`dispatch_now` 带一个文件作用域的深度计数（`kMaxNowDepth = 8`），把环变
成 `PublishError`。这个上限是诊断的天花板，不是策略：合法嵌套（请求帧 → 响应者 handler →
回执帧）到 2–3 层。同步段里单个回调失败不终止该帧——记入 `failures()` 与 `first_error`，循
环继续，首个异常等所有目标处理完才抛回调用方。SV 侧 `shuttle_c_publish_now_` 把异常转成返
回码加 `shuttle_c_last_error_()`。

### 回执走 `publish_now`；blocking 入口永远不是回执的目标

回执用 `detail::pub_now` 加 `NowPolicy::skip` 发布（SV `shuttle_publisher::reply` 同理），
绝不走 `publish_serial`：配上 `nb(handler)` 响应者与 `send_now()`，整个往返都在请求方栈上
——`send_now()` 返回时回执已经躺在 `Call` 里（`call.queued() == 1`），零往返时延，不消耗仿
真时间。

`skip` 就是响应通道契约的全部，而且它是投递策略，不是注册规则：响应 topic 对 broker 来说
只是普通 topic。blocking 入口照样可以注册在它上面（覆盖它的通配符模式也一样），但它永远不
会成为回执的目标——帧把它算进 `skipped()` 与 `dropped()` 的 skipped 分量，回调不触发，也不
碰该 topic 的串行链，所以再慢的 blocking 旁观者也拖不动请求方、响应者或别的旁观者。回执只
是请求-应答握手的一半；排在 blocking 旁观者链后面的拷贝只是名义上的回执，所以这里用 `skip`
而不是 `defer`。

想观察回执流，用 `nb()` 注册：回执帧会投递给每个匹配的非阻塞订阅者——包括请求方自己的
`Call` 表——靠 `Meta::corr_id` 区分：非零表示一条关联回执（从请求回显而来），`0` 表示手工发
布的帧。名字本身仍然是公开的（`resp_topic()`、跨语言硬编码字符串都合法），手工往回执 topic
发布也合法；手工发布的帧按发布者自己的策略正常落到那里的 blocking 入口上。

### 应答方的答案就是返回值

`serve` 自己持有订阅，所以注册形态由 handler 返回什么决定，而不是反过来：两侧的答案都是 handler
的返回值。C++ 写成 `TResp fn(req, meta)`，交给类型去区分。SV 的入口不能重载，形态由两个 interface
class 承载：`shuttle_responder` 是带 `output TResp resp` 的 `task`（SV 里表达“这个函数有返回值”
的方式，也是唯一能先挂起再应答的形态），`shuttle_responder_nb` 是普通的
`function TResp respond_nb`，在请求方的栈上应答。`shuttle_serve::blocking` / `::with_cleanup` /
`::nonblocking` 选定 adapter，所以一次注册仍然只是一个入口：`::with_cleanup` 是 blocking 形态加
上清理钩子，不是第三种应答形态。

### 关联号住在帧头，不住在载荷里

`Meta::corr_id` 是请求-应答的关联号：请求方分配，响应方回显，用来把回执路由回它的 `Call`。
它是 `Meta` 里唯一业务可写的字段（其余由 broker 填）；`0` 表示"非关联交换"。公开的发布三件
套不暴露它——`Publisher::publish_*` 永远发 `corr_id = 0`；只有 `Requester::send_*`、`serve`
与 SV `shuttle_publisher::reply` 会写它（经内部 `detail::pub_*` 的尾参数）。

为什么不放进载荷——三条理由缺一不可：

- 发布方看不到自己的 `topic_seq`，所以从 seq 派生的 id 没法在发布前写进载荷；
- 顺序上要求 id 在发布*之前*就入表：`send_now` 加 nonblocking 入口意味着响应者在发布者栈
  上同步回执——晚一步，回执就成了陈帧（`stale_responses()` 上涨）；
- `topic_seq` 是按 topic 的账（`a.req` 与 `b.req` 都从 1 开始，而 `serve` 支持通配请求
  topic），把它暴露出去会让 id 撞号，把一个诊断字段变成 ABI 契约。

计数器是进程级的普通 `static`（单活跃进程模型下成立），所以两个共用同一响应 topic 的
`Requester` 实例不会撞号。回执表存 `weak_ptr`；`Call` 持唯一强引用，丢掉句柄（或
`cancel()`）就释放槽位，迟到的回执落进 `stale_responses()`——可数，永不静默错投。没有这个
id，乱序回执就会错配（两个在途请求、FIFO 顺序、答案互换而数值恰好又相同时根本查不出来）；
三目标请求也回答不了"还剩几帧回执"；超时请求的迟到回执会污染下一个请求；SV 响应方还没有
整数可回显。

`wait_all()` 的期望回执数是一条约定，不是知识：框架默认"请求帧的每个目标恰好回一帧"
（`publication().subscriber_count()`）；有不该应答的旁观订阅者时用 `wait_for(n)` / `recv`。
请求 topic 与回执 topic 必须不同——响应者在请求回调里发布回执，共用 topic 会让回执排到发布
它的那个回调后面；构造时抛 `std::invalid_argument`。

### SV 请求者是同一套设计，只有计数器跨了 DPI

`shuttle_requester #(TReq, TResp)` / `shuttle_call #(TResp)` 与 `Requester` / `Call` 逐项对
应：调用槽先登记、再发帧（nonblocking 响应者在发布调用内就作答），`wait_for` 用一个截止时
刻约束整段等待，`wait_all` 从请求帧的 `subscriber_count()` 取期望回执数。只有一样东西塞不
进 SV，于是变成 DPI 入口：`shuttle_c_take_corr_id_`（计数器是进程级 C++ 状态，另起一个计数器
会让同一响应 topic 上的 SV 调用与 C++ 调用拿到同一个 id）。

不同的地方是语言，不是设计：SV 没有异常，所以构造失败留在 `valid()` 为假加 `last_error()`，
`send_*` 返回空调用而不抛，`recv` / `wait_*` 对超时与取消都用 `ok == 0` 作答（那边没有
`TimeoutError` / `CancelledError`）。分发需要一个能持句柄的订阅回调，而队列属于参数化类，所
以 `shuttle_reply_target_` 是个非参数化的基类，请求者覆写它的 `accept_response_`。请求直接走发
布的 DPI 入口，不经 `shuttle_publisher`——公开三件套故意没有 `corr_id` 参数，
`shuttle_publisher::reply` 绕开它也是这个道理。取消是显式的（`cancel()`，或把帧与调用一起收掉
的 `revoke()`）：SV 没有 `weak_ptr`，调用方丢掉的槽不可见，`prune_()` 只能清掉已取消的调用，
它们的回执计进 `stale_responses()`。

### Mailbox = 订阅者 + 队列，不是第二种投递机制

`Mailbox<T>` 把两样现成的东西拼在一起：经普通 `detail::sub_typed` / `sub_raw` 注册得到的订
阅者身份（入口**固定为 nonblocking**），外加自己的 `std::deque` 与 `weave::Event`。broker 不
加状态、不加导出符号——所以它能做成纯头文件。入口必须 nonblocking，因为邮箱回调只做一次拷
贝入队，而它跑在 `publish_now` 的同步段（发布者栈）里；blocking 的邮箱回调会把发布者锁死。
有用的推论：`publish_now` 能同步把邮箱填满，所以对一个纯 nonblocking 对端的请求是零往返时
延完成的。

有界邮箱必须在构造时选好 `drop_oldest` / `drop_newest` / `reject`；`OverflowPolicy::block`
在构造时就被拒绝，因为阻塞投递者等于锁死发布者。`overflowed()`（"已入队、随后被丢"）与
`Subscription::dropped()`（"从未投递到该订阅者"）是两本账；`reject` 复用常规的 `Failure`
通道，不另发明记账。close 幂等（退订 + 唤醒等待者），而且 close 之后队列仍可读出。SV 邮箱
（`shuttle_pkg::shuttle_mailbox`）是纯 SV，基于 `shuttle_subscribe_nb` 与 weave 公开的 SV
pulse（`weave_pulse`：`fire()` / `wait_pulse()` / `wait_pulse_for()`）——没有新的 DPI 入口；SV
没有异常，所以只有 `drop_oldest` / `drop_newest`，而所有界都是飞秒（见
[backends.md](backends.md) 的 *SV waits and SV time* 一节）。一次收信交出一个
`shuttle_mailbox_item`（编码后的载荷字节 + `shuttle_meta`），它对应 `MailboxItem<T>`；SV 的类型化
对等物是 `shuttle_ref_mailbox #(T)`，收信交出一个 `shuttle_ref_mailbox_item #(T)`——解析后的
句柄，外加同一份元数据。

邮箱是时序原语，不是 RPC 原语：无关联号的单响应者交换可以在它上面搭（示例正是这么做的），
但 `Requester` 是它的*兄弟*，不是它的用户——requester 直接复用同样的订阅原语，并不 include
`mailbox.hpp`。

### 跨语言帧的载荷走反向拉取

C++→SV 投递不把载荷当 DPI 实参传：C++ 侧把编码后的帧停在进程级 `FrameContext` 里（一个
RAII 保存/恢复栈，能安全嵌套），SV export 函数体再用 `shuttle_c_frame_len_()` 加
`shuttle_c_frame_payload_(b)` 反向拉取——数组归 SV 所有，所以每帧一次 DPI 调用、C++ 侧一次
`memcpy`。起因是 VCS 2018.09 的 `svdpi.h` 没有 `svCreateArray`，C++ 构造不了 open array，
再加上调用方栈上那些实参的生命期问题。安全前提是单活跃进程契约：export 执行期间没有别的进
程能覆盖停放中的帧。完整协议——import/export 表、字节布局、作用域规则——是
[backends.md](backends.md) 的主题；这里只记一条决策：桥依赖端口契约，端口契约永远不依赖桥。

### 延迟触发只传边沿名，永不传事件 id

`SHUTTLE_TRIG_EDGE` 的 `trig_name` 是 weave 边沿的**名字**；C++ 侧用 `weave::sv::Edge(name)`
在 weave 自己的名字表里 find-or-insert，两侧因此共享同一个 id。shuttle 不持有事件对象，也没
有按 id 恢复的入口——早年的 `shuttle_event` + `shuttle_c_event_*` + `SHUTTLE_TRIG_EDGE` 那
套影子事件系统已经删掉，不许复活：id 一旦跨 DPI，就得有人持有"id → 事件"的映射表，早失败
和所有权单一这两样也跟着丢掉。等待走 `Edge::wait()` / `Pulse::wait()`，不碰 weave 的私有导出
（`weave_sv_wait_` 及其同族），SV 侧对应的是 `weave_edge` / `weave_pulse`，为的是继承
weave 的挂起记账（取消注入、等待图、"挂起时没有当前任务"——最后
这条正是上面自等待诊断成立的前提）。边沿语义就是边沿，不是闩锁：`fire()` 早于等待登记就丢
了（要闩锁用 `after(weave::Event&)`）。VCS 2018.09 保留 `edge`，所以 SV 侧字段名是
`edge_name_`。

SV 侧这条边沿做成类，理由只有一条：`@(posedge vif_.clk)` 是过程代码，而 `always` 只在
module/interface 作用域存在，包或 agent 都持有不了。类承载的只有这条表达式，所以宏写两个类。
生成的触发器直接继承 `shuttle_trigger`，除次数与注册之外不加任何机制，用
`repeat (count_) @(posedge vif_.clk)` 重载 `wait_ready()`。边沿这一族没有共享基类：基类只能替
宏省下两行，代价是多一个没人会写的公开类型。生成的接口包装对象（`uart_pos_watch`）只持一次
`virtual uart_if`，它的 `after(n)` 返回一个这样的触发器——次数既不是类的参数也不是
`shuttle_trigger` 的成员，一个包装对象服务所有次数，两次调用就是两个触发器，各有自己的粘滞
标志和 `fire()`。极性落在宏名上
（`shuttle_edge_watch_class` / `shuttle_posedge_watch_class` / `shuttle_negedge_watch_class`，
它们把包装对象和嵌套的触发器类写在包或文件作用域）。把次数做成类的参数（在重载里写 `repeat (n)
@(...)`），类的数量就会随不同次数的数量增长，什么也换不来。

包级函数替代不了它：SV 对接口成员没有结构化多态，`vif_.<signal>` 总得在某个地方静态写出来，而
同时知道接口类型和信号的那个作用域，只能是用户自己的类（或写出这个类的宏）。

代价是那条路径的撤销边界：帧当刻结算、永不投递，但停住的等待要等边沿到来才结束（原生 `@` 是
weave 看不见的等待）。`after_edge(weave_edge)` 是同一条信号在 C++ 侧的写法，它保留
`Edge::wait()`，所以撤销能就地取消它——这正是内置边沿种类留在 C++ 路径、两种形式不合并成一种
的原因。

### SV 侧条件按需求值，不预先待命

有些条件在 C++ 侧没有对偶物：一次握手、一台状态机、`posedge` 还带一个门控信号。常见的几种编码
方式都因同一个理由不成立。用 `always` 驱动的产生者会从一开始就跑，无论有没有人在等，每个
边沿都付一次 DPI 过界费；等 `n` 个边沿就是 `n` 次过界，还要让多帧争同一条边沿。传一个通用的
CV 函数指针，则会把这份代价摊到每一次 `after_edge` 发布上。而让 C++ 触发 lambda 阻塞在导出的
SV task 里——正是内置种类刻意避开的形式——只有把“等待”改成按需进入才有意义。接口信号的边沿
是这类条件中最常见的一种，`*_watch_class` 宏就是它的内置形式（上一章）：包装对象的
`after(n)` 返回的触发器里 `wait_edge()` 只写一条静态的 `vif_.<signal>`，没有产生者。

所以条件就是 SV 里的对象（`SHUTTLE_TRIG_SV`），等待**按需进入，而且进在该帧自己的投递进程**里：
`build_trigger` 生成调用 `shuttle_sv_trigger_wait_(id)` 的 lambda，export 在那个进程里跑
`shuttle_trigger::wait_release()`。这么做成立，是因为 weave 本来就给每个 weave task 一个自己的
SV 进程（`weave_sv_spawn_` fork 进 `weave_task_main_`；每次挂起都走 `weave_sv_wait_`），所以一次
C++→SV 的 export task 只停放这个投递单元，兄弟目标照跑。代价是每个在等的帧一次过界，没人在等时
不付任何东西。

组合方式是把用户的 `wait_ready()` 与释放闩锁 `fork` 在一起，由该次调用的一个私有子进程用
`disable fork` 杀掉输的那支。按块名杀不行：命名块是该方法所有并发激活共享的那一条语句，一帧的
杀会连同一对象上其他每一帧的两支一起结束，把它们提前放行。自己再 fork 一层，杀的作用域才是
局部的，也不会误伤该进程的其它子进程（定时服务就从第一个挂 `deadline` 的进程里起）。

`fire()` 与 `Publication::revoke()` 严格分开。`fire()` 的含义是*条件成立*：帧正常投递，之后用
同一对象发布的帧直接跳过等待（粘滞），与撤销无关。撤销的含义是*不投递、直接结算*：它立刻结算
目标，并且不动共享该触发器的兄弟帧。一个动词兼不了两件事——合并要么把被撤销的帧投出去，要么
默默取消被取消帧的每个兄弟。

换来的是：没有预先起好的进程；不会漏掉一个“已经发生”的边沿（条件在帧到达时才求值，所以这里
的模型不是不闩锁的边沿）；句柄可共享；每帧各自等一次。付出的是：重载里的原生 `@` 是 weave 看
不见的等待，撤销仍然立刻结算目标、该帧仍然永不投递（等待返回后 `dispatch` 会复查终态），但那个
投递单元的 SV 进程会一直停到条件成立或 `fire()` 为止。这正是 SV 面裸 `#delay` 已经有的撤销边界，
也是内置种类保留 weave 可见等待（`weave::sleep`、`pub_wait`、`Edge::wait()`）而不迁到这条路径上
的原因。

### 手动放行是竞争里的一个操作数，不是一次取消

同一个问题在 C++ 侧的答案——“不管条件成不成立，现在就让这些帧启动”——是 `Gate`：一个
`weave::Event` 闩锁加 `after_any({cond, after(latch)})`，`fire()` 就是 set 闩锁。于是粘滞、广播、
幂等都是闩锁自身的性质，而不是代码重新声明的一串规则；投递单元仍然挂在 `Event` 上（一次撤销
一跳就被打断，什么都不吞），整个东西二十行头文件，不持有 broker 状态、不改 backend、不加 DPI。

另外两条路各有各的不成立之处。把 `fire()` 做进 `Trigger`，等于让每个条件背后都多一层构造期的
竞争链，这会改变 `after(d)` 的行为（从每个等待单元一个 sleep 变成共用一个 sleep），还得把
`after(Pulse&)` / `after(sv::Edge&)` 改成闩锁——那会破坏它们“等待注册之前发生的边沿会丢失”的
契约。让 `fire()` 去 cancel 那个条件 task 则不只是代价问题：取消在投递单元内部是*撤销*
的信号，所以 `wait()` 必须吞掉“fire”或“本帧被撤销”两者之一，而它们是同一个
`weave::CancelledError`，公开 API 无法区分。weave 的规矩是取消不得被吞（吞掉的 task 会以 DONE
终结，破坏 `TaskGroup` / `wait_for` 的判定），而且 `Task::await()` 只拿*等待者*自己的 abort
腿挂子任务的完成事件，所以取消一个包装 task 不会连带取消 `after_all` / `after_any` 操作数里的
那些 racer。

代价要写出来而不是藏起来：条件的寿命是 `Gate` 的寿命，不是帧的寿命，所以把这个 gate 上的帧全部
撤销，也不会收回一个永不满再的条件。这本来就是单个 `after(10_ms)` 帧被撤销后它的 sleep 的寿命，
只不过现在由持有这个 gate 的每个发布者共享。

### 继承逐层委托，不在叶子上摊平

`SHUTTLE_REFLECT_DERIVED(Derived, Base, 自有字段...)` 注册 `Derived` 时，把基类子对象整个交给
`Codec<Base>` 编解码，不重复写继承来的字段名；SV 的对偶写法是在派生类的三件套块里写
`` `shuttle_base(Base) ``。两种写法与"在叶子上摊平全部字段"产生同样的字节：先编基类，再编自
有字段——C++ 的基类子对象排在派生成员之前，而 codec 按声明顺序输出字段。该写委托形式：深度
为 *n* 时，摊平写法把继承名重复 *n* 次，而在第 *k* 层新增一个基类字段要改动它的全部后代。委
托下每层只写一次直接基类，链式组合，基类改动只落在基类自己的注册处。两种写法能互换，正因为
字节布局相同：摊平注册的叶子与委托注册的叶子互相解码，已有帧不用迁移。

约束是机制逼出来的，不是偏好：每层恰好一个公有基类（编码侧把 `Derived` 当 `Base` 传，解码侧
经 `static_cast<Base&>` 赋值）；派生注册出现时 `Codec<Base>` 必须已经注册；只做透传、不带自
有字段的中间层要手写 `Codec` 特化，因为字段宏展开不成空。SV 侧 `` `shuttle_base `` 的解包腿
先把派生句柄拷进基类型的局部变量：VCS 2018.09 拒绝把派生句柄接到 `ref` 形参
（`Error-[IRPC]`），而这个拷贝是安全的——生成的入口在进 `_codec_` 之前已经把句柄所指的对象
构造好了。

### 对象引用以内部 id 过界

用户指南已经讲过动机：带队列、嵌套句柄或接口的类当不了值载荷，放宽 codec 子集也行不通——
句柄会破坏值语义，`chandle` 根本进不了 `{>>{...}}`。获准的绕法是 `sv/shuttle_ref.svh`：对象
留在 SV 侧的表里，帧携带 4 字节引用，类型标签是 `$typename(T)`。broker 对此一无所知——串
行、并发、now、触发器、retained 重放、跨语言路由都照常作用在这条引用帧上，只负责转发的 C++
对端看到的就是一个普通的大端 u32。SV 侧用
`shuttle_u32`（`pack_obj` / `unpack_into`）编这个 u32，走的是与反射过的 `logic [31:0]` 字段
同一条编解码通路——字节布局只有一份，没有第二份。

对外接口刻意照值通路已有的形式来，所以用户代码里永远看不到 id：

| 引用通路 | 对应的值通路 |
|---|---|
| `shuttle_ref_publisher #(T)::publish_now/serial/concurrent(obj, trig)` | `shuttle_publisher #(T)::publish_*` |
| `set_retained(bit)` | 同上 |
| `shuttle_ref_mailbox #(T)::new(topic[, capacity, overflow])`、`try_recv`/`recv`/`size`/`close` | `shuttle_mailbox` |
| `shuttle_ref_mailbox_item #(T)`（`value` 是句柄，另有 `meta`） | `shuttle_mailbox_item` / `MailboxItem<T>` |
| `shuttle_ref_subscription #(T)::blocking/with_cleanup/nonblocking(topic, sink)` | `shuttle_subscribe` / `shuttle_subscribe_with_cleanup` / `shuttle_subscribe_nb` |
| `shuttle_ref_sink #(T)::invoke_ref(value, meta)`（task） | `shuttle_sink::invoke`（替你解包） |
| `shuttle_ref_sink_nb #(T)::invoke_ref_nb(value, meta)`（function） | `shuttle_sink_nb::invoke_nb` |
| `shuttle_ref_cleanup_sink #(T)::cleanup_ref(value, meta)`（function） | `shuttle_cleanup_sink::cleanup` |
| 非参数化 sink 里的 `shuttle_ref_msg #(T)::unpack(payload)` | `T::unpack(payload)` |
| `typedef shuttle_ref_codec #(T) MyLink;` 配 `` `shuttle_field(obj, MyLink) `` | 声明字段的 codec（嵌套、向量、枚举同理） |

入口种类决定 sink 种类，与值通路一致：`::blocking` 收 `shuttle_ref_sink #(T)`，它的
`invoke_ref` 是 task，可以消耗仿真时间（跑在该主题的后台投递任务里，也就是串行链上）；
`::nonblocking` 收 `shuttle_ref_sink_nb #(T)`，它的 `invoke_ref_nb` 是 function，不得挂起
（就地调用，`publish_now` 也会调到）。两个方法名不同，所以一个类可以两个都实现，各持一个入
口。解析句柄本身从不耗时。

`::with_cleanup` 是引用通路上的 `shuttle_subscribe_with_cleanup`：同一个阻塞入口，另带注册时
声明的那只钩子。它收 `shuttle_ref_cleanup_sink #(T)`——即额外声明了 `cleanup_ref` 的
`shuttle_ref_sink #(T)`——所以接收方和钩子是同一个对象，钩子拿到的是解析后的句柄，与
`invoke_ref` 当初拿到的是同一个。和值通路一样：每个 target 都可撤销，钩子只决定被撤销帧的
清理在哪里跑；没有非阻塞版本。

`_ref` 这个后缀不是装饰：直接叫 `invoke` / `invoke_nb` / `cleanup` 的话，任何同时消费值帧与
引用帧的类都会和 `shuttle_sink` / `shuttle_sink_nb` / `shuttle_cleanup_sink` 撞名，而 SV
没有重载能按参数类型区分。

SV 没有重载，一个类不能同时 implements `shuttle_ref_sink #(A)` 与 `shuttle_ref_sink #(B)`：
两者都声明 `invoke_ref`，编译器把第二个当重复声明拒掉（两个 `shuttle_ref_sink_nb` 同理，都声
明 `invoke_ref_nb`）。要收多种引用类型的接收方，改成实现一次非参数化的
`shuttle_sink_nb::invoke_nb(payload, meta)`（阻塞形式是 `shuttle_sink::invoke`），每个分支用
`shuttle_ref_msg #(T)::unpack(payload)` 解一行，由 `meta.type_tag` 选分支——和值通路上靠它
选消息类型是同一个动作。有继承关系时保留类型化写法：只 implements 一个
`shuttle_ref_sink #(Base)`（或它的 `_nb` 版本），在 `invoke_ref` 里 `$cast` 下转（此时编码里
的 tag 是基类名，按派生类名过滤的订阅者匹配不到）。队列式的接收方什么适配类都不用：每个类
型一个 `shuttle_ref_mailbox #(T)`，由一个服务循环统一取。

`shuttle_requester`、`shuttle_serve`、`shuttle_mailbox` 都没有引用版本，也不需要：请求/响应
本身就承载任何反射过的消息，消息可以在数据旁边捎上一个对象。机制就是 codec——用
`shuttle_ref_codec` 声明那个字段（要过一层 typedef，因为 `` `shuttle_field `` 收的是 codec
名字），请求帧、回复帧、retained 帧或 mailbox 条目里放的就是引用而不是副本：

```systemverilog
typedef shuttle_ref_codec #(FObj) FObj_link;
class AskObj;
  FObj         obj;          // 编码里 4 字节
  logic [31:0] mode;
  `shuttle_reflect_begin(AskObj)
    `shuttle_field(obj, FObj_link)
    `shuttle_field(mode, shuttle_u32)
  `shuttle_reflect_end
endclass
shuttle_requester #(AskObj, RspVal) rq = new ("svc.ask", "svc.rsp");  // 原样使用
```

两种形态共用同一张表、同一套编码，所以对象可以从引用帧进来、经值帧出去，到了对端还是同一个
句柄。

引用是表的索引，不是真引用，由此有四条约束：

- `T` 在两侧必须是同一个类类型（声明在 package 里，或放进两侧共同 include 的文件）：表与标
  签按 `#(T)` 特化隔离，也没有运行时注册这一步。标签既然是 `$typename(T)`，package 作用域的
  类发出的帧就带 `pkg::T`——C++ 对端用这个拼写反射一个只含 `std::uint32_t` 的结构体即可。
- id 单调分配、永不复用，所以过期引用会在投递处直接记一行 error，绝不默不作声地指到更新的对象上；
  mailbox 把这类帧挡在队列外，计入 `unresolved()`。
- 表持强引用，所以发布方要等携带该引用的在途帧与 retained 帧都消费完，才能 `free(obj)` 或
  `clear()`。retained 帧在重放时才重新查表——这既让发布后的字段改动对迟到的订阅者可见，也
  让过早的 `free` 变成一条看得见的错误，而不是读悬空。
- 同一对象重复发布只占一个引用，所以高频发布方不会逐帧把表撑大；表只随不同对象增长，`free`
  是它唯一的收缩途径。

机制是纯 SV——没有 DPI 入口，没有 broker 状态——因为只有持有方去解析，另一侧把引用当数据。
它不是第二条消息通路：帧照旧走 broker，带 broker 的计数、顺序与完成语义，引用只决定载荷里那
个数字是什么意思。整张对象图这样搬运，是用户自己把几样东西拼起来用，与 `Mailbox` / `Requester`
同一个思路。

### `Meta` 的字符串是视图，`pubs` 只登记外部发布

`Meta::topic_name` / `Meta::type_tag` 是指向 broker 已有存储的 `std::string_view`（`topics`
的键与 `Binding::tag`），而那块存储永不迁移，所以建帧没有额外分配，拷贝 `Meta` 只是两对
（指针、长度）。它们都不以 NUL 结尾：DPI export 表要 `const char*`，所以
`src/backend/svdpi/bridge.cpp` 只在 SV 投递路径上物化 `std::string`，纯 C++ 用法不受影响。
用户写 `meta.topic_name == "dev.tx"`，也可以
`std::string s{meta.topic_name}`——拷贝初始化的 `std::string s = meta.topic_name;` 编不过
（`string_view` → `string` 的构造函数是 explicit）。代价在 ABI 上：`Meta` 不能再被用户代码用
字符串聚合初始化，旧二进制必须按新的 `libshuttle.so` 重编。

`pubs` 表只登记*外部*（SV）发布，因为 SV 句柄手里只有一个 `pub_id`，必须解析回 `PubState`；
C++ 的 `Publication` 自己持有状态，每帧都插进去只会让 `pubs` 无限增长。它单调增长
（`pub_id` 不复用）；长时间运行的 SV 侧高频回归仍需要一个周期性清理策略。

### 句柄生命期

`Publication` 是 `shared_ptr<Impl>` 的可拷贝句柄。`Subscription` 也是 `shared_ptr<Impl>`，
由*最后一次*析构退订（`Impl::~Impl` → `Broker::remove_sub`），`unsubscribe()` 幂等。SV 的
`shuttle_subscription` 是一对 id 加一个 `active_` 标志，析构时不退订（SV 没有确定性析构）；
SV 的 `shuttle_publication` 通过 `pub_id` 镜像 `Publication` 的方法。"退订立即生效"是双向
的：之后的帧不再选中该订阅者，已快照的帧把它跳过并记为 retired。

## 诊断：每个模块一个 simlog logger

broker 写出的每一行诊断都走 simlog：不用 `printf`、不用 `std::cout`，也不自己搭 sink。这行要带仿真
时间戳，才能与 trace 其余部分（例如 `weave.task` 的行）对得上先后；svdpi 下还有一个更硬的理由——
DPI 库自己的 `printf` 根本到不了 `simv -l`——那是宿主进程的属性，记在 [backends.md](backends.md)
里。

模块划分采用 weave 的做法（那边的 `src/core/trace.hpp`）：每个模块一个函数内静态 logger，名字全部
处于 `shuttle.` 前缀下，于是 `SIMLOG_LEVEL` 既可整体点名整棵树，也可收窄到单个模块。八个访问器只在
`include/shuttle/detail/trace.hpp` 里声明——它随包安装，因为 `Mailbox` / `Requester` 整个住在已安装
的头文件里，而核心不该另存一份名字树；`detail/` 不算 API。SV 包的访问器在 `sv/shuttle_trace.svh`，
覆盖 SV 里存在的模块——`trace_pub_()`、`trace_sub_()`、`trace_trigger_()`、`trace_mailbox_()`、
`trace_requester_()`；`shuttle.broker`、`shuttle.dispatch`、`shuttle.svdpi` 只在 C++ 侧，没有任何
名字定义两遍。

| logger | 覆盖范围 |
| --- | --- |
| `shuttle.broker` | 类型绑定、单目标投递、retained 重放 |
| `shuttle.sub` | 两侧的订阅生命周期：注册、退订、退订之后才到的投递 |
| `shuttle.dispatch` | 发布调度：投递单元、链尾交接、完成、记录的失败、带超时的等待 |
| `shuttle.pub` | 发布入口与 `Publication::wait`；SV 的那部分：接受的帧、拒绝的 `publish_now`、retained 开关 |
| `shuttle.trigger` | `after_any` 的赛跑；SV 的那部分：给一条永不触发的边沿建出的触发器 |
| `shuttle.svdpi` | 外部门面（`ext_*` / `pub_*`），即同一批操作的 SV 侧 |
| `shuttle.mailbox` | 队列溢出、收信超时、关闭——两侧同一个对象 |
| `shuttle.requester` | 请求发出、按回复分派、过期回复、已取消的调用、响应方注册——两侧 |

模块就是模块，与用什么语言写无关。simlog 每个名字只保留一个原生 logger，所以 `sv/shuttle_trace.svh`
里的 `new ("shuttle.pub")` 与 `src/publication.cpp` 里的 `simlog::get("shuttle.pub")` 拿到的是同一个
logger，SV 发布方的行与 C++ 入口的行按仿真顺序交错在一条流里；于是一条 `SIMLOG_LEVEL` 规则同时收窄
两侧。SV 的访问器与 C++ 一一同名对应；`shuttle.sub` 两侧都有写者：`Broker::register_sub` /
`remove_sub` 只报一次注册，并在句柄上写明哪一半（`sv sid 3` 对 `cpp sub 2`），退订后的投递由知道
终态的那一侧打印（C++ 是 `Subscriber::removed`，SV 是注册表的 `retired_` 集合）。

```bash
SIMLOG_LEVEL='shuttle*=debug'              # 生命周期与失败诊断
SIMLOG_LEVEL='shuttle.dispatch=trace'      # 单个模块全量细节，其余停在 info
SIMLOG_LEVEL='shuttle.sub=trace'           # 两侧的订阅生命周期
```

一个事件只报一次：失败由拥有那条路径的模块报，级别 `error`——失败的 `wait_done`、遭拒的
`publish_serial`、非法的 `subscribe`、投到了帧用不了的入口的订阅。它之上不再叠一行 `$error`；本来就
安静的路径才写 `debug`——reject 策略下的 `publish_now`、请求主题与回复主题同名的响应方。同一条规则
也约束两侧的分工：SV 的订阅由 `shuttle_register_` 报（`shuttle.sub`，`error`），所以
`src/backend/svdpi/facade.cpp` 里 `ext_sub` 的 catch 只把原因交给 last-error 通道，不再多写一行；
注册成功由 broker 的 `register_sub` 报（它已经把句柄写成 `sv sid N`），`unsubscribe()` 同样安静，
交给 `Broker::remove_sub`。测试通过标记不是诊断，仍用 `$display`。

级别约定与 weave 一致：`debug` 给跑挂或失败时才需要看的生命周期与诊断事件，`trace` 给热路径上的
记账（逐帧投递、链尾交接、retained 重放、回复分派），`error` 给调用方自己察觉不到的失败。`error`
及更高级别压过默认的 `info`，跑出问题的那一次不设 `SIMLOG_LEVEL` 也会把原因打出来；既然诊断不再用
`$error`，`tests/run-eda.sh` 就把日志里带 `[error]` 行的运行判为失败，让这类缺陷和仿真器自己的
错误计数一样显眼。`$fatal` 只留在运行无法继续的地方：编解码帧里的字符串长度超出缓冲区时中止解码，
而不是读越界。spdlog 先查级别再格式化，级别关掉的 C++ 行只花一次级别检查，不分配内存。simlog 不是
后端 API，后端唯一的门仍是 `src/backend/backend.hpp`。

## SV 包用尾下划线标出非公开的那一半

SV 的可见性修饰名不副实：`local` 成员在派生类里照样看得见，包内引用更是一路通行，DPI 边界则连这层
遮拦都没有——C++ 侧只按名字对符号。所以 SV 这一半照 weave 已经定下的规矩来（`weave_pkg.sv`）：凡是
不属于公开面的标识符都以一个下划线收尾——类数据成员、包级函数、任务、类、变量、typedef，以及两侧
同名的 DPI 符号。好处是机械的：读用户代码的人一眼能看出某个名字该不该碰；import/export 不需要
`c_name` 映射，因为两边的声明本来就写成同一个符号；改名时漏掉一侧会直接链接失败，而不是悄悄绑到
错的入口。不收下划线的是用户指南里出现的东西：`shuttle_meta` 的字段、`SHUTTLE_*` localparam、
接口方法名（`invoke`、`invoke_nb`、`cleanup`）、公开类的方法——包括 `shuttle_ref_msg::unpack()`。

## 公开面的分层

依赖只向下指；`shuttle.hpp` 是伞头，它规定了什么算公开：

```
shuttle/types.hpp        Capability / NowPolicy / OverflowPolicy
shuttle/exception.hpp    ShuttleError → PublishError / CapabilityError / TypeMismatchError /
                         TopicPatternError / DecodeError / MailboxClosed / MailboxOverflowError
shuttle/meta.hpp         Meta{topic_name, topic_seq, type_tag, stamp, corr_id}
shuttle/codec.hpp        Writer / Reader（大端）+ SHUTTLE_REFLECT / SHUTTLE_REFLECT_DERIVED
shuttle/trigger.hpp      Trigger + after/after_all/after_any 工厂
shuttle/gate.hpp         Gate —— 与 Trigger 竞争的手动放行（header-only）
shuttle/publication.hpp  Publication（shared Impl 之上的句柄）
shuttle/subscription.hpp subscribe<T> / subscribe_bytes / Subscription（拉入 detail/abi.hpp）
shuttle/publisher.hpp    Publisher<T>（此处可见 pub_* ABI；拉入 detail/abi.hpp）
shuttle/mailbox.hpp      Mailbox<T> —— 纯头文件，broker 零状态
shuttle/requester.hpp    Requester / Call / serve —— 纯头文件，broker 零状态
shuttle/broker.hpp       只读 introspection（shuttle::broker::topic_info …）
shuttle.hpp              伞头
```

安装出来的 `include/shuttle/detail/` 里带 `abi.hpp`（模板需要的稳定第二层）、`trace.hpp`
（simlog 模块 logger）与 `wait.hpp`（`detail::wait_wake`——mailbox、requester 与
`Publication::wait` 三处"等事件、可能带超时"的竞速共用它）。反射支持**不**在这里：
`SHUTTLE_REFLECT` / `SHUTTLE_REFLECT_DERIVED` 是 `codec.hpp` 里的宏。`xmake.lua` 的
头文件 glob 必须保持 `include/(shuttle/**.hpp)`：glob 收窄会把 `detail/abi.hpp` 从安装包里
悄悄漏掉，用户一 include `publisher.hpp` 就编不过。

## 范围

shuttle 负责仿真进程内的类型化发布-订阅投递调度，C++、SystemVerilog 与 DPI 跨界都算在内。
明确不提供：

- 基础模型里的 RPC 配对（mailbox/requester 一节的请求-应答糖是拼出来的，请求/回执 topic 是
  约定，不是 broker 的知识）；
- 跨机器通信、持久化与回放；
- UVM 适配层；
- 普通订阅的背压（`SubOptions::max_pending` / `OverflowPolicy` 只有 `Mailbox` 遵守）；
- shuttle 自己的时钟——仿真时间是 weave 的（`weave::now()`），刻意不设
  `shuttle::now_fs()` 这类转发包装（曾经有过，已删）。

已知限制：SV 侧的错误行不传回 C++（协议的后果；严格的错误通道要扩展 `dispatch` 的返回值）；
跨语言载荷是值语义、字段子集——编码里没有 variant、指针、引用或句柄，对象图只能以内部对象
id 过界（见上），不能当载荷；`TopicInfo::deferred`（topic 累计）与 `Publication::deferred()`
（每帧）在两个粒度上共用一个名字。

## 写给大模型的设计哲学

shuttle 假定 LLM 懂发布-订阅和 asyncio 式调度，但不懂 EDA 仿真语义；框架的职责是把仿真特
有的那部分——哪些回调可以消耗仿真时间、只有一个 CPU 时"投递顺序"到底能是什么——摆到明面
上，并且可计数。要推广的泛化原则只有三条：需求能用"入口能力 + 队列 + topic 约定"表达时，
*永远*不要引入第二种通信机制；*永远*不要让计数器里看不见的终态存在；*永远*不要为纯头文件组
件加 broker 状态。过去每一次违反，都长出一个影子系统（一张并行事件表、一种后端专属终态、一
只重复时钟），最后都得删掉。
