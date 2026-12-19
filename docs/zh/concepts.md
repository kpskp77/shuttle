# 概念

## 执行模型

shuttle 的所有规则都来自一个前提：**仿真进程是协程，不是线程。** 任一时刻只有一个进程在运行，它一直执行到主动让出，中途不会切到别的进程。shuttle 的规则只覆盖 weave 管理的执行：这类任务在显式的 weave 内阻塞点挂起，框架能观察到、也能打断的挂起也只有这种。任意 SV 代码还可以经由 weave 外阻塞让出仿真时间，例如普通的 `#delay`、`@` 或阻塞的外部调用；这期间仿真时间照走，但 weave 看不到阻塞点，也无法打断任务。日常写代码时，可以直接用这些推论：

- 回调让出之前，别的进程不会插进来运行；能打断回调的位置只有 weave 内阻塞点。broker 内部没有锁，订阅者代码也不需要锁。
- blocking 说的是本进程要等仿真时间，不是说线程停住了。回调里等待，只会冻住它自己。
- `publish_now` 的同步段运行在发布者自己的栈上。发布者不会重入，在这里也不能到达阻塞点。

任务、时间、事件这些并发编排全部交给 weave。shuttle 不另行实现仿真时间，也没有调度器；仿真时间一律读 `weave::now()`。

## 等待类型与挂起位置的界定

shuttle 原样沿用 weave 的等待模型，不新增等待种类。叶子等待、组合等待（同步类与任务生命周期类）、任务上下文、weave 内阻塞与 weave 外阻塞，以及无主等待的定义都在 [weave 的概念页](https://kpskp77.github.io/weave/zh/concepts#等待类型与挂起位置的界定)。

shuttle 的 publication、mailbox、requester 以及非任务 trigger 的等待属于同步类组合等待。`Task::await` 是 shuttle 唯一暴露的任务生命周期类组合等待，经 `after(const Task&)` 调用；没有任务上下文时直接致命。blocking 订阅入口在后台投递任务里运行，所以它的等待都有任务上下文；nonblocking 回调不得在 `publish_now` 的同步段里到达阻塞点。各个 shuttle 成员属于哪类等待，见 API 参考。

## 核心概念

### topic 和 type tag

**topic** 是用点分隔的名字，比如 `uart0.tx`。发布方只能写具体名字；订阅方可以写 NATS 风格的通配 pattern，其中 `*` 匹配一段，`>` 匹配结尾的一段或多段。发布名或声明名里不能出现通配符。

每个 topic 在第一次声明时绑定一个 **type tag**，用来表示发布到该 topic 的消息类型。换用另一个 tag 声明或订阅会冲突并被拒绝；带类型的订阅者不会收到其他类型的消息。跨语言投递要求两边使用相同的 tag 字符串。

### 帧

**帧**是一次发布产生的消息及其元数据。发布时创建一帧，同时固定 payload 和目标订阅者集合；`(topic_name, topic_seq)` 在两种语言之间唯一标识这一帧。

### 订阅者和入口

**订阅者**就是一次注册的回调。每次注册恰好对应一个**入口**，注册那一刻就定死，运行时不能改：

| 入口 | C++ 注册 | SV 注册 | 能否消耗仿真时间 |
|---|---|---|---|
| blocking | `subscribe<T>(topic, cb)` | `shuttle_subscribe(topic, sink, tag)` | 能 |
| nonblocking | `subscribe<T>(topic, nb(cb))` | `shuttle_subscribe_nb(topic, sink_nb, tag)` | 不能（零延迟） |

入口决定回调能在哪里运行：

- `publish_serial`、`publish_ordered` 和 `publish_unordered` 按注册时的入口调用。
- `publish_now` 只同步调用 nonblocking 入口，运行在发布者栈上；blocking 目标会先被分流，再按 `NowPolicy` 处理。

一次注册对应一个订阅者、一个入口。同一个对象需要两种行为，就注册两次：两个句柄、两套计数器，退订也分别进行。

一次注册持续到订阅者退订为止：C++ 调用 `Subscription::unsubscribe()`，SV 调用 `shuttle_subscription::unsubscribe()`。退订立即生效：之后的发布不再以这个订阅者为目标；已经进入快照、但回调还没开始的帧，对它记为 `retired`。退订不会等待已经在运行的回调。

`nb(fn)` 的约定是“这个回调绝不会阻塞”，由使用者自己保证，broker 不做运行时检查。nonblocking 回调如果在 `publish_now` 里到达阻塞点，停下的就是发布者所在的进程。

### 四种发布方式

`Publisher<T>`（C++）和 `shuttle_publisher #(T)`（SV）提供同样的四个发布方法。方法名只表示**调度方式**；回调走哪个入口，由订阅者注册时决定：

| 方式 | 回调在哪里执行 | 顺序 | 句柄 |
|---|---|---|---|
| `publish_now(msg, policy)` | 在发布者栈上同步执行（仅 nonblocking 入口） | 严格 FIFO | 同步段结束后返回 |
| `publish_serial(msg, trig)` | 后台执行，每个 topic 一条串行链 | 每 topic FIFO，按入链顺序 | 立即返回 |
| `publish_ordered(msg, trig)` | 后台执行，每个订阅者一个任务 | 每 (topic, 订阅者) FIFO；订阅者之间并行 | 立即返回 |
| `publish_unordered(msg, trig)` | 后台执行，每个目标一个任务，不挂链 | 不保证 | 立即返回 |

四种方式都在调用时拍一份**快照**：报文拷贝和目标订阅者集合在那一刻固定下来，之后再订阅或退订，都不会改变这一帧发给谁。退订仍然立刻生效：快照里的订阅者如果在回调执行前退订，这一帧对它记为 `retired` 终态，而不是 `delivered`。

不同发布方式之间不保证顺序。同一 topic 上，一个 `ordered` 帧和一个 `serial` 帧可能互相超车；`unordered` 单元既可能重叠，也可能被这两类帧越过。

#### NowPolicy

`publish_now` 碰到 blocking 入口的订阅者时——它们不能在发布者栈上调用——按 `NowPolicy` 处理：

- `NowPolicy::defer`（默认）：交给该 topic 的后台串行链，返回的 `Publication` 会跟踪它们的完成。
- `NowPolicy::skip`：从本帧目标集合中去掉，计入 `skipped()`，也计入 `dropped()` 的 skipped 分量。
- `NowPolicy::reject`：抛 `CapabilityError`。帧根本不会发布，类型绑定、seq 和 retained 快照都不动。

### Publication：每一帧的投递结果都可查

每个目标订阅者最终只会有五种终态之一，两种语言一致：

| 结果 | 含义 |
|---|---|
| `delivered` | 回调完整执行完 |
| `failed` | 回调抛异常 / 帧无法还原成消息 / 投递被取消 / 触发条件失败 |
| `retired` | 取快照之后、回调开始之前，订阅者退订了 |
| `revoked` | 撤销被接受时目标还没结束：尚未启动，或者回调已经启动但还没跑完 |
| `skipped` | 发布者策略决定不投递；只在 `NowPolicy::skip` 下出现 |

`deferred` 不是终态：`publish_now` 在 `NowPolicy::defer` 下把 blocking 目标交给后台链时，会先把它记为 deferred，之后它再结算为 `delivered`、`failed`、`retired` 或 `revoked`。

`Publication` 句柄把这些终态和临时的 deferred 计数都暴露出来，并保证三条不变式：`finished() ≤ subscriber_count()`，`done() ≡ finished() == subscriber_count()`，且 `subscriber_count() + skipped()` 等于本帧的完整目标集。一个订阅者失败，不会影响其他订阅者；所有目标都结束，也不代表每次投递都成功。

### 撤销一帧的语义

`unsubscribe()` 表示“这个订阅者退出”，`revoke()` 表示“这一帧不要送到”。两者针对的对象不同：撤销作用于 `Publication`，退订作用于订阅者；已经退订的目标即使被撤销扫到，仍记 `retired`，不记 `revoked`。

撤销不阻塞、可重复调用，只处理调用时仍在途的帧，不影响之后发布的帧或 retained 值。它尽力而为，不回滚：撤销生效时，回调可能已经改过应用状态。

关键在撤销被接受的时刻。当时目标还在排队或正在运行，最终都记 `revoked`，不管回调随后正常返回还是观察到取消。只有在撤销被接受前已经结束的目标才记 `delivered`。取消只在一个 weave 内阻塞点打断回调；处于 weave 外阻塞或 shield 保护的段落可能继续跑完，但目标仍记 `revoked`。

清理钩子是订阅注册的一部分：注册订阅者时一起提供（C++ 用 `subscribe_with_cleanup<T>`，SV 用 `shuttle_cleanup_sink` / `shuttle_subscribe_with_cleanup`），作用于这个订阅者收到的每一帧。某个目标处于活动状态时，如果有帧针对它被撤销，撤销方会在发出取消之前调用钩子一次。钩子不能阻塞，必须幂等。钩子执行时，被撤销的回调可能还没有停下，因为取消只在一个 weave 内阻塞点落地；钩子必须容忍回调继续使用帧。

批量撤销 `revoke_topic` / `revoke_all` 遵循同一规则：只把调用时仍在途的帧转入撤销，并返回本次新转入的数量。

### 帧标识与 Meta

每次投递都带一份 `Meta`（C++）或 `shuttle_meta`（SV），两边字段一致：

| 字段 | 含义 |
|---|---|
| `topic_name` | 实际发布的具体 topic。通配订阅收到的也是真名，不是 pattern |
| `type_tag` | 消息类型 tag |
| `topic_seq` | 每个 topic 一个从 1 开始的计数器，由 broker 分配。两种语言和所有 publisher 共用同一条序列；`(topic_name, topic_seq)` 就是帧的身份 |
| `corr_id` | 请求/应答的关联 id，0 表示无关联；它放在帧头里，payload 不用加字段 |
| `stamp` | 发布时的仿真时间 |

### retained topic

`set_retained(true)` 让 broker 为每个 topic 锁存最新一帧。新订阅者在注册时会收到这份 retained 帧。broker 只保留最新一帧，没有历史，也没有 QoS 等级。

### Mailbox

**Mailbox** 是有队列的订阅：用来“等下一帧”，而不是“每来一帧都执行回调”。它注册的是 nonblocking 入口，内部回调只把帧拷进队列，所以 `publish_now` 可以同步把帧填进 mailbox。Mailbox 仍然是普通订阅者：计入 `subscriber_count()`，会收到 retained 重放，也支持通配 pattern。

有界 mailbox 要选择溢出策略：丢弃最旧帧、丢弃最新帧或拒绝新帧。它不接受阻塞式策略，因为投递回调绝不能阻塞。队列溢出和订阅层丢帧分开计数。

### Requester 与应答

请求/应答是一层语法糖，底下还是同一组原语：一个请求 topic、一个应答 topic，`corr_id` 放在帧头。`Requester` 分配 `corr_id`，订阅应答 topic，再按 id 把应答分派到各个 `Call` 的队列。应答方一侧，C++ 的 `serve` 订阅请求 topic，调用 handler，并把返回值连回显的 id 一起发出去；SV 注册普通 sink，在回调里用 `shuttle_publisher::reply` 应答，由它回显 id。请求 topic 和应答 topic 必须不同：应答方在请求回调里发应答，如果两边共用一个 topic，串行链必然死锁。

一个请求可以有多个目标订阅者。约定每个目标回应一次；如果允许某些目标沉默，调用方就要限定自己等待的回包数量。

### Trigger

`Trigger` 推迟后台发布（`serial`/`ordered`/`unordered`）的启动时刻。快照仍在发布调用时完成，所以触发器只决定什么时候开始，不决定发给谁，也不决定发什么。延迟的 `serial` 或 `ordered` 帧在等待期间不占用链，条件满足后才入链，因此延迟的 `publish_serial` 不会堵住同一 topic 后到的帧（这类帧的投递顺序看入链顺序，不看发布时间）。`unordered` 根本不入链；它的触发器只决定该单元自己的启动时间。

`Gate` 在条件之外提供手动放行：触发一次就立即放行该 gate 的所有待发帧；放行状态粘滞、广播且幂等。放行后的帧正常投递；只有撤销会让帧结算而不投递。撤销帧不会停掉底层条件。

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
| chain | 待投递帧的 FIFO：`serial` 每 topic 一条，`ordered` 每订阅者一条；`unordered` 不用链 |
| outcome | 一个目标的终态：delivered / failed / retired / revoked / skipped |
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
| 并行投递，慢订阅者不拖累别人 | `publish_ordered` |
| 回调彼此独立，不要求顺序 | `publish_unordered` |
| 条件满足后再投递 | 任一后台方式 + `Trigger` |
| 在进程里等到 N 帧 | `Mailbox` |
| 带超时的问答 | `Requester` + `serve` |
| 迟到者也能拿到最新值 | retained topic |
| 旁观一个 topic，不关心类型 | `subscribe_bytes`，或 SV 的 `"*"`（订阅和邮箱都行） |
