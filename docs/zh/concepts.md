# 概念

## 执行模型

shuttle 的所有规则都来自一个前提：**仿真进程是协程，不是线程。** 任一时刻只有一个进程在运行；只有到达显式的 weave 内阻塞点，它才会挂起，任何东西都不能抢占它。日常写代码时，可以直接用这些推论：

- 回调会一直跑到下一个阻塞点，中间不会被打断。broker 内部没有锁，订阅者代码也不需要锁。
- blocking 说的是本进程要等仿真时间，不是说线程停住了。回调里等待，只会冻住它自己。
- `publish_now` 的同步段运行在发布者自己的栈上。发布者不会重入，在这里也不能到达阻塞点。

任务、时间、事件这些并发编排全部交给 weave。shuttle 没有自己的时钟，也没有调度器；仿真时间一律读 `weave::now()`。

## 等待类型与挂起位置的界定

shuttle 沿用 weave 的等待模型，不新增等待种类。下面六个词按固定定义使用：

- **叶子等待**：只做一次内建等待的挂起调用，唤醒条件只有这个事件、可选的超时和取消。它不持有协议状态，也不持有任务生命周期状态。成员有 `Event::wait`、`Pulse::wait`、`Edge::wait`、`weave::sleep`、`weave::wait_until`。
- **组合等待**：唤醒条件由协议状态或别的任务生命周期构成，而不是一次内建等待的挂起调用。它持有这层高层状态，醒来后可能做状态迁移、取消或完成分派。组合等待分两类：
  - **同步类组合等待**：持有原语协议状态，经由 `Event::wait` 这类叶子等待停住。shuttle 的 publication、mailbox、requester 以及非任务 trigger 的等待都属于这一类。
  - **任务生命周期类组合等待**：持有任务完成状态，可能取消任务或等它落地。shuttle 只经 `after(const Task&)` 暴露 `Task::await` 这一种；没有任务上下文时直接致命。
- **任务上下文**：调用所在的仿真进程正在执行任务体，`current_task()` 有值。身份记在仿真进程上；任务体经 DPI export/import 嵌套出去再回来，身份仍然在。testbench 进程、`sc_main`、非任务 `SC_THREAD`、done 回调和 harness 都没有任务上下文。
- **weave 内阻塞**：进程停在 weave 唯一的阻塞点上，也就是后端等待端口。weave 掌握唤醒通道，也会给这次挂起记账：有任务上下文时记成任务等待节点，没有任务上下文时记成无主等待者。只有任务上下文会挂上取消通道。只有 weave 内阻塞才是阻塞点；回调的 **blocking 入口**属于另一条轴：它可能消耗仿真时间，只有真的在 weave 里等待时，才走到阻塞点。
- **weave 外阻塞**：进程没走到后端等待端口就停住了，例如普通 SV 的 `#delay` 或 `@`、DPI export 里的阻塞调用、第三方或外来阻塞调用。weave 看不见这次等待，取消也递不进去；取消要等进程到达下一个 weave 内阻塞点才落地。
- **无主等待**：在没有任务上下文的进程里发起的一次 weave 内等待。它没有可取消的任务句柄，只借 weave 的阻塞通道和可选的超时能力：有事件唤醒和超时两条通道，没有取消通道，也没有可取消的对象。无主等待说的是某次等待的实例，不是一类调用：所有叶子等待和同步类组合等待都能以无主方式发起，任务生命周期类组合等待在无任务上下文里直接致命。

blocking 订阅入口在后台投递任务里运行，所以它的等待都有任务上下文。nonblocking 回调不得在 `publish_now` 的同步段里到达阻塞点。

## 核心概念

### topic、pattern 和 type tag

**topic** 是用点分隔的名字，比如 `uart0.tx`。发布方只能写具体名字。订阅方可以写 NATS 风格的通配 **pattern**：两种通配符都必须独占一个完整段。`*` 匹配恰好一段，可以放在任意位置，也可以出现多次；`>` 只能放在最后一段，匹配其后的一个或多个非空段。比如 `uart0.*`、`uart.*.rx`、`uart.>`。发布名或声明名里带通配符，会抛 `TopicPatternError`。

每个 topic 在第一次声明时绑定一个 **type tag**。同一个 topic 换成另一个 tag 再声明，会抛 `TypeMismatchError`。C++ 侧的 tag 就是 `SHUTTLE_REFLECT` 给出的字符串；没写反射的类型退化为 `typeid(T).name()`，结果依赖编译器，只适合纯 C++ 的 topic。SV 侧用 `localparam type_tag` 或 `type_tag` 实参。跨语言投递要求两边一致。

### 订阅者和入口

**订阅者**就是一次注册的回调。每次注册恰好对应一个**入口**，注册那一刻就定死，运行时不能改：

| 入口 | C++ 注册 | SV 注册 | 能否消耗仿真时间 |
|---|---|---|---|
| blocking | `subscribe<T>(topic, cb)` | `shuttle_subscribe(topic, sink, tag)` | 能 |
| nonblocking | `subscribe<T>(topic, nb(cb))` | `shuttle_subscribe_nb(topic, sink_nb, tag)` | 不能（零延迟） |

SV 侧带 tag 的注册入口都要显式传 tag，只有 `shuttle_ref_*` 系列可以省略，省略时取 `$typename(T)`。空 tag 在任何入口都会被拒绝。传 `T::type_tag`（或者 `$typename(T)`）表示按类型过滤；传 `"*"` 表示不按 tag 过滤，这个注册会收到该 pattern 下的所有帧，效果等同于 C++ 的 `subscribe_bytes`。SV 发布时必须指定类型，所以 `""` 和 `"*"` 都不能用。C++ 的 tag 跟着注册类型走，只有按字节工作的接口（`subscribe_bytes`、`mailbox_bytes`）不需要 tag。

入口决定回调能在哪里运行：

- `publish_serial` 和 `publish_concurrent` 按注册时的入口调用。
- `publish_now` 只同步调用 nonblocking 入口，运行在发布者栈上；blocking 目标会先被分流，再按 `NowPolicy` 处理。

一次注册对应一个订阅者、一个入口。同一个对象需要两种行为，就注册两次：两个句柄、两套计数器，退订也分别进行。

`nb(fn)` 的约定是“这个回调绝不会阻塞”，由使用者自己保证，broker 不做运行时检查。nonblocking 回调如果在 `publish_now` 里到达阻塞点，停下的就是发布者所在的进程。

### 三种发布方式

`Publisher<T>`（C++）和 `shuttle_publisher #(T)`（SV）提供同样的三个发布方法。方法名只表示**调度方式**；回调走哪个入口，由订阅者注册时决定：

| 方式 | 回调在哪里执行 | 顺序 | 句柄 |
|---|---|---|---|
| `publish_now(msg, policy)` | 在发布者栈上同步执行（仅 nonblocking 入口） | 严格 FIFO | 同步段结束后返回 |
| `publish_serial(msg, trig)` | 后台执行，每个 topic 一条串行链 | 每 topic FIFO，按入链顺序 | 立即返回 |
| `publish_concurrent(msg, trig)` | 后台执行，每个订阅者一个任务 | 每 (topic, 订阅者) FIFO；订阅者之间并行 | 立即返回 |

三种方式都在调用时拍一份**快照**：报文拷贝和目标订阅者集合在那一刻固定下来，之后再订阅或退订，都不会改变这一帧发给谁。退订仍然立刻生效：快照里的订阅者如果在回调执行前退订，这一帧对它记为 `retired` 终态，而不是 `delivered`。

不同发布方式之间不保证顺序。同一 topic 上，一个 `concurrent` 帧和一个 `serial` 帧可能互相超车。

**自等待陷阱。** 在回调里向自己的 topic 发布，再对新帧调用 `wait()`，这样写本身就是死锁：新帧排在当前帧后面，而当前帧正等着新帧。shuttle 会在等待调用进入阻塞点之前诊断出这种情况，经 `weave::fatal` 结束运行。只发布、不等待（也就是转发）没有问题；需要等待时就换一个 topic，或者改用 `Mailbox`。下面的批量等待同样遵循这条规则：回调里的 `wait_all()` 总会包含正在投递的帧；`wait_topic()` 只有在 pattern 命中该帧时才会出问题。

### NowPolicy

`publish_now` 碰到 blocking 入口的订阅者时——它们不能在发布者栈上调用——按 `NowPolicy` 处理：

- `NowPolicy::defer`（默认）：交给该 topic 的后台串行链，返回的 `Publication` 会跟踪它们的完成。
- `NowPolicy::skip`：从本帧目标集合中去掉，计入 `skipped()`，也计入 `dropped()` 的 skipped 分量。
- `NowPolicy::reject`：抛 `CapabilityError`。帧根本不会发布，类型绑定、seq 和 retained 快照都不动。

### Publication：每一帧的投递结果都可查

每个目标订阅者只会有六种结果中的一种，两种语言一致。其中五种是终态；`deferred` 只是临时的调度结果，之后会归到前五种：

| 结果 | 含义 |
|---|---|
| `delivered` | 回调完整执行完 |
| `failed` | 回调抛异常 / 帧无法还原成消息 / 投递被取消 / 触发条件失败 |
| `retired` | 取快照之后、回调开始之前，订阅者退订了 |
| `revoked` | 撤销被接受时目标还没结束：尚未启动，或者回调已经启动但还没跑完 |
| `skipped` | 发布者策略决定不投递；只在 `NowPolicy::skip` 下出现 |
| `deferred` | 不是终态：`publish_now` 在 `NowPolicy::defer` 下把它交给后台串行链，之后会变成 `delivered`、`failed`、`retired` 或 `revoked` |

`Publication` 句柄把这些结果都暴露成计数器，并保证三条不变式：`finished() ≤ subscriber_count()`，`done() ≡ finished() == subscriber_count()`，且 `subscriber_count() + skipped()` 等于本帧的完整目标集。一个订阅者失败，不会影响其他订阅者。`result()` 等所有目标结束后，重新抛出第一个失败。`wait()` 返回只说明计数器已经到位；下结论前先看 `failures()`（C++）或 `first_error()`（SV）。

### 撤销一帧的语义

`unsubscribe()` 的意思是“这个订阅者退出”，`revoke()` 的意思是“这一帧不要送到”。两者互不干扰：撤销针对 `Publication`，退订针对 `Subscriber`。一个已经退订的订阅者即使被撤销扫到，记的仍是 `retired`，不是 `revoked`。

撤销不阻塞，可以重复调用。帧已经结束或已经在撤销，返回 false。它对各个目标的影响取决于调用发生时目标在哪里：

| 目标当时 | 发生什么 | 记作 |
|---|---|---|
| 排队中，尚未启动 | 不再调用；链尾照常释放 | `revoked` |
| 停在 weave 内阻塞点 | 在该点被打断：C++ 抛 `CancelledError`，SV 返回 `SHUTTLE_WAIT_CANCELLED` | `revoked` |
| 处于 weave 外阻塞（普通 SV 的 `#delay`、外部或第三方阻塞调用），或者已经走过最后一个阻塞点 | 先把这一段跑完；之后到达 weave 内阻塞点时仍会抛取消 | `revoked` |
| 已经结束 | 不受影响 | `delivered` |

**撤销优先于完成。** 中间两行遵循同一条规则：撤销被接受时目标还在回调里，那么无论回调接下来做什么——正常返回、吞掉 `CancelledError`，还是看到清理钩子的副作用后提前退出——都记 `revoked`。提前退出正是清理钩子鼓励的配合方式，因此这算撤销，不算完成。`delivered` 只表示“在撤销被接受之前就已经结束”；两种语言都不提供让回调声称相反结果的 API。

撤销尽力而为，但不回滚。撤销生效时，回调可能已经取走队列元素、写过 scoreboard、驱动过 SV 信号。`revoked` 只说明这一帧被撤回，不说明副作用被撤销。至于撤销之后要不要重试、怎么保证幂等，仍由使用方自己决定。

撤销够不到的地方：

- **受 shield 保护的段落。** `weave::shield(inner)` 返回一个代理。回调在等这个代理时被撤销，取消在代理这次等待处打断回调，`inner` 继续执行并跑完。这是 weave 提供的不可打断段落。
- **weave 外阻塞。** DPI export 里的阻塞调用、SV 的 `#delay` 或 `@`、第三方或 HLS 阻塞调用。这属于 weave 外阻塞，不是阻塞点；取消保持有效，等回调到达下一个 weave 内阻塞点才落地。
- **回调在等的工作。** `Task::await` 不会把取消传给被等待的任务，子任务会继续运行。要让取消在回调自己的帧里继续向下传，得用 `TaskGroup` 或已经取消的 `gather` 主动级联。
- **拒绝取消的回调。** 捕获 `CancelledError` 后返回是合法行为；读了钩子副作用后提前退出也一样。回调继续运行，目标仍记 `revoked`。

清理钩子是配合撤销的另一半。它属于注册（`subscribe_with_cleanup<T>(topic, cb, on_cleanup)`、`shuttle_subscribe_with_cleanup`），因此静态可知，只执行一次，并且只有 blocking 入口能带——nonblocking 回调没有阻塞点可供取消落地。撤销方进程会在取消之前同步调用它，传入帧的 payload 和 `Meta`。它只在目标处于 active 状态时触发，也就是撤销发生时还没结束的目标。因此钩子不能阻塞，必须幂等，还要允许自己的回调仍在运行。钩子在取消前执行，可能已经释放了帧的资源，而受 shield 保护的段落还在使用它们。两者都需要时，就把职责分开：钩子清 shield 外面的东西，段落管里面的东西；或者让钩子的释放只作为提示。应答方可以带同一个钩子（C++ 的 `serve_with_cleanup`、SV 的 `shuttle_serve::with_cleanup`）。被撤销的请求永远不会得到应答：撤销之后才计算出来的回执会被应答适配器丢掉。

`revoke_topic(pattern)` 和 `revoke_all()` 只作用于调用时还在途的帧，不会影响之后发布的帧，也不影响 retained 值。它们返回本次新进入撤销状态的帧数，重复调用返回 0，并且都不等待。`revoke_requested()` 记录这一帧是否接受过撤销，状态会一直锁存；`revoked()` 给出被撤销的目标数。

### 帧标识与 Meta

每次投递都带一份 `Meta`（C++）或 `shuttle_meta`（SV），两边内容一致：

| 字段 | 含义 |
|---|---|
| `topic_name` | 实际发布的具体 topic。通配订阅收到的也是真名，不是 pattern |
| `type_tag` | 消息类型 tag |
| `topic_seq` | 每个 topic 一个从 1 开始的计数器，由 broker 分配。两种语言和所有 publisher 共用同一条序列；`(topic_name, topic_seq)` 就是帧的身份 |
| `corr_id` | 关联 id，由 `Requester` 分配，应答方回显。0 表示无关联。它放在帧头里，payload 不用加字段 |
| `stamp` | 发布时的仿真时间，取自 `weave::now()`。C++ 侧类型是 `weave::time_point`，可以直接和 `weave::now()` 比较或相减；SV 侧是同一时刻的 `longint` 飞秒数 |

### retained topic

`set_retained(true)` 让 broker 为每个 topic 锁存最新一帧。新订阅者在注册时立刻收到重放：C++ 和 SV nonblocking 入口在注册调用内同步重放，SV blocking 入口在后台仿真进程里异步重放。只有最新一帧，没有历史，也没有 QoS 等级。

### Mailbox

**Mailbox** 是有队列的订阅：用来“等下一帧”，而不是“每来一帧都执行回调”。它注册的是 nonblocking 入口，内部回调只把帧拷进队列，所以 `publish_now` 可以同步把帧填进 mailbox。Mailbox 仍然是普通订阅者：计入 `subscriber_count()`，会收到 retained 重放，也支持通配 pattern。

有界 mailbox（`SubOptions{max_pending, overflow}`）必须选择 `drop_oldest`、`drop_newest` 或 `reject`。构造时会拒绝 `block`，因为投递回调绝不能阻塞。溢出记账和订阅记账分开：`overflowed()` 统计已经进队又被丢掉的帧，`Subscription::dropped()` 统计根本没送到订阅者的帧。

### Requester / serve

请求/应答是一层语法糖，底下还是同一组原语：一个请求 topic、一个应答 topic，`corr_id` 放在帧头。`Requester` 分配 `corr_id`，订阅应答 topic，再按 id 把应答分派到各个 `Call` 的队列。`serve` 订阅请求 topic，调用 handler，并把返回值连回显的 id 一起发出去。请求 topic 和应答 topic 必须不同：应答方在请求回调里发应答，如果两边共用一个 topic，串行链必然死锁。

`wait_all(timeout)` 假设每个目标订阅者恰好应答一次（`n = subscriber_count()`）。应答方可能不回复时，改用 `wait_for(n, timeout)` 或 `recv(timeout)`。

### Trigger

`Trigger` 推迟后台发布（`serial`/`concurrent`）的启动时间。快照仍在发布调用时完成，所以 trigger 只决定什么时候开始，不决定发给谁，也不决定发什么。等待期间，帧不占用 topic 的链；条件满足后才入链。因此延迟的 `publish_serial` 不会堵住同一 topic 后到的帧（这类帧的投递顺序看入链顺序，不看发布时间）。

`Gate`（`gate.hpp`）在条件之外再加手动放行。`shuttle::Gate gate(shuttle::after(10_us))` 生成 trigger，用这个 trigger 发布后，`gate.fire()` 会让这些帧立刻启动，不管条件是否成立。放行状态是粘滞的（同一个 gate 上后到的帧直接启动），也是广播的（一次 `fire()` 放行该 gate 上所有等待中的帧），并且幂等。被放行的帧正常投递；只有 `Publication::revoke()` 会让一帧结算而不投递。Gate 不保存 broker 状态，只是把 `weave::Event` 和原来的条件放在一起等待。和 `after_any` 一样，它需要在任务上下文里构造。帧被撤销后，条件本身还在运行：撤销只结算帧，不会停掉可能永远不会满足的条件。

## 术语表

| 术语 | 定义 |
|---|---|
| topic | 用点分隔的消息名；发布侧写具体名，订阅侧可以写通配 pattern |
| pattern | 带通配符的订阅名：`*` 匹配一段，`>` 匹配结尾任意段 |
| type tag | 把 topic 绑定到某个消息类型的字符串；来自 `SHUTTLE_REFLECT`（没有反射时退化为 `typeid` 名）或 SV 的 `type_tag` |
| frame | 一次发布的报文加上它的 `Meta`，用 `(topic_name, topic_seq)` 标识 |
| subscriber | 一次注册的回调；一次注册对应一个订阅者 |
| entry | 回调的能力类别：blocking 或 nonblocking，注册时定死 |
| target set | 按名字和类型匹配出、属于本帧的订阅者集合，快照时定死 |
| snapshot | 报文拷贝和目标集合，在发布调用时锁定 |
| chain | 待投递帧的 FIFO：`serial` 每 topic 一条，`concurrent` 每订阅者一条 |
| outcome | 一个目标的投递结果：delivered / failed / retired / revoked / skipped，或者临时的 deferred |
| publication | 一帧的完成句柄和计数器 |
| retained | 每个 topic 锁存最新一帧，订阅时重放 |
| mailbox | 自带队列（有界或无界）的 nonblocking 订阅者 |
| corr_id | 帧头里的关联 id，也是请求/应答的分派键 |
| backend | `svdpi`（跨语言，跑在仿真器下）或 `systemc`（纯 C++） |
| 阻塞点 | 停在后端等待端口上的 weave 内阻塞（叶子等待或组合等待）；只有 weave 内阻塞才是阻塞点 |
| 叶子等待 | 只做一次内建等待，唤醒条件只有该事件、可选的超时和取消：Event、Pulse、Edge、sleep 或 wait_until |
| 同步类组合等待 | 协议状态加叶子等待；可作无主等待，没有取消通道 |
| 任务生命周期类组合等待 | 持有任务完成状态，经由阻塞点停住，例如 `Task::await`；没有任务上下文时致命 |
| 任务上下文 | 正在执行 weave 任务体的进程，`current_task()` 有值；只有任务上下文的等待会收到取消 |
| weave 外阻塞 | 后端等待之外花掉的时间（`#delay`、`@`、阻塞的外部调用）；不是阻塞点 |
| 无主等待 | 没有任务上下文时发起的叶子等待或同步类组合等待，没有取消通道，也没有可取消的对象 |

## 该选哪个原语

| 你想要 | 用 |
|---|---|
| 立即投递，跑在调用者栈上，绝不进入阻塞点 | `publish_now` + nonblocking 订阅者 |
| 混合订阅者的有序投递 | `publish_serial` |
| 并行投递，慢订阅者不拖累别人 | `publish_concurrent` |
| 条件满足后再投递 | 任一后台方式 + `Trigger` |
| 在进程里等到 N 帧 | `Mailbox` |
| 带超时的问答 | `Requester` + `serve` |
| 迟到者也能拿到最新值 | retained topic |
| 旁观一个 topic，不关心类型 | `subscribe_bytes`，或 SV 的 `"*"`（订阅和邮箱都行） |
