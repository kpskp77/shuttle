# shuttle 架构

## 一切推导所依赖的模型

**仿真进程是协程，不是操作系统进程**，这一前提来自 weave：任一时刻只有一个进程在执行 C++ 代码，它一直执行到主动让出，weave 任务只在显式的 weave 内阻塞点挂起。weave 外阻塞（普通的 SV `#delay`、`@`、阻塞的外部调用）也会让出仿真时间，但 weave 既看不到它，也无法在期间打断任务；下文的保证只建立在 weave 内模型之上。所有结论都能从这一点推出；文档没写到的边界情况，也可以照这个模型判断。

在此基础上，shuttle 只增加一条规则：**发布 = 快照 + 预约交接**。发布调用当场固定载荷和目标集合，生成一份不可变的*帧*；之后每个目标都交给注册时确定的回调入口。调用返回后，帧不再改变。剩下要回答的只有三个问题：每个目标的回调何时运行、从哪个入口运行、这次投递以什么终态收尾。仿真时间是稀缺资源，所以关键决策都围绕一个问题：哪些回调能消耗仿真时间，又能在哪些位置消耗。

后面反复用到几条推论：

- broker 状态（`topics` / `subs` / `pubs`）就是普通数据，不加锁。一段 check-modify 序列只要中间没有阻塞点，就是原子的。`shared_ptr` 的引用计数能安全跨过语言边界，也是同一原因。
- 所有后台投递都运行在 weave 任务里，broker 不创建线程。跨订阅者并行和 FIFO 顺序由 weave 调度器提供，broker 自己不实现调度。
- 状态若要跨过阻塞点，必须在到达它*之前*保持一致。从那一刻起，别的进程随时可能读到它。

## 边界与契约

```
┌───────────────────────────────────────── user code ──────────────────────────────────────────┐
│  C++: Publisher<T,C>  subscribe<T,C>  Publication  Subscription  Trigger                    │
│  SV : shuttle_publisher #(T,C)  shuttle_subscriber #(T)  sink(_nb)  handle                   │
└───────────────────────┬───────────────────────────────────────────────────┬──────────────────┘
                        │ include/shuttle/*.hpp                             │ sv/shuttle/shuttle_pkg.sv
┌───────────────────────▼──────────────────────┐         ┌──────────────────▼──────────────────┐
│  broker core (src/broker/)                   │         │  sv/shuttle/shuttle_pkg.sv                     │
│  Topic table / wildcards / type binding      │         │  registry / sub / handle            │
│  four publish schedulings / bindings         │<──DPI──>│  trigger / event / publisher        │
│  C++ API and handles: src/*.cpp              │         │  frame pull + {>>{}} packing        │
└─────────┬─────────────────────────▲──────────┘         └─────────────────────────────────────┘
          │ backend-agnostic        │ backend boundary (7-entry detail::backend facade,
          │                         │ src/backend/backend.hpp)
┌─────────▼──────────┐    ┌─────────┴──────────┐
│   backend/svdpi/   │    │  backend/systemc/  │
│ bridge + DPI face  │    │   no SV bridge:    │
│ FrameContext+scope │    │  dispatch* throws  │
└─────────┬──────────┘    └─────────┬──────────┘
          │                         │
          └─────────────┬───────────┘
                        │
                        ▼
        weave (task/event/port; both backends)  ← concurrency, single-active-process contract
```

- broker 核心既不认识 DPI，也不认识 SystemC，只经 `src/backend/backend.hpp` 里七个入口的 `detail::backend` 门面与外部交互（`available` / `dispatch` / `dispatch_nb` / `revoke` / `note_retired_delivery` / `take_retired_delivery` / `frame_revoked`）。时间**不在**门面里：`Meta::stamp` 和所有超时计算都直接读 `weave::now()`。
- `src/backend/<backend>/` 下的目录互不 include，也没有 `SHUTTLE_BACKEND_*` 宏。`xmake.lua` 的 `add_files("src/backend/<backend>/**.cpp")` 决定使用哪个后端目录。只有一处例外：svdpi 是唯一带 FFI 通道的后端，所以只有它的 `facade.cpp` 能额外看到 broker 内部（`broker/broker.hpp`、`detail/publication.hpp`）。不会出现第二个 FFI 调用方。
- C++ ↔ SV 边界本身（载荷怎么传、作用域怎么算、import/export 表、字节布局）以 [backends.md](backends.md) 为准。
- `include/shuttle/detail/interface.hpp` 存放公开模板要用的 broker 入口声明（`pub_*` / `sub_*`）以及类型操作表（`TypeOps` / `type_ops<T, C>`）。`Publisher<T, C>`、`subscribe<T, C>`、`Mailbox<T>` 和 `Requester<TReq, TResp, CReq, CResp>` 都在用户翻译单元里编译，所以这个头文件必须随包安装；用户代码只经这些公开头文件间接包含它。
- `mailbox.hpp` 和 `requester.hpp` 是纯头文件组件：没有 `.cpp`，没有导出符号，broker 里也不保存状态。状态全在头文件对象自己身上。

## 术语

下文使用帧、目标、入口、投递、投递单元、链、终态等术语，定义见[概念](concepts.md)，各条决策直接引用这些定义。只有一个实现层术语仅在本文使用：**bookkeeping** 记录终态在每帧、每订阅者、每 topic 上的计数。`unordered` 不碰链，也不承诺顺序。

## 关键设计决策

### 一次注册 = 一个订阅者 = 一个入口

注册时调用的函数决定订阅者从哪个入口进入：C++ 的 `subscribe(fn)` 和 SV 的 `shuttle_subscriber #(T)::sub` 注册 blocking 入口；`subscribe(nb(fn))` 和 `shuttle_subscriber #(T)::sub_nb` 注册 nonblocking 入口；`serve(...)` 同样分成两个，清理钩子版本在对应入口上附带钩子。原始字节注册 `shuttle_subscribe_bytes` / `_nb` / `_with_cleanup` 按同样的入口划分，没有类型过滤。公开 API 没有运行时的入口参数，也不会用 `$cast` 试探类实现了哪些 interface class，再顺手登记两个入口。

入口属于*注册*，不属于类，而且调用处要能一眼看出用的是哪个入口。若做成运行时参数，调用处就看不出入口类型，两种语言的 `subscriber_count()` / `publish_now` 也会跟着错位。同一个对象需要两种入口，就注册两次。另一个方案是按类自动登记两个入口，已经删掉，因为它把能力变成类级属性，在 C++ 模型里说不通。

可观察的结果是：`Subscriber` 只保存一个内部 `detail::Capability cap`，`deliver` 只读它。SV 桥的 `caps` 参数只接受 1 或 2，其他值一律拒绝。

### blocking / nonblocking 说的是回调，不是调用

`blocking` / `nonblocking` 描述的是*回调*能不能消耗仿真时间，与入口会不会阻塞调用方无关。`publish_now` 的同步段只调用 nonblocking 入口；默认 `defer` 策略下，同一次发布命中的 blocking 目标仍会执行，只是改从后台链执行，发生在 `publish_now` 返回之后。

`NowPolicy` 只对 blocking 目标生效：

| 策略 | 行为 | 时间后果 |
|---|---|---|
| `reject` | C++ 抛 `CapabilityError`，SV 返回 null 并设置 last_error | 该帧从未发布：`seq` 和计数器都不前进 |
| `skip` | 去掉这些目标，计入 `skipped()` | 其他目标不受影响 |
| `defer`（默认） | 把帧里的 blocking 目标交给该 topic 的串行链；nonblocking 目标当场执行完 | 这些回调在 `publish_now` 返回后执行 |

对 nonblocking 目标，`skip` 和 `defer` 没有区别：两者都在 `publish_now` 返回前完成。真正的约束来自 DPI：export *task* 不能在 import *function* 的调用链里执行（`Error-[DPI-INCDIC]`），所以 `Broker::start_now` 先按能力给目标分组，同步循环里只剩下 nonblocking。

### 链尾在发布时交接——或在触发时交接

`publish_serial` 和 `publish_now(defer)` 共用每个 topic 的一条 FIFO 链，因此有一条可验证的规律：**同一个 topic 的后台投递顺序等于入队顺序**。立即触发的帧在发布调用内入队，延迟帧在触发时刻入队。`publish_ordered` 在同一规则上给每个 `<topic, subscriber>` 一条链：订阅者之间并行，每个订阅者自己的连续帧严格按 FIFO。`publish_unordered` 不加入任何链。这些链互不混用：`serial` 帧不会进入 per-订阅者链，反过来也一样；跨发布方式之间不保证顺序，`unordered` 帧可以重叠，也可以越过前两类帧。

交接不可交换，必须发生在同一个不含阻塞点的代码段里。每帧先取走自己后面那个链尾链接，再把自己接成新的链尾：

```cpp
// 立即帧：交接发生在发布调用内
ChainLinkPtr prev = chain_join(topic, 0, mine);  // 本帧排在其后的链接
if (prev) pub->blocked_by.push_back(prev);       // 链尾为空 = 之前没有在途帧

// 延迟帧：先 wait_trigger，任务内做同一步
```

投递单元等待 `prev` 对应的任务，自己到达终态时释放 `mine`，成功失败都一样。最初的 bug 是在*完成*时才读取 `topics[topic].chain`，没有在入队时捕获。一次并发发布期间，读到的就是别的帧的链尾，本帧该做的释放永远不会发生，此后这个 topic 的每一帧都会永久阻塞。现象是仿真时间停在最后一个事件上，一句报错都没有。释放依赖投递单元自己的任务终态，不依赖函数体里的某句代码，所以失败或被取消的单元也会释放，没有任何出口能跳过它。

延迟帧不能在发布那一刻占住链尾。`after(Event)` 这类延迟没有上界；一旦占住链尾，topic 后面的帧都会被扣住，包括根本没有触发器的帧，`publish_serial(...).wait()` 因此永久死锁。最坏的情况是：触发器只能靠一个回调满足，而这个回调属于排在后面、同一 topic 的帧；这时才是真正的死锁。

串行链的代价是跨订阅者的队头阻塞：一个订阅者的回调必须完整执行完，下一个才能开始。这是明确的取舍。`publish_ordered` 保留每个订阅者内部的 FIFO，只放弃跨订阅者顺序。

### 无序发布就是不使用链

`publish_unordered` 仍取同一份快照，并为每个目标各建一个投递单元，但每个单元都独立：不加入链，也不记录 `blocked_by`。同一订阅者的两帧可以重叠，完成顺序任意；`unordered` 单元可以越过同一 topic 上的 `serial` 或 `ordered` 帧，也可能被它们越过。延迟触发器只决定该单元自己的启动时间，不占住任何链尾，也不拖住别的单元。撤销和终态记账保持不变：每个目标仍由 `TargetSlot` 和 `settle_target` 结算。

回调彼此独立、顺序没有意义时用 `unordered`，慢订阅者就不会串行拖住其他订阅者。要求每个订阅者内部 FIFO 时用 `ordered`，要求整个 topic FIFO 时用 `serial`。

链尾用 `shared_ptr` 持有 `ChainLink{task}`，因为等待方必须看到**活值**；按值拷贝会把句柄冻结在交接那一刻。`task` 是放行这条链接的投递任务，来自 `weave::create_task` 返回的句柄，只写一次。帧在建立投递单元时就知道这个任务；链里一条没有句柄的链接会被当成“没有什么可等”。旁边不再另存一个 id：这个句柄既表示放行，也是自等待判断要比的身份。终态任务上的 await 会立即返回，所以放行之后才到的等待方也不会漏掉它。`Broker::remove_sub` 会清掉该订阅者的链尾槽，退订不会让链链接在 `topics` 里越积越多。

等待任务而不是等待私有事件还有一个好处：前驱的*结局*会顺着 await 传过来。`Task::await()` 对失败的前驱重抛异常，对被取消的前驱抛 `CancelledError`，而排在它后面的这一帧仍要完成自己的投递。所以 `await_chain` 只把链接当作顺序来读：失败早已记在前驱自己的 `PubState` 上；`cancelled()` 用来区分是链接自己被取消，还是取消发生在等待方自己身上；后者照样重抛。前驱先到还是本帧先到终态，都不改变任何计数：无论前驱如何结束，本帧都照常投递，计数仍记在本帧上。

### 自等待在等待处诊断，不在入队处

在回调里向本 topic 发布，再 `wait()` 新帧，任何 FIFO 设计都会死锁：`serial` 里内层帧排在本帧后面；`ordered` 下只要目标集包含发布者自己的注册，结论相同。诊断依赖 `ChainLink::task`：`detail::check_self_blocked` 在第一个阻塞点**之前**运行，调用位置是 `Publication::wait()` / `wait(timeout)` / SV 的 `shuttle_c_wait_pub_`。只要 `blocked_by` 里有一条链链接属于当前任务，就经 `weave::fatal` 结束仿真。

为什么放在等待处：向本 topic 只发布不等待（中继、转发）是合法用法，而那时链尾确实握在发起这一帧的投递任务手里。同样的判断如果放在入队处，必然误报。为什么用致命错误而不用异常：这一帧永远产不出能交回的结果，若允许 catch，诊断就会变成静默挂死。报告走核心判定契约违例时用的同一个 `weave::fatal`，附带等待图，两个后端分别以 `$fatal` / `SC_REPORT_FATAL` 收尾。它仍然诊断不出两个*无关*任务之间的环：链所有权只能证明“在等自己”，证明不了任意等待图。

### 批量等待只认快照，调用者也不例外

`wait_topic(pattern)`、`wait_all()` 和 `revoke_topic`、`revoke_all` 使用同一份在途快照：前者等，后者撤销。调用时复制一份 `Broker::active_pubs`，之后要等的就是副本里的每一帧，快照之后才发布的帧不在其中。计数形式返回快照里的帧数；带超时的形式到期时返回 false。被撤销的帧仍会走到完成，所以等待也会结束：撤销改变的是帧的结果，不改变它最终完成这一事实。这里不汇总失败，也不提供 `result_all()`；要读失败，仍从自己保留的句柄上取 `failures()`。

快照带来一个绕不开的后果。如果在投递回调里调用 `wait_all()`，快照一定包含当前回调正在投递的帧，而这帧要等回调返回才可能完成。`wait_topic(pattern)` 只在 pattern 命中当前帧时才会遇到同样的问题；等一个无关 topic 合法，也有用。我们的取舍是把这种永远等不完的调用判为致命错误，不从集合里悄悄删掉调用者自己的帧。一个会排除调用者正在投递帧的 `all` 已经不是 all；若允许 catch，只会把诊断变成静默挂死。因此这里仍然走自等待那条 `weave::fatal`。

检查要覆盖两种落栈方式，因为帧可能经两条路径挂在调用任务上。serial/ordered/unordered 帧的投递任务保存在 `PubState::units` 里：serial 一个，ordered 和 unordered 每个目标一个。`publish_now` 的同步段没有 unit，所以用 `PubState::sync_owner` 在这段前后记录任务 id，返回前恢复。`check_batch_self_wait` 两处都查；随后 `wait_matching` 对快照里的每一帧执行 `check_self_blocked`，排在调用者持有的链后面的帧也覆盖到了。`sync_owner == 0` 对应没有任务上下文的 SV 零延时回调；普通 `initial` 块不在同步段里，不会命中。

这里刻意不用全局投递栈。回调可以停在 weave 内阻塞点上；所有任务共用一份栈时，一帧会被算到已经不再投递它的任务头上，两个无关任务互相等对方的帧就会误报。按帧记录也更省：`deliver` 热路径不用多调一次 `current_task()`，只有批量等待本身查一次。诊断边界和上面的自等待一致：无关任务之间的环仍然看不出来。

### 静止等待反复取快照，而不是取一张更大的快照

`quiesce_topic(pattern)` 和 `quiesce_all()` 等到在途集合为空。只取一次快照不够：调用者停住期间发布的帧不在那张快照里，等完手头这张就返回时，后来的帧仍在执行。所以每一轮都重新取快照并等完，下一轮再检查等待期间新增的帧，直到某一轮看到匹配集合为空才返回。在协作模型里，从观察到空集合到返回之间没有阻塞点，别的任务插不进来发布，因此不需要 active-set 变化事件，也不需要全局代数计数器。

静止等待不返回帧数：等待期间系统发了多少帧，它就见到多少帧。无超时形式不返回值；带超时形式在截止前看到空集合返回 true，截止时仍有匹配帧在途返回 false。持续发布的系统可以让无超时形式一直等下去；带超时形式照样会在截止时返回 false。静止本来就是静止等待的含义，不算漏唤醒。

自等待诊断和批量等待相同。在投递回调里调用 `quiesce_all()`，或者 `quiesce_topic()` 的 pattern 覆盖当前帧，都永远等不到空集合，在第一个阻塞点之前就会经 `weave::fatal` 结束运行。回调可以对无关 topic 做静止等待；每一轮仍要对快照执行 `check_self_blocked`，因为一帧完成可能放行一条链，后面几轮本来就要等这条链。

### 退订立即生效；在途投递记为 retired

快照只保证*选中了谁*，不保证*一定调用*。两个来源都记成 `retired` 终态：计入 `dropped`，不进 `delivered`，也不产生 `Failure`。

- C++ 一侧：`Broker::remove_sub` 置 `Subscriber::removed`，`deliver` 在按 kind 分发**之前**检查这个标志。快照握着 `shared_ptr`，少了这一查，已退订的回调真的会执行。
- SV 一侧：`shuttle_registry_` 用 `retired_[id]` 静默丢弃，只有从未登记过的 id 才在 `shuttle.sub` 上写一行 `error`；丢弃时调用 `shuttle_c_sub_retired_`。`Broker::deliver` 从 export 返回后，用 `take_retired_delivery()` 把这次投递转成 retired。

两个来源互不相交，谁也替代不了谁。C++ 的标志看不到 SV 侧的 `shuttle_subscription::unsubscribe()`，它直接删注册表条目；SV 的报告也覆盖不到 C++ 订阅者。早年只有 SV 来源会产生 `retired`，C++ 却真的会把帧投给已退订的回调，这个终态只存在于某个后端，在模型里说不通。反过来让 SV 侧留住帧，代价更大：要跨语言的在途引用计数，还要让 `unsubscribe()` 返回后仍有回调在执行。无论哪一种，代价都比直接丢掉这一帧大。

### 撤销是帧在途时做的决定，不是一条新的投递路径

`unsubscribe()` 表示“这个订阅者退出”，`revoke()` 表示“这一帧不再送达”。两者正交：撤销针对 `Publication`，退订针对 `Subscriber`。已经退订的订阅者即使碰上被撤销的帧，记的仍是 retired，不记 revoked。

撤销不是新的投递路径，而是第二个终态来源，所以沿用同一套记账。目标是记账单位，撤销动作针对*投递单元*，两者数量并不总相等：

- `ordered`：每个订阅者一个 task，一个目标一个单元。
- `unordered`：每个目标一个 task，不挂链，按目标计数。
- `serial`，以及 `now(defer)` 的后台半段（它的 blocking 目标交给一条独立的串行帧）：**整帧只有一个** task。取消它等于取消帧，不是取消“当前这个目标”。所以 `PubState::slots` 逐目标记录：它此刻是否在回调里（`TargetSlot::active`），撤销是否在它 active 时被接受（`TargetSlot::revoke_seen`），以及它的终态（`TargetSlot::end`）。正在运行的串行目标以 `CancelledError` 结束；后面的目标永远不启动，直接结算成 `revoked`。

有哪些时间窗、撤销能打断什么、够不到什么、之后计数器怎么记，这些是面向用户的契约，写在[概念](concepts.md#撤销一帧的语义)里的“撤销一帧的语义”。这里只保留支撑它的机制。`Broker::revoke_pub` 立即结算尚未启动的目标；对停在 weave 内阻塞点上的目标，取消投递单元的 task，并在当时 active 的每个槽位上记下撤销先到（`TargetSlot::revoke_seen`），有没有钩子都记。`Broker::deliver` 在回调返回时读这个槽位事实，所以处在 shield 后面、weave 外阻塞里或 nonblocking 入口中的目标，即使 weave 从未打断它，也结算成 `revoked`。结算记录的是哪个终态先成立，与代码实际遭遇什么无关。

为什么需要清理钩子：`Task::cancel` 是协作式的，只能在阻塞点停下回调，撤不回回调已经改过的东西，比如弹掉的队列槽、写进 scoreboard 的条目、驱动过的 SV 信号。钩子是清理这一帧残留状态的唯一地方，而且要在取消**之前**运行。取消之后回调已经在退栈，运行太晚的清理会和它要修补的代码互相干扰。

钩子属于注册，不属于帧：订阅时传入（`subscribe<T, C>(pattern, cb, on_cleanup)` 或 `subscribe_bytes(pattern, cb, on_cleanup)`、SV 的 `shuttle_subscriber #(T)::sub_with_cleanup` 或 `shuttle_subscribe_bytes_with_cleanup`），因此注册时静态可知，也只会执行一次，并写进订阅者的类型。一帧的每个目标都会被撤销，有没有钩子都一样；钩子只决定这帧残留的清理从哪里开始。因此它**只**对撤销时处于 `active` 的目标调用：没启动的目标没有残留要收，已经返回的目标早就收完了。钩子拿到的是帧载荷本身（raw 帧给原始字节流，不会传空指针），不是回调解码出来的那份。

只有 blocking 入口能带钩子，理由在取消机制，不在注册面。`Task::cancel` 只在 weave 内阻塞点停下回调，只有存在这种阻塞点，钩子才有意义：它必须在这个点允许抛异常之前执行完。nonblocking 回调没有这种点。取消无法注入；而且它运行的时候，别的协程也不能运行（单活跃进程），撤销要观察到它正在运行，只可能来自位于同一栈上层的回调。`publish_now` 的同步段没有投递单元可取消；确实会调用 nonblocking 入口的 `serial` / `ordered` / `unordered` 单元在那个位置永远不可中断。给它们挂钩子，钩子只可能对着一个还在运行的回调执行，比不挂更糟。因此能力在登记那次调用上就确定下来，一个注册 = 一个入口仍然成立：带钩子的注册就是一个 blocking 注册。

C++ 的应答方沿用同一次注册：`serve<Req, Resp, CReq, CResp>(req_pattern, resp_topic, handler, on_cleanup)` 复用 `serve` 的实现，走 `subscribe` 的三参数重载；C++ 的应答方本来就是普通可调用对象，可以阻塞。nonblocking 处理函数搭配 `on_cleanup` 会被 deleted 重载拒绝。SV 没有应答接口，也没有 `serve` 工厂：回调用 `shuttle_subscriber #(TReq)::sub`、`sub_nb` 或 `sub_with_cleanup` 注册普通的 `shuttle_sink` / `shuttle_sink_nb` / `shuttle_sink_with_cleanup`（原始字节用 `shuttle_subscribe_bytes*`），再在回调里调用 `shuttle_publisher #(TResp, CResp)::reply` 应答，由它回显 `corr_id`。钩子就在这次清理钩子注册调用里传入；没有适配器替服务选择形态，也没有适配器替它判断什么时候算应答完成。

export task 同样没法从 C++ 侧展开：它就在 C++ 调用方的栈上，不返回，C++ 就拿不回控制权。撤销仍然进得去，因为 SV 代码真正睡下去的等待由框架管理。`shuttle_c_wait_pub_` 是同步类组合等待，借 `Event::wait()` 这个叶子等待停住；调用方处在任务上下文时，叶子等待挂上取消通道。取消投递单元会取消那次等待；入口返回 `SHUTTLE_WAIT_CANCELLED`，并把取消重挂到调用任务上，于是 SV 回调的余下部分在它下一个 weave 内阻塞点被中断。处于 weave 外阻塞——普通 `#delay`、等一个 SV event——的回调无法中断，撤销只能等它返回。

帧的撤销标志在整次派发期间保持*发布*状态（`backend::FrameScope`，读的是帧自己的 `revoke_requested`）。`shuttle_publisher::reply` 在应答前问的是同一个事实（`shuttle_c_frame_revoked_`），所以已撤销的请求永远得不到应答：撤销之后才算出来的应答没人接收。

这个撤销标志按投递任务发布，不按进程。blocking 入口在 export 里停住时，可以有好几个这样的投递同时停在半路，恢复顺序由调度器决定，不是后进先出。只留一个槽位，就会把一帧的标志交给另一帧的回调。它也不是终态通道，所以任何后端都不许自造终态；后端唯一上报的仍是 retired 通道，在途退订只有 SV 注册表知道。

### 撤销只在 weave 内阻塞点打断

`Task::cancel` 是协作式的，同一时刻又只有一个协程在运行，所以撤销唯一能打断的，是停在（或正走到）weave 内阻塞点上的回调。处于 weave 外阻塞时，它会先把那段区域执行完。这是 weave 模型的推论，不是 broker 的缺陷。broker 不回避这一点：有哪几种形态、shield 这条让一段逻辑保持原子的边界、每种形态怎么结算，都列在[概念](concepts.md)里。broker 保证结果始终可数、不撒谎：钩子对撤销时 active 的每个目标只执行一次；撤销在目标完成之前够到它，它就永远不会被记成 `delivered`。

一次撤销的作用域来自快照，不来自策略：

- `Publication::revoke()`：这一帧。
- `revoke_topic(pattern)`：所有在途帧中 `meta.topic_name` 具体名匹配该 pattern 的帧（NATS 语法，与订阅用同一个匹配器）。它匹配的是帧的主题名，不是订阅 pattern，所以形参用 `string_view` 就够，broker 状态也不用跟着动。
- `revoke_all()`：所有在途帧。

两个批量形式都返回“本次调用新移入撤销状态的帧数”，所以第二次调用返回 0，也不会重做任何事情。它们都不等待（等待仍由 `wait()` 负责），不影响 topic 序号和 topic 生命周期，也不阻止后续发布。匹配需要一张在途发布登记表（`Broker::active_pubs`，发布时加入，`pub_complete` 里删除）。批量调用先取快照，再逐个撤销，因为钩子可能自己发布或完成帧；直接遍历活表会把迭代器弄失效。

两个特例可以从模型直接推出，不需要单独的规则：

- `publish_now` 的同步段从外面撤不了：调用还在发布方的栈帧里，其他任务根本没机会运行。同步段里的回调可以撤销自己所属的帧，这时适用普通规则：那个目标在撤销时 active，结算成 `revoked`，它后面的目标不会再执行。defer 半段是一个完整的后台发布，所以句柄上的撤销转发给它（`PubState::deferred_pub`），计数在完成时合并回来，`publish_now` 句柄上的 `revoked()` 才对得上账。
- 请求是一次发布加一个应答订阅。撤销不会顺带关闭请求句柄；`RequestHandle::revoke()` 一次做完两件事（`publication().revoke()` 加 `close()`），返回值就是帧给出的应答。手写两步仍然可以，句柄本来就暴露这两半；调用方只想表达“这个请求不要了”时，不必自己记住这两步。

### 目标集 = 名字 ∩ 类型，快照时定死；类型不相交即非目标

目标选择在发布调用时一次完成：`Broker::match_subs(topic, tag)` 拿 `Subscriber::filter_tag` 和帧的 `meta.type_tag` 求交。类型不相交的订阅者不是目标：没有 `target_count`，没有投递单元，没有 `dropped`，也不出现在 `subscriber_count()` 里。所以 `deliver` 从不复检标签。

这样定是因为 `subscribe<T, C>("uart.*")` 订阅的是 *`uart.*` 下的 T 类事件*，别的类型的帧从来不属于它。标签写错会更早暴露：订阅时由 `Broker::check_filter_early` 抛 `TypeMismatchError`，首次绑定时由 `Broker::check_bind_compat` 抛。具体 topic 上的带类型订阅在两边都立即绑定：C++ 的 `sub_typed` 走 `topic_declare`，SV 的 `ext_sub` 走 `bind_topic_tag`；SV 构造发布者也调用 `bind_topic_tag`。通配 pattern 上的带类型订阅只携带标签，不声明绑定，所以首次绑定仍需 `check_bind_compat` 检查已有具体类型订阅是否与标签一致。没有这些检查，写错的标签就会按注册顺序把订阅者静默排除在每一帧之外。`deliver` 里还有最后一道防线：typed 回调适配器碰到 `raw_ops` 帧（topic 未绑定、纯字节）时抛 `PublishError`，而不是把 `vector<byte>` 强转成 `T`。

`Subscriber::filter_tag` 为空不算“类型不相交”：它对名字匹配的每一帧都成立，`subscribe_bytes` 与 SV 的原始字节入口就是这样注册的。不过这种空 filter 只存在于内部，用户侧没有任何入口能直接写出空类型标签。通配有自己的拼写 `"*"`（与 topic pattern 里的 `*` 同一个符号），由 `svdpi` 翻成空 filter：`subscription_tag` 接受 `"*"`、拒绝 `""`，`publication_tag` 两个都拒绝（一帧只属于一个类型）。两种语言里，带值类型参数的入口都从对应的值类型解析类型标签，不接收标签实参。C++ 用 `TypeTag<T>`；SV 侧 `shuttle_publisher #(T, C)` 和 `shuttle_mailbox #(T, C)` 从 `T` 解析，`shuttle_subscriber #(T)` 也从 `T` 解析，`shuttle_requester #(TReq, TResp, CReq, CResp)` 的请求从 `TReq` 解析、应答订阅从 `TResp` 解析；它们都用注册表工厂 `shuttle_type_tag #(T)::get()`，按 `$typename(T)` 查表。编解码器参数 `C`、`CReq`、`CResp` 不影响标签。SV 的原始字节入口 `shuttle_subscribe_bytes*` 没有类型过滤，发送 `"*"`，接收方按 `meta.type_tag` 自己分支。注册表给内置标量登记 C++ 的固定名字，反射宏登记类的 `type_tag`，枚举和手写类型用 `` `shuttle_register_type `` 登记。一个类型只能有一个类型标签：重复登记成不同标签会直接终止运行，所以同一个 `T` 的各个入口拿到的类型标签必然一致，调用点也不必各自重复拼写。未登记的类型按 `$typename(T)` 解析，SV 内部投递因此不需要给每个类型都登记类型标签；类型还要跨 C++ 边界时，再登记一个可移植类型标签。解析出的类型标签绝不是 `""`。若允许空类型标签，“忘了写类型标签”和“要所有类型”就成了同一个表达式，下游分不出来；外部载荷又从不重新解释，错误只会在 SV 回调里以解错的数据出现，离真正写错的那行很远。

字节订阅者看到的是帧的编码视图：投递把 `envelope_bytes(env)` 交给它，这要求帧类型的 `TypeOps::encode` 存在。类型没有编解码器时，带类型的 C++ 订阅者仍可正常收到；匹配到的字节订阅者或 SV 订阅者记为 `Failure` 并计入 `failed`，不会静默跳过。因此通配字节订阅要求匹配范围内每个带类型发布者的类型都带编解码器。这不是类型不匹配：空 filter 已经让它成为目标，缺少编码能力只是该目标的投递失败。

### 完成只在一个地方推进

`Publication::finished()` 表示“已经到达终态的目标数”。只有 `Broker::settle_target()` 按目标推进它，位置在记录目标终态之后：

```cpp
if (++pub->finished == pub->target_count && !pub->done_flag) pub_complete(pub);
```

投递成功、retired 跳过、回调抛异常、串行单元的单元级失败（没尝试到的目标也要补齐计数），每条按目标结算的路径都走 `settle_target()`。没有任何分支会在单元末尾一次把 `finished` 置成 `target_count`，那样写会让 `done()` 在真正完成之前就成立。唯一的批量推进是 `publish_now(defer)` 的合并：这些目标没有自己的 slot，所以延迟链的 `on_complete` 一步加上它的 `target_count`（`pub->finished += n`），再调 `pub_complete`。`pub_complete()` 先执行钩子，再设置 `done_ev`，事件唤醒的等待方永远看不到“SV 进程还没被唤醒”这种中间态。零目标的发布立即完成，`publish_serial` 也要短路。所有“没收到”都必须可数：策略 `skip` 计入 `skipped()`，快照后退订计入 `retired()`，类型不相交的根本进不了目标集。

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

1. 四种方式都无例外：`done()` 当且仅当 `finished() == subscriber_count()`。
2. `subscriber_count() + skipped()` = 本帧的目标订阅者数（名字 ∩ 类型，快照时固定）。
3. `finished()` 只算 delivered + retired + failed + revoked，故 `finished() ≤ subscriber_count()`。
4. 订阅者级的 `received() + dropped()` 统计每一帧名字 ∩ 类型匹配上它的帧。注意帧级与订阅者级的分母差一步 `skip`：`dropped()` 算上被策略跳过的帧，`subscriber_count()` 不算。

每个结算状态只在一处产生：`Broker::settle_target(pub, idx, end)`，它读取该目标的 slot。同一个目标因此不可能被结算两次，上面几条计数在四种调度方式下都成立。没有 slot 的两个状态由 `Broker::start_now` 在分组时计上：`skipped`（策略）与 `deferred`（延迟标记）。这两个状态根本不在帧的 slot 列表里。

### 通配符只属于订阅 pattern

发布和 `topic_declare` 只收具体名字。`>` 必须独占 pattern 的末段，`*` 必须独占某一段；两侧都拒绝空段和空字符串（`TopicPatternError`）。校验必须在**建立任何状态之前**运行。

发布侧为什么必须拒绝？路由靠字符串比对。允许 `publish_serial("uart.*")` 后，`topics` 表里就会立起一个叫 `uart.*` 的幻影 topic，自带 `seq` 和绑定，而且真的会扇出给 `uart.*`、`uart.>`、`>` 三类订阅者。看着像向子树广播，实际只是名字碰巧相同，`uart0.*` 的订阅者收不到它。更糟的是 `check_bind_compat` 会跳过通配符订阅者，连标签写错都不会露头。订阅侧为什么必须校验？`match` 遇到 `>` 就放行剩余 pattern，于是 `a.>.b` 静默退化成 `a.>`；`a.rx*` 只能匹配字面量 `a.rx*`。两种都是“注册成功、永远收不到”，一声不响。

只读查询（`topics` / `topic_info`）不做校验，非法或未知名字都得不到结果。`now_preflight` 中名字校验排在策略判定之前：同一个非法名字不应该因为 `NowPolicy` 不同而报出不同的错。

### `topic_name` 与 `topic_seq` 是两条正交轴，发布方看不到自己的 seq

`Meta::topic_name` 回答“哪条信道”：同一个 topic 的所有帧共享它，单靠它标不出具体某一帧。`Meta::topic_seq` 回答“这条信道上的第几帧”，按 topic 从 1 编号，所以 `a.1` 和 `b.1` 可以同时存在。两者合在一起，才能在 broker 存活期内唯一标识一帧。两者都不能少：

- 只保留一个全局序号，同一 topic 相邻帧之间的间隔就没有意义，而所有计数器都按 topic 统计；`topic_seq` 的意义正是和这些计数器对上（跳号说明丢帧；`serial` 链上必须严格递增）。
- 光有名字分不清帧：同一 topic 上两次发布无法区分，而计数器按 topic 统计，同一 topic 的帧也需要自己的顺序。
- 名字也不能去掉：一个通配符注册可以匹配多个具体名字，回调必须知道具体来源；`topics` 表也拿它做键。帧永远携带具体名字，pattern 从不进入 `Meta`。

`topic_seq` 原样跨过 DPI（`longint topic_seq`），C++ 日志与 SV `$display` 按 `(topic_name, topic_seq)` 对齐。它永远当不了请求-应答的关联号，因为发布方看不到自己帧的 `topic_seq`（见下面的关联号决策）。字段名带作用域前缀，是因为裸 `seq` 曾被误当成全局序号。

### `publish_now` 有重入上限

回调运行在发布者的栈上，订阅者再调 `publish_now` 就是递归，不是挂起；两个互相发布的订阅者会悄无声息地爆栈。`Broker::start_now` 用文件作用域的深度计数（`kMaxNowDepth = 8`）把环变成 `PublishError`。这个上限只是诊断用的天花板，不是策略：合法嵌套（请求帧 → 应答方 handler → 应答帧）只有 2–3 层。同步段里单个回调失败不会终止该帧：错误记入 `failures()` 和 `first_error`，循环继续，所有目标处理完以后才把第一个异常抛回调用方。SV 侧 `shuttle_c_publish_now_` 把异常转成返回码，并写入 `shuttle_c_last_error_()`。

### 应答走 `publish_now`；blocking 入口永远不是应答的目标

应答用 `detail::pub_now` 加 `NowPolicy::skip` 发布（SV 的 `shuttle_publisher::reply` 同样如此），绝不走 `publish_serial`。配上 `nb(handler)` 应答方和 `send_now()`，整个往返都发生在请求方栈上：`send_now()` 返回时，应答已经在 `RequestHandle` 里（`handle.queued() == 1`），零往返时延，也不消耗仿真时间。

`skip` 是应答通道契约的全部内容，而且它是投递策略，不是注册规则：应答 topic 对 broker 来说只是一个普通 topic。blocking 入口照样可以注册在上面，覆盖它的通配符 pattern 也一样，但它永远不会成为应答的目标。帧把它算进 `skipped()` 和 `dropped()` 的 skipped 分量，回调不触发，也不碰该 topic 的串行链，所以再慢的 blocking 旁观者也拖不住请求方、应答方或其他旁观者。应答只是请求-应答握手的一半；排在 blocking 旁观者链后面的拷贝只是名义上的应答，所以这里用 `skip` 而不是 `defer`。

想观察应答流，就用 `nb()` 注册：应答帧会投递给每个匹配的非阻塞订阅者，包括请求方自己的 `RequestHandle` 表，靠 `Meta::corr_id` 区分。非零值表示从请求回显而来的关联应答，`0` 表示手工发布的帧。名字本身仍然是公开的（`resp_topic()`、跨语言硬编码字符串都合法），手工向应答 topic 发布也合法；手工发布按发布者自己的策略，正常投递到那里的 blocking 入口。

### 应答方就是普通订阅

`serve` 是 C++ 的语法糖：它自己持有订阅，发布 handler 的返回值，`TResp fn(req, meta)` 由返回类型决定形态。SV 没有应答接口，也没有 `serve` 工厂：在请求 topic 上用 `shuttle_subscriber #(TReq)::sub`、`sub_nb` 或 `sub_with_cleanup` 注册 `shuttle_sink` / `shuttle_sink_nb` / `shuttle_sink_with_cleanup`（原始字节用 `shuttle_subscribe_bytes*`），在回调里调用 `shuttle_publisher #(TResp, CResp)::reply(resp, meta)` 应答。入口由注册调用决定（`sub` / `sub_nb` / `sub_with_cleanup`），所以一次注册仍然只对应一个入口。请求载荷由回调自己解码，同一个 sink 对象因此可以按不同 `TReq` 多次注册，分别应答多种类型，不必被应答接口绑在一种类型上。

### 关联号住在帧头，不住在载荷里

`Meta::corr_id` 是请求-应答的关联号：请求方分配，应答方回显，用来把应答送回对应的 `RequestHandle`。它是 `Meta` 里唯一由业务写入的字段（其余由 broker 填）；`0` 表示“非关联交换”。公开的四个发布方法不暴露它：`Publisher::publish_*` 永远发 `corr_id = 0`；只有 `Requester::send_*`、`serve` 和 SV 的 `shuttle_publisher::reply` 会写它（经内部 `detail::pub_*` 的尾参数）。

为什么不放进载荷？三条理由缺一不可：

- 发布方看不到自己的 `topic_seq`，从 seq 派生的 id 就没法在发布前写进载荷。
- 顺序要求 id 在发布*之前*入表：`send_now` 加 nonblocking 入口意味着应答方在发布者栈上同步应答；若晚一步，应答就成了陈帧（`stale_responses()` 上涨）。
- `topic_seq` 是按 topic 记的账（`a.req` 和 `b.req` 都从 1 开始，而 `serve` 支持通配符请求 topic），把它暴露出去会让 id 撞号，还会把一个诊断字段固定成稳定契约。

计数器是进程级的普通 `static`（在单活跃进程模型下成立），所以两个共用同一应答 topic 的 `Requester` 实例不会撞号。应答表保存 `weak_ptr`；`RequestHandle` 持有唯一强引用，丢掉句柄（或调用 `close()`）就释放槽位，迟到的应答计入 `stale_responses()`。这些应答可数，永远不会静默错投。没有这个 id，乱序应答就会错配：两个在途请求、FIFO 顺序、应答互换而数值恰好相同时，根本查不出来。三目标请求也回答不了“还剩几帧应答”；超时请求的迟到应答会污染下一个请求；SV 应答方甚至没有一个整数可以回显。

期望应答数始终由调用方显式给出（`wait_for(n)` / `wait_for(n, timeout)` / `recv`，非阻塞读取用 `try_recv`）：框架无法知道有几个目标会应答，而 `publication().subscriber_count()` 统计全部目标订阅者，只旁观的订阅者也计入。请求 topic 和应答 topic 必须不同。应答方在请求回调里发布应答，共用 topic 会让应答排到发布它的那个回调后面；构造时抛 `std::invalid_argument`。

### SV 请求方沿用同一套设计，只是计数器跨过 DPI

`shuttle_requester #(TReq, TResp, CReq, CResp)` / `shuttle_request_handle #(TResp)` 与 `Requester` / `RequestHandle` 逐项对应：请求句柄槽先登记，再发帧（nonblocking 应答方在发布调用内就作答），期望应答数由调用方给出。`wait_for` 的带时限形式用一个截止时刻约束整段等待，不带时限的形式一直等到收满期望条数或句柄关闭，`try_recv` 则直接取走已入队的应答而不等待。只有一项状态无法放在 SV 侧，因此成为 DPI 入口：`shuttle_c_take_corr_id_`。计数器是进程级 C++ 状态，另一套计数器会让同一应答 topic 上的 SV 请求与 C++ 请求拿到同一个 id。

区别只来自语言：SV 没有异常，所以构造失败后 `valid()` 为假，并留下 `last_error()`；`send_*` 返回空句柄而不抛异常；`recv` / `wait_*` 对超时和句柄关闭都返回 `ok == 0`（SV 侧没有 `TimeoutError` / `CancelledError`）。分发需要一个能持有句柄的订阅回调，而句柄的应答队列只按 `TResp` 参数化，所以 `shuttle_reply_target_` 做成非参数化基类：`shuttle_response_sink_` 把原始载荷和 `corr_id` 转交进来，请求方的 `accept_response_` 先确认句柄活跃且尚未关闭，再用 `CResp` 解包，把值交给 `shuttle_request_handle::push_`。`shuttle_request_handle` 不带编解码器参数，应答解码归请求方。请求直接走发布的 DPI 入口，不经过 `shuttle_publisher`：四个公开方法故意没有 `corr_id` 参数，`shuttle_publisher::reply` 绕开它也是这个原因。关闭是显式操作（`close()`，或把帧和句柄一起收掉的 `revoke()`）；SV 没有 `weak_ptr`，调用方丢掉的槽不可见，`prune_()` 只能清掉已关闭的句柄，它们的应答计入 `stale_responses()`。

### Mailbox = 订阅者 + 队列，不是第二种投递机制

`Mailbox<T>` 把两样现成的东西拼在一起：经普通 `detail::sub_typed` / `sub_raw` 注册得到的订阅者身份（入口**固定为 nonblocking**），加上自己的 `std::deque` 和 `weave::Event`。broker 不增加状态，也不增加导出符号，所以它能做成纯头文件。入口必须 nonblocking，因为 mailbox 回调只做一次拷贝入队，而它运行在 `publish_now` 的同步段（发布者栈）里；blocking 的 mailbox 回调会把发布者锁死。这里有个有用的推论：`publish_now` 能同步把 mailbox 填满，所以对一个纯 nonblocking 对端的请求是零往返时延完成的。

mailbox 在构造时直接收到队列容量和溢出策略（`drop_oldest` / `drop_newest` / `reject`）。它没有阻塞型溢出策略：投递回调可能运行在 `publish_now` 里的发布方栈上，在那里阻塞就会锁死发布者。`overflowed()`（“已入队、随后被丢”）和 `Subscription::dropped()`（“从未投递到该订阅者”）分开计数；`reject` 复用常规的 `Failure` 通道，不另造一套记账。close 幂等（退订 + 唤醒等待者），而且 close 之后队列仍可读出。SV 侧的 mailbox（`shuttle_pkg::shuttle_mailbox`）是纯 SV，基于 `shuttle_subscriber #(T)::sub_nb` / `shuttle_subscribe_bytes_nb` 和 weave 只在 SV 侧提供的通知（`weave_notify`：`notify()` / `wait_notify()` / `wait_notify_for()`），没有新的 DPI 入口。SV 没有异常，所以只有 `drop_oldest` / `drop_newest`，所有时限都是飞秒（见 [backends.md](backends.md) 的 *SV waits and SV time* 一节）。SV 侧提供与 C++ `Mailbox<T>` / `mailbox_bytes` 成对的两套接口：`shuttle_mailbox #(T, C)` 经 `shuttle_subscriber #(T)::sub_nb` 注册，类型标签由 `shuttle_type_tag #(T)::get()` 解析，nonblocking 回调先用 `shuttle_packer #(T, C)::unpack` 解码再入队，读取方拿到 `shuttle_mailbox_item #(T)`（`T value` 加 `shuttle_meta`），对应 `MailboxItem<T>`；`shuttle_mailbox_bytes` 用 `shuttle_subscribe_bytes_nb` 注册，队列里保存原始载荷字节。mailbox 负责解码：反射类对象到达读取方时已经解码完成。

mailbox 是时序原语，不是 RPC 原语：无关联号的单应答方交换可以在它上面搭（示例就是这样实现的），但 `Requester` 是它的*兄弟*，不是它的用户。请求方实现直接复用同样的订阅原语，不 include `mailbox.hpp`。

### 跨语言帧的载荷走反向拉取

C++→SV 投递不把载荷当 DPI 实参传。C++ 侧把编码后的帧停在进程级 `FrameContext` 里（一个能安全嵌套的 RAII 保存/恢复栈），SV export 函数体再用 `shuttle_c_frame_len_()` 和 `shuttle_c_frame_payload_(b)` 反向拉取。数组归 SV 所有，所以每帧一次 DPI 调用、C++ 侧一次 `memcpy`。起因是 VCS 2018.09 的 `svdpi.h` 没有 `svCreateArray`，C++ 构造不了 open array；再加上调用方栈上那些实参的生命期问题。安全前提是单活跃进程契约：export 执行期间，没有别的进程能覆盖停放中的帧。完整协议（import/export 表、字节布局、作用域规则）是 [backends.md](backends.md) 的主题；这里只记一条决策：桥依赖端口契约，端口契约永远不依赖桥。

### 延迟触发只传边沿名，永不传事件 id

`SHUTTLE_TRIG_EDGE` 的 `trig_name` 是 weave 边沿的**名字**。C++ 侧用 `weave::sv::Edge(name)` 在 weave 自己的名字表里 find-or-insert，两侧因此共享同一个 id。shuttle 不持有事件对象，也没有按 id 恢复的入口。早年的 `shuttle_event` + `shuttle_c_event_*` + `SHUTTLE_TRIG_EDGE` 影子事件系统已经删掉，不许复活：id 一旦跨 DPI，就得有人维护“id → 事件”的映射表，早失败和单一所有权也会跟着丢掉。等待走 `Edge::wait()` / `Pulse::wait()`，不碰 weave 的私有导出（`weave_sv_wait_` 及其同族）。SV 侧对应 `weave_edge` / `weave_notify`，为的是继承 weave 的等待记账：取消注入、等待图，以及没有任务身份的无主等待。最后这条正是前面自等待诊断成立的前提。边沿语义就是边沿，不是闩锁：`fire()` 早于等待登记就丢了（要闩锁，用 `after(weave::Event&)`）。VCS 2018.09 保留 `edge` 这个词，所以 SV 侧字段名是 `edge_name_`。

SV 侧把这条边沿做成类，理由只有一条：`@(posedge vif_.clk)` 是过程代码，而 `always` 只能出现在 module/interface 作用域，包和 agent 都无法持有。类只需要承载这条表达式，所以宏写两个类。生成的触发器直接继承 `shuttle_trigger`，除了次数和注册之外不加任何机制，用 `repeat (count_) @(posedge vif_.clk)` 重载 `wait_ready()`。边沿这一族没有共享基类：基类只能替宏省下两行，代价是多一个没人会写的公开类型。生成的接口包装对象（`uart_pos_watch`）只持一次 `virtual uart_if`，它的 `after(n)` 返回一个这样的触发器。次数既不是类的参数，也不是 `shuttle_trigger` 的成员，一个包装对象服务所有次数；调用两次就得到两个触发器，各有自己的粘滞标志和 `fire()`。极性体现在宏名上（`shuttle_edge_watch_class` / `shuttle_posedge_watch_class` / `shuttle_negedge_watch_class`，它们把包装对象和嵌套的触发器类写在包或文件作用域）。把次数做成类的参数（在重载里写 `repeat (n) @(...)`）会让类的数量随不同次数增长，却得不到任何收益。

包级函数替代不了它：SV 对接口成员没有结构化多态，`vif_.<signal>` 总得在某个地方静态写出来。同时知道接口类型和信号的作用域，只能是用户自己的类（或生成这个类的宏）。

代价是这条路径的撤销边界：帧当场结算、永不投递，但停住的等待要等边沿到来才结束（原生 `@` 属于 weave 外阻塞）。`after_edge(weave_edge)` 是同一条信号在 C++ 侧的写法，它保留 `Edge::wait()`，所以撤销能就地取消它。这正是内置边沿种类留在 C++ 路径、两种形式不合并的原因。

### SV 侧条件按需求值，不预先待命

有些条件在 C++ 侧没有对偶物：一次握手、一台状态机、带门控信号的 `posedge`。常见的几种编码方式都因为同一个理由不成立。用 `always` 驱动的产生者从一开始就运行，不管有没有人在等，每个边沿都要跨一次 DPI 边界；等 `n` 个边沿就是 `n` 次跨边界调用，还要让多帧争同一条边沿。传一个通用 CV 函数指针，这份代价会摊到每一次 `after_edge` 发布上。让 C++ 触发 lambda 阻塞在导出的 SV task 里，正是内置种类刻意避开的形式，只有把“等待”改成按需进入才有意义。接口信号边沿是这类条件里最常见的一种，`*_watch_class` 宏就是它的内置形式（上一章）：包装对象的 `after(n)` 返回的触发器里，`wait_edge()` 只写一条静态的 `vif_.<signal>`，没有产生者。

所以条件就是 SV 里的对象（`SHUTTLE_TRIG_SV`），等待**按需进入，而且进在该帧自己的投递进程**里：`build_trigger` 生成调用 `shuttle_sv_trigger_wait_(id)` 的 lambda，export 在那个进程里运行 `shuttle_trigger::wait_release()`。这能成立，是因为 weave 本来就给每个 weave task 一个自己的 SV 进程（`weave_sv_spawn_` fork 进 `weave_task_main_`；每个阻塞点都走 `weave_sv_wait_`），所以一次 C++→SV 的 export task 只停住这个投递单元，兄弟目标照常运行。代价是每个在等的帧一次过界，没人在等时不付任何代价。

组合方式是用 `fork` 把用户的 `wait_ready()` 和释放闩锁放在一起，该次调用创建一个私有子进程，用 `disable fork` 杀掉落后的那一支。按块名杀不行：命名块是该方法所有并发激活共享的同一条语句，一帧的杀会连带结束同一对象上其他帧的两支，把它们提前放行。自己再 fork 一层，杀的作用域才是局部的，也不会误伤该进程的其他子进程（定时服务就从第一个挂上 `deadline` 的进程里启动）。

`fire()` 和 `Publication::revoke()` 严格分开。`fire()` 表示*条件成立*：帧正常投递，之后用同一对象发布的帧直接跳过等待（粘滞），与撤销无关。`clear()` 清除同一个粘滞标志，之后发布的帧重新等待；已经放行或已在等待的帧不受影响，语义与 `Gate::clear()` 一致。撤销表示*不投递、直接结算*：它立刻结算目标，也不动共享该触发器的兄弟帧。一个动词兼不了两件事：合并后要么把已撤销的帧投出去，要么默默取消已撤销帧的所有兄弟。

换来的是：没有预先起好的进程；不会漏掉一个“已经发生”的边沿（条件在帧到达时才求值，所以这里的模型不是不闩锁的边沿）；句柄可以共享；每帧各自等一次。付出的是：重载里的原生 `@` 属于 weave 外阻塞，撤销仍然立刻结算目标、该帧仍然永不投递（等待返回后 `dispatch` 会复查终态），但那个投递单元的 SV 进程会一直停到条件成立或 `fire()` 为止。这正是 SV 面裸 `#delay` 已有的撤销边界，也是内置种类保留 weave 内的等待（`weave::sleep`、`Edge::wait()`）而不迁到这条路径上的原因。

### 手动放行是竞争里的一个操作数，不是一次取消

同一个问题在 C++ 侧的解法是 `Gate`：一个 `weave::Event` 闩锁，配 `after_any({cond, after(latch)})`，`fire()` 就是 set 闩锁。“不管条件成不成立，现在就让这些帧启动”就由对这个闩锁的 set 实现。粘滞、广播、幂等都是闩锁自身的性质，不是代码再声明一串规则；`clear()` 直接复用闩锁的 `Event::clear()`。投递单元仍然挂在 `Event` 上，一次撤销一跳就能打断。条件失败不会放行 `after_any`，门保持关闭，仍然可以 fire；帧自己的投递单元被取消时，取消照常向外传播。整个实现只有二十行头文件，不持有 broker 状态、不改 backend、不加 DPI。

另外两条路各有不成立之处。把 `fire()` 做进 `Trigger`，等于每个条件都要多带一条手动放行的竞争分支。这会改变 `after(d)` 的行为（从每个等待单元一个 sleep 变成共用一个 sleep），还得把 `after(Pulse&)` / `after(sv::Edge&)` 改成闩锁，而那会破坏它们“等待注册之前发生的边沿会丢失”的契约。让 `fire()` 去 cancel 那个条件 task，也不只是代价问题：取消在投递单元内部是*撤销*的信号，`wait()` 必须吞掉“fire”或“本帧被撤销”其中之一，可两者是同一个 `weave::CancelledError`，公开 API 分不出来。weave 的规矩是取消不得被吞：吞掉取消的 task 会以 DONE 终结，`TaskGroup` / `wait_for` 的判定随之失真。

组合触发器改用另一种做法：竞争任务等到帧的投递任务进入等待时才创建。此时任务上下文已经由分发路径提供，构造阶段只记录怎么组合。`after_all` / `after_any` 每次等待都重新启动一次竞争，先前的胜出者不会留到下一次。等待者还负责自己启动的这些竞争任务：等待者被取消时，先取消全部竞争任务，再抛出 `CancelledError`。`after_all` 遇到第一支失败就取消其余分支。`after_any` 只有在某一支成功后才取消其余分支；失败的分支不放行等待，先出现的错误会保留到所有分支都失败，这时等待以失败结束并抛出该错误。

代价必须明确写出：条件的寿命是 `Gate` 的寿命，不是帧的寿命。撤销这个 gate 上的全部帧，也不会收回一个永不满足的条件。单个 `after(10_ms)` 帧被撤销后，它的 sleep 本来也会继续存活；区别只在于现在这份寿命由持有该 gate 的每个发布者共享。

### 继承逐层委托，不在叶子上摊平

`SHUTTLE_REFLECT_DERIVED(Derived, Base, 自有字段...)` 注册 `Derived` 时，把基类子对象整体交给 `Codec<Base>` 编解码，不重复写继承来的字段名；SV 的对偶写法是在派生类的三件套块里写 `` `shuttle_base(Base) ``。两种写法和“在叶子上摊平全部字段”产生同样的字节：先编基类，再编自有字段。C++ 的基类子对象排在派生成员之前，而 codec 按声明顺序输出字段。应该写委托形式：深度为 *n* 时，摊平写法把继承名重复 *n* 次，而在第 *k* 层新增一个基类字段就要改动它的全部后代。委托形式每层只写一次直接基类，链式组合，基类改动只发生在基类自己的注册处。两种写法能互换，正是因为字节布局相同：摊平注册的叶子和委托注册的叶子可以互相解码，已有帧不用迁移。

约束来自机制，不是偏好。每层恰好一个公有基类：编码侧把 `Derived` 当 `Base` 传，解码侧经 `static_cast<Base&>` 赋值。派生注册出现时，`Codec<Base>` 必须已经注册。只做透传、不带自有字段的中间层要手写 `Codec` 特化，因为字段宏展开不成空。SV 侧 `` `shuttle_base `` 的解包腿先把派生句柄拷进基类型的局部变量：VCS 2018.09 拒绝把派生句柄接到 `ref` 形参（`Error-[IRPC]`）。这个拷贝是安全的，因为生成的入口在进 `_codec_` 之前已经构造好句柄所指的对象。

### 对象引用以内部 id 过界

动机在[概念](concepts.md)里已经讲过：带队列、嵌套句柄或接口的类当不了值载荷，放宽 codec 子集也走不通。句柄会破坏值语义，`chandle` 根本进不了 `{>>{...}}`。引用类照常用三件套反射宏，块里只放一个入口：`shuttle_this(shuttle_codec_ref #(T))`。`shuttle_this(k)` 与 `` `shuttle_base(T) `` 对称，编解码器 `k` 直接收到整个句柄，不经过成员名；`shuttle_codec_ref #(T)` 与 `shuttle_codec_u32` 同属字段编解码器，负责把 4 字节大端表 id 写进帧，再把它解析回句柄。对象留在 SV 侧按 `T` 特化的表里，类照常得到 `type_tag`、`encode` / `decode` 这套反射消息接口，标签取宏的默认类名。

编解码之后的部分不需要知道引用这回事。类拿到的是普通消息类和字段编解码接口，所以 `FObj` 可以直接当 `shuttle_publisher #(FObj)`、`shuttle_requester #(FObj, Rsp)`、`shuttle_mailbox #(FObj)`、`shuttle_subscriber #(FObj)` 的载荷类型，也可以写成 `shuttle_field(obj, FObj)`。框架里没有引用分支，也没有额外的引用包装类。sink 拿到原始 `byte payload[]`，调用 `shuttle_packer #(T, C)::unpack(payload)` 解码；有类型的 mailbox 在投递回调里解码，`shuttle_mailbox_bytes` 用 `shuttle_subscribe_bytes_nb` 把原始字节排进队列。需要处理多个类型标签的接收方按 `meta.type_tag` 选分支。不存在 `shuttle_ref_publisher`、`shuttle_ref_subscription`、`shuttle_ref_mailbox` 或 `shuttle_ref_sink` 家族。句柄为 `null` 时记一条 error 并编码 id 0，解码 id 0 得到 `null`。

```systemverilog
class FObj;
  int unsigned hist[$];
  `shuttle_reflect_begin(FObj)
    `shuttle_this(shuttle_codec_ref #(FObj))
  `shuttle_reflect_end
endclass

class AskObj;
  FObj         obj;          // 编码里 4 字节
  logic [31:0] mode;
  `shuttle_reflect_begin(AskObj)
    `shuttle_field(obj, FObj)
    `shuttle_field(mode, shuttle_codec_u32)
  `shuttle_reflect_end
endclass
shuttle_requester #(AskObj, RspVal) rq = new ("svc.ask", "svc.rsp");  // 原样使用
```

两种用法共用一张表和一套编码，对象可以整帧进来、再经值帧的字段出去，到了对端仍是同一个句柄。`shuttle_codec_ref #(T)` 还提供生命周期动词 `free` 和 `clear`。

引用是表的索引，约束由此而来：

- `T` 在每个提到它的对端都必须是同一个类类型（声明在 package 里，或放进两侧共同 include 的文件）。表和生成的标签都按 `T` 特化，也没有运行时注册步骤。类型标签就是普通反射宏给出的类名：C++ 镜像结构体换了名字时，要么让订阅方过滤那个拼写，要么把结构体命名成与标签一致。
- id 单调分配，永不复用。过期引用在解码时解析为 `null` 并写一条 error，绝不会静默指到新对象上。
- 表持有强引用。持有方要等所有携带该引用的在途帧都解码完，再调用 `shuttle_codec_ref #(T)::free(obj)` 或 `shuttle_codec_ref #(T)::clear()`。有类型的 mailbox 在投递时解码，已入队的 mailbox item 保存投递当时解出的句柄。如果在后续解码发生前就 `free`，解码方会记一条可见的错误，不会读到悬空对象。
- 同一个对象发布两次只占一个引用，高频发布方不会逐帧撑大表；表只随不同对象增长，`free` 是唯一的收缩途径。`clear()` 删除 `T` 的全部绑定。

机制是纯 SV：没有 DPI 入口，也没有 broker 状态，因为只有持有方去解析，另一侧把引用当数据。它不是第二条消息通路：帧照旧走 broker，带 broker 的计数、顺序与完成语义，引用只决定载荷里那个数字是什么意思。整张对象图这样搬运，是用户自己把几样东西拼起来用，与 `Mailbox` / `Requester` 同一个思路。

### `Meta` 的字符串是视图，`pubs` 只登记外部发布

`Meta::topic_name` / `Meta::type_tag` 是指向 broker 已有存储的 `std::string_view`（`topics` 的键与 `Binding::tag`），而那块存储永不迁移，所以建帧没有额外分配，拷贝 `Meta` 只是两对（指针、长度）。它们都不以 NUL 结尾；DPI export 表要 `const char*`，所以 `src/backend/svdpi/bridge.cpp` 只在 SV 投递路径上物化 `std::string`，纯 C++ 用法不受影响。用户写 `meta.topic_name == "dev.tx"`，也可以 `std::string s{meta.topic_name}`；拷贝初始化的 `std::string s = meta.topic_name;` 编不过（`string_view` → `string` 的构造函数是 explicit）。代价是用户代码不能再用字符串聚合初始化 `Meta`。

`pubs` 表只登记*外部*（SV）发布，因为 SV 句柄手里只有一个 `pub_id`，必须解析回 `PubState`；C++ 的 `Publication` 自己持有状态，每帧都插进去只会让 `pubs` 无限增长。它单调增长（`pub_id` 不复用）；长时间运行的 SV 侧高频回归仍需要一个周期性清理策略。`external_subs` 表也是同样的取舍：它按 `sv_sid` 保存 SV 侧订阅者状态，让句柄查询能解析到计数器；退订只移出活跃集合，条目继续保留，句柄的可读性因此不变。

### 句柄生命期

`Publication` 是 `shared_ptr<detail::PubState>` 的可拷贝句柄。`Subscription` 则持有 `shared_ptr<detail::Subscriber>`；析构时它调用 `unsubscribe()`，注册仍活着时再调用 `Broker::remove_sub`。`Subscriber::removed` 让 `unsubscribe()` 保持幂等。SV 的 `shuttle_subscription` 保存 `sv_sid` 和 `active_` 标志；计数器经 `Broker::external_subs` 查询，所以退订后外部 `Subscriber` 仍然存活。它析构时不退订（SV 没有确定性析构）；SV 的 `shuttle_publication` 用 `pub_id` 镜像 `Publication` 的方法。“退订立即生效”是双向的：之后的帧不再选中该订阅者，已快照的帧把它跳过并记为 retired。

## 诊断：每个模块一个 simlog logger

broker 写出的每一行诊断都走 simlog：不用 `printf`，不用 `std::cout`，也不自己搭 sink。每行都要带仿真时间戳，才能与 trace 的其余部分（例如 `weave.task` 的行）对应先后顺序。svdpi 下还有一条更严格的要求：DPI 库自己的 `printf` 根本到不了 `simv -l`，那是宿主进程的属性，记在 [backends.md](backends.md) 里。

模块划分沿用 weave 的做法（那边的 `src/core/trace.hpp`）：每个模块一个函数内静态 logger，名字全在 `shuttle.` 前缀下。这样 `SIMLOG_LEVEL` 既能点名整棵树，也能收窄到单个模块。八个访问器只在 `include/shuttle/detail/trace.hpp` 里声明；它随包安装，因为 `Mailbox` / `Requester` 整个住在已安装的头文件里，而核心不该另存一份名字树。`detail/` 不算 API。SV 包的访问器在 `sv/shuttle/trace.svh`，覆盖 SV 里存在的模块：`trace_pub_()`、`trace_sub_()`、`trace_trigger_()`、`trace_mailbox_()`、`trace_requester_()`。`shuttle.broker`、`shuttle.dispatch`、`shuttle.svdpi` 只在 C++ 侧，没有任何名字定义两遍。

| logger | 覆盖范围 |
| --- | --- |
| `shuttle.broker` | 类型绑定、单目标投递 |
| `shuttle.sub` | 两侧的订阅生命周期：注册、退订、退订之后才到的投递 |
| `shuttle.dispatch` | 发布调度：投递单元、链尾交接、完成、记录的失败、带超时的等待 |
| `shuttle.pub` | 发布入口与 `Publication::wait`；SV 侧记录接受的帧和拒绝掉的 `publish_now` |
| `shuttle.trigger` | `after_any` 的竞争；SV 侧记录为永不触发的边沿创建的触发器 |
| `shuttle.svdpi` | 外部门面（`ext_*` / `pub_*`），即同一批操作的 SV 侧 |
| `shuttle.mailbox` | 队列溢出、收信超时、关闭——两侧同一个对象 |
| `shuttle.requester` | 请求发出、按应答分派、过期应答、已关闭的句柄、应答方注册——两侧 |

模块就是模块，与用什么语言写无关。simlog 每个名字只保留一个原生 logger，所以 `sv/shuttle/trace.svh` 里的 `new ("shuttle.pub")` 与 `src/publication.cpp` 里的 `simlog::get("shuttle.pub")` 拿到的是同一个 logger。SV 发布方的行与 C++ 入口的行按仿真顺序交错在同一条流里，一条 `SIMLOG_LEVEL` 规则因此同时收窄两侧。SV 的访问器与 C++ 一一同名对应。`shuttle.sub` 两侧都有写者：`Broker::register_sub` / `remove_sub` 只报一次注册，并在句柄上写明哪一半（`sv sid 3` 对 `cpp sub 2`）；退订后的投递由知道终态的那一侧打印（C++ 是 `Subscriber::removed`，SV 是注册表的 `retired_` 集合）。

```bash
SIMLOG_LEVEL='shuttle*=debug'              # 生命周期与失败诊断
SIMLOG_LEVEL='shuttle.dispatch=trace'      # 单个模块全量细节，其余停在 info
SIMLOG_LEVEL='shuttle.sub=trace'           # 两侧的订阅生命周期
```

一个事件只报一次。失败由负责该路径的模块报告，级别为 `error`：失败的 `wait_done`、被拒绝的 `publish_serial`、非法的 `subscribe`，以及把订阅投到帧用不了的入口。上层不再额外输出一行 `$error`。原本没有日志的路径才写 `debug`：reject 策略下的 `publish_now`、请求 topic 与应答 topic 同名的应答方。同一条规则也约束两侧的分工：SV 的订阅注册由 `shuttle_register_` 记录（`shuttle.sub`，`error`），所以 `src/backend/svdpi/facade.cpp` 里 `ext_sub` 的 catch 只把原因交给 last-error 通道，不再多写一行。注册成功由 broker 的 `register_sub` 记录（它已经把句柄写成 `sv sid N`）；`unsubscribe()` 同样不写日志，由 `Broker::remove_sub` 处理。测试通过标记不是诊断，仍用 `$display`。

级别约定与 weave 一致：`debug` 给出错或失败时才需要看的生命周期与诊断事件，`trace` 给热路径上的记账（逐帧投递、链尾交接、应答分派），`error` 给调用方自己察觉不到的失败。`error` 及更高级别压过默认的 `info`，出错的那一次不设 `SIMLOG_LEVEL` 也会把原因打出来。诊断不用 `$error` 之后，`tests/run-eda.sh` 把日志里带 `[error]` 行的运行判为失败，让这类缺陷和仿真器自己的错误计数一样显眼。`$fatal` 只留在运行无法继续的地方：编解码帧里的字符串长度超出缓冲区时中止解码，而不是读越界。spdlog 先查级别再格式化，级别关掉的 C++ 行只花一次级别检查，不分配内存。simlog 不是后端 API，后端唯一的门仍是 `src/backend/backend.hpp`。

## SV 包用尾下划线标出非公开的那一半

SV 的可见性修饰名不副实：`local` 成员在派生类里照样看得见，包内引用更是一路通行，DPI 边界连这层遮拦都没有，C++ 侧只按名字对符号。所以 SV 这一半沿用 weave 已经定下的规矩（`weave_pkg.sv`）：凡是不属于公开面的标识符都以一个下划线收尾，包括类数据成员、包级函数、任务、类、变量、typedef，以及两侧同名的 DPI 符号。好处很直接：读用户代码的人一眼能看出某个名字该不该碰；import/export 不需要 `c_name` 映射，因为两边声明本来就写成同一个符号；改名时漏掉一侧会直接链接失败，而不是悄悄绑到错的入口。不收下划线的是概念页里出现的东西：`shuttle_meta` 的字段、`SHUTTLE_*` localparam、接口方法名（`shuttle_invoke`、`shuttle_invoke_nb`、`shuttle_cleanup`）、公开类的方法，以及编解码类的 `encode` / `decode` 和 `shuttle_packer #(T, C)::unpack()`。

## 公开面的分层

依赖只向下指；`shuttle.hpp` 是伞头，它规定了什么算公开：

```
shuttle/types.hpp        NowPolicy
shuttle/exception.hpp    ShuttleError → PublishError / CapabilityError / TypeMismatchError /
                         TopicPatternError / DecodeError / MailboxClosed / MailboxOverflowError
shuttle/meta.hpp         Meta{topic_name, topic_seq, type_tag, stamp, corr_id}
shuttle/codec.hpp        Codec<T> 能力 / Writer / Reader（大端）+
                         SHUTTLE_REFLECT / SHUTTLE_REFLECT_DERIVED
shuttle/trigger.hpp      Trigger + after/after_all/after_any 工厂
shuttle/gate.hpp         Gate —— 与 Trigger 竞争的手动放行（header-only）
shuttle/publication.hpp  Publication（shared PubState 之上的句柄）
shuttle/subscription.hpp subscribe<T, C> / subscribe_bytes（blocking / nonblocking /
                         cleanup 重载）/ Subscription（拉入 detail/interface.hpp）
shuttle/publisher.hpp    Publisher<T, C>（拉入 detail/interface.hpp）
shuttle/mailbox.hpp      Mailbox<T> + mailbox<T, C> + OverflowPolicy —— 纯头文件，broker 零状态
shuttle/requester.hpp    Requester<TReq, TResp, CReq, CResp> / RequestHandle / serve —— 纯头文件，broker 零状态
shuttle/broker.hpp       只读 introspection（shuttle::broker::topic_info …）
shuttle.hpp              伞头
```

安装出来的 `include/shuttle/detail/` 里带 `interface.hpp`（公开模板需要的 broker 入口声明与类型操作表）、`trace.hpp`（simlog 模块 logger）与 `wait.hpp`（`detail::wait_wake`：mailbox、requester 与 `Publication::wait` 三处“等事件、可能带超时”的竞速共用它）。反射支持**不**在这里：`SHUTTLE_REFLECT` / `SHUTTLE_REFLECT_DERIVED` 是 `codec.hpp` 里的宏。`xmake.lua` 的头文件 glob 必须保持 `include/(shuttle/**.hpp)`：glob 收窄会把 `detail/interface.hpp` 从安装包里悄悄漏掉，用户一 include `publisher.hpp` 就编不过。
