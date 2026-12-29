# 概念

## 执行模型 {#the-execution-model}

shuttle 的所有规则都来自一个前提：**仿真进程是协程，不是线程。** 任一时刻只有一个进程在运行，它一直执行到主动让出，中途不会切到别的进程。shuttle 只讨论 weave 管理的执行过程：weave 任务在显式的 weave 内阻塞点挂起；框架能观察和打断的挂起也只有这一类。任意 SV 代码还可以经由 weave 外阻塞让出仿真时间，例如普通的 `#delay`、`@` 或阻塞的外部调用；这期间仿真时间照走，但 weave 看不到阻塞点，也无法打断任务。日常写代码时，可以直接用这些推论：

- 回调让出之前，别的进程不会插进来运行；能打断回调的只有 weave 内阻塞点。broker 内部没有锁，订阅者代码也不需要锁。
- blocking 说的是本进程要等仿真时间，不是说线程停住了。回调里等待，只会停住它自己。
- `publish_now` 的同步段运行在发布者自己的栈上。发布者不会重入，在这里也不能到达阻塞点。

任务、时间、事件这些并发编排全部交给 weave。shuttle 不另行实现仿真时间，也没有调度器；仿真时间一律读 `weave::now()`。

### 等待与挂起

shuttle 不新增等待种类，也不新增调度规则。时间、取消或撤销只能打断 weave 内阻塞点；weave 外阻塞只会让出仿真时间，不算阻塞点。分类和相关术语——叶子等待、组合等待、任务上下文、无主等待——来自 [weave 的等待模型](https://kpskp77.github.io/weave/zh/concepts#等待类型与挂起位置的界定)，shuttle 不重复解释。

shuttle 用到的部分：

- publication、批量等待和叶子触发器的等待属于同步类。没有任务上下文也能等，但此时是无主等待，取消送不到这里。进了任务上下文，取消就以 `CancelledError` 到达。SV 回调任务在下一个 weave 内阻塞点被中断；DPI 等待桥接层在内部把这次取消记为 `SHUTTLE_WAIT_CANCELLED`，再把它重挂到回调任务上。
- `after_all` 和 `after_any` 在等待时创建各自的竞争任务，所以等待它们需要任务上下文；构造触发器不需要。
- blocking 订阅入口在后台投递任务里运行，所以它的等待有任务上下文。nonblocking 回调不等待，也不得在 `publish_now` 的同步段里到达阻塞点。
- 只能靠调用者自己完成的等待，会在等待调用处、进入第一次阻塞点之前被判为致命错误。例如：等待的帧排在当前任务自己的链后面；在投递回调里调用 `wait_all` / `quiesce_all`；`wait_topic` / `quiesce_topic` 的匹配范围覆盖了正在投递的帧。回调里等待一个无关 topic 是合法的。

调用一旦到达阻塞点，另一个进程就可能运行并检查调用方写过的全部共享状态。进入阻塞点之前，
先把这些状态保持一致。

各个 shuttle 成员的等待行为见 API 参考。

## 核心概念

### topic 和类型标签 {#topic-and-type-tag}

**topic** 是用点分隔的名字，比如 `uart0.tx`。发布方只能写具体名字；订阅方可以写 NATS 风格的通配 pattern，其中 `*` 匹配一段，`>` 匹配结尾的一段或多段，比如 `uart0.*`、`uart0.*.rx`、`uart0.>`。发布名或声明名里不能出现通配符。

每个 topic 只绑定一个**类型标签**，也就是只有一种数据类型；topic 第一次带着类型标签出现时完成绑定。C++ 构造 `Publisher<T, C>(topic)`，或在具体 topic 上注册带类型订阅，都在调用当时完成绑定；SV 构造 `shuttle_publisher #(T, C)`，或在具体 topic 上注册带类型订阅，也在构造或注册当时完成绑定。通配 pattern 上的带类型订阅只携带类型标签，不绑定 topic；SV 原始字节订阅没有类型标签。尚未绑定的 topic 收到第一次发布时，按这一帧的类型标签完成绑定，例如一次原始字节发布。发布者固定具体 topic 和类型标签；订阅者固定自己的类型标签，名字可以是具体 topic 或通配 pattern。原始字节订阅（C++ `subscribe_bytes`、SV 原始字节入口 `shuttle_subscribe_bytes*`）没有类型过滤，所有类型标签都匹配。字节订阅者收到的是帧的编码字节，不是 C++ 对象；带类型发布要投递给它，`T` 必须带编解码器。类型没有编解码器时，带类型的 C++ 订阅者仍可正常收到，但通配字节订阅要求匹配范围内每个带类型发布者的类型都带编解码器。跨语言投递要求两边使用相同的类型标签字符串。带值类型参数的入口都从对应的值类型取得类型标签；在 SV 侧，这个字符串来自注册表：内置标量用固定名字，反射类自动登记自己的类型标签，其他类型用 `` `shuttle_register_type `` 登记。重复登记成不同的类型标签会直接终止运行，因此一个类型不会出现两种拼写；未登记的类型按 `$typename(T)` 解析。可移植类型标签由反射或 `` `shuttle_register_type `` 提供。

以下情况属于绑定冲突，抛出 `TypeMismatchError`：声明 topic、构造该 topic 的发布者、向它发布，或在具体 topic 上注册订阅时用了与已绑定类型标签不同的类型标签；或者首次绑定的类型标签与已有的具体类型订阅相冲突（通配订阅不参与这项检查）。SV 发布者构造失败时会留下无效句柄：`valid()` 返回假，`last_error()` 给出原因。通配类型订阅的类型标签与帧不一致不算错误；它只是不成为这一帧的目标，收不到投递，也不计入计数器。原始字节订阅匹配所有类型标签，也从不声明类型绑定。

broker 不在帧与帧之间保存载荷。订阅者只收到目标快照已经包含它的帧；发布一旦固定目标集合，之后注册的订阅者不会补进这一帧。

### 帧

**帧**是一次发布产生的消息及其元数据。发布时创建一帧，同时固定 payload 和目标订阅者集合；`(topic_name, topic_seq)` 在两种语言之间唯一标识这一帧。

发布调用同时固定**目标集合**：订阅者的 pattern 必须命中具体 topic 名，类型过滤也必须命中帧的 `type_tag`，才算在集合里。原始字节订阅没有类型过滤，所有类型标签都算命中。类型不相交的订阅者不是目标，收不到这一帧，帧级和订阅者级的计数器也都不计入它。

每次投递都带一份 `Meta`（C++）或 `shuttle_meta`（SV），两边字段一致：

| 字段 | 含义 |
|---|---|
| `topic_name` | 实际发布的具体 topic。通配订阅收到的也是真名，不是 pattern |
| `type_tag` | 消息的类型标签 |
| `topic_seq` | 每个 topic 一个从 1 开始的计数器，由 broker 分配。两种语言和所有 publisher 共用同一条序列；`(topic_name, topic_seq)` 就是帧的身份 |
| `corr_id` | 帧头里的关联 id，0 表示无关联 |
| `stamp` | 发布时的仿真时间 |

### 订阅者和入口

**订阅者**就是一次注册的回调。每次注册恰好对应一个**入口**，注册那一刻就定死，运行时不能改：

| 入口 | C++ 注册 | SV 注册 | 能否到达阻塞点 |
|---|---|---|---|
| blocking | `subscribe<T, C>(pattern, cb)` | `shuttle_subscriber #(T)::sub(pattern, sink)` | 能 |
| nonblocking | `subscribe<T, C>(pattern, nb(cb))` | `shuttle_subscriber #(T)::sub_nb(pattern, sink_nb)` | 不能 |

最后一列约束的是阻塞点，不是仿真时间：blocking 入口可以到达阻塞点，nonblocking 入口不允许任何阻塞点；`weave::sleep(0)` 不推进仿真时间，仍然是阻塞点。

SV 的原始字节注册用 `shuttle_subscribe_bytes` 和 `shuttle_subscribe_bytes_nb`，没有类型过滤。

入口决定回调能在哪里运行：

- `publish_serial`、`publish_ordered` 和 `publish_unordered` 按注册时的入口调用。
- `publish_now` 只同步调用 nonblocking 入口，运行在发布者栈上；blocking 目标会先被排除在外，再按 `NowPolicy` 处理。

一次注册对应一个订阅者、一个入口。同一个对象需要两种行为，就注册两次：两个句柄、两套计数器，退订也分别处理。

一次注册持续到订阅者退订为止：C++ 调用 `Subscription::unsubscribe()`，SV 调用 `shuttle_subscription::unsubscribe()`。退订立即生效：在此之后，这个订阅者不再是任何发布的目标；已经进入快照、但回调还没开始的帧，对它记为 `retired`。退订不会等待已经在运行的回调。

`nb(fn)` 的约定是“这个回调绝不会到达阻塞点”，使用者自己保证；broker 不做运行时检查。nonblocking 回调如果在 `publish_now` 里到达阻塞点，停下的就是发布者所在的进程。

### 四种发布方式

`Publisher<T, C>`（C++）和 `shuttle_publisher #(T, C)`（SV）提供同样的四个发布方法。`T` 是消息的值类型，`C` 是编解码器：它规定值怎样变成字节，字节又怎样还原成值。C++ 的 `C` 默认是 `Codec<T>`：带可用编解码器的类型不用写这个参数，帧就能到达 SV 或字节订阅者；没有可用编解码器的类型仍可在 C++ 内部投递。SV 的 `C` 默认是 `T`，反射消息类自带编解码器，原生标量要显式写出，例如 `shuttle_publisher #(int, shuttle_codec_i32)`。不能修改源码的类用外部编解码器宏生成一个独立编解码器类，再把它写进 `C`。要换一种编码方式，两边都把另一个编解码器写进 `C`。类型标签属于值类型 `T`：C++ 取 `TypeTag<T>`，SV 用 `shuttle_type_tag #(T)::get()` 从 `T` 解析。方法名只表示**调度方式**；回调走哪个入口，由订阅者注册时决定：

| 方式 | 回调在哪里执行 | 顺序 | 句柄 |
|---|---|---|---|
| `publish_now(msg, policy)` | 在发布者栈上同步执行（仅 nonblocking 入口） | 严格 FIFO | 同步段结束后返回 |
| `publish_serial(msg, trig)` | 后台执行，每个 topic 一条串行链 | 每 topic FIFO，按入链顺序 | 立即返回 |
| `publish_ordered(msg, trig)` | 后台执行，每个目标订阅者一个任务 | 每 (topic, 订阅者) FIFO；订阅者之间并行 | 立即返回 |
| `publish_unordered(msg, trig)` | 后台执行，每个目标订阅者一个任务，不挂链 | 不保证 | 立即返回 |

**投递单元**是一个后台 weave 任务，负责投递一次发布的各个目标。`serial` 每帧建一个，排进该 topic 的串行链。`ordered` 和 `unordered` 都为每个目标订阅者各建一个；`ordered` 排进该 `(topic, 订阅者)` 串行链，`unordered` 不排链。`publish_now` 的同步段不创建投递单元；经 `NowPolicy::defer` 交出的目标会排进该 topic 的串行链，由投递单元执行。调度和撤销都以投递单元为单位。投递单元和任何仿真进程一样，也能在 weave 外阻塞点让出仿真时间，但 weave 看不到这种阻塞点，也无法打断它。只有停在 weave 内阻塞点上，撤销才能取消投递单元的任务；停在 weave 外阻塞点时，撤销打断不了回调，回调会一直运行到返回。目标仍会在回调返回后结算为 `revoked`；撤销调用本身不等待该回调。

一帧 `serial` 内，各目标的回调按注册顺序依次运行。`ordered` 和 `unordered` 为每个目标订阅者各建一个投递单元，所以同一帧发往不同订阅者的回调没有顺序保证；`ordered` 只保证同一订阅者的各个 `ordered` 帧沿其 `(topic, 订阅者)` 链排序。

四种方式都在调用时取一份**快照**：消息副本和目标订阅者集合在那一刻固定下来，之后再订阅或退订，都不会改变这一帧发给谁。退订仍然立刻生效：快照里的订阅者如果在回调执行前退订，这一帧对这个订阅者记为 `retired` 终态，而不是 `delivered`。

不同发布方式之间不保证顺序。同一 topic 上，一个 `ordered` 帧和一个 `serial` 帧可能互相超车；`unordered` 单元既可能重叠，也可能被这两类帧越过。

#### NowPolicy

`publish_now` 碰到 blocking 入口的订阅者时——它们不能在发布者栈上调用——按 `NowPolicy` 处理：

- `NowPolicy::defer`（默认）：交给该 topic 的后台串行链，返回的 `Publication` 会跟踪它们的完成。
- `NowPolicy::skip`：从本帧目标集合中去掉，计入 `skipped()`，也计入 `dropped()` 的 skipped 分量。
- `NowPolicy::reject`：抛 `CapabilityError`。帧根本不会发布，类型绑定和 seq 都不动。

#### Trigger

不传触发器或传默认构造的 `Trigger{}` 是**立即触发器**（`Trigger::immediate()`；SV 用 `shuttle_trigger::none()`）：它不附加等待条件，帧在发布调用内加入对应的链，不挂链的投递单元也在此时就绪。其他 `Trigger` 推迟后台发布（`serial`/`ordered`/`unordered`）的启动时刻；快照仍在发布调用时完成，所以触发器只决定什么时候开始，不决定发给谁，也不决定发什么。延迟的 `serial` 或 `ordered` 帧在等待期间不占用链，条件满足后才入链，因此延迟的 `publish_serial` 不会堵住同一 topic 后到的帧（这类帧的投递顺序看入链顺序，不看发布时间）。`unordered` 根本不入链；它的触发器只决定该单元自己的启动时间。

`Gate` 在条件之外提供手动放行：触发一次就立即放行该 gate 的所有待发帧；放行状态粘滞、广播且幂等。放行后的帧正常投递；只有撤销会让帧结算而不投递。撤销帧不会停掉底层条件。

### 类型标签和编解码器的选择

类型标签是消息类型的逻辑名字。编解码器负责把值写成字节，也负责从字节还原值。每个类型都有默认标签：C++ 的内置标量用固定名字，反射类型用类型名，其余类型回退到 `typeid(T).name()`；SV 从注册表取内置名和反射类名，未登记类型回退到 `$typename(T)`。内置类型和反射类型自带默认编解码器；只有类型没有可用编解码器，或者要换一种字节布局时，才需要自定义。解析规则和更多细节见[类型标签](api/typetag.md)和[编解码](api/codec.md)。

SV 的发布接口按值接收消息，在发布调用里就通过 `C::encode` 打包成字节。即使目标也在 SV，发布方仍然需要能 encode。C++ 的带类型目标之间直接传对象，只有目标里出现 SV 订阅者或字节订阅者时，发布方才需要打包。

| 场景 | 自定义类型标签？ | 编解码器要求 |
|---|---|---|
| C++ 发布 → C++ 带类型订阅、`mailbox<T>`、`Requester` / `serve` | 不需要，默认标签即可 | 不需要，对象直接传递 |
| SV 发布 → SV 带类型订阅或原始字节订阅 | 不需要，默认标签即可 | 发布方必须 encode；反射类自带编解码器，原生标量要显式指定。回调要还原成值时才需要 decode |
| C++ 发布 → SV 带类型订阅 | 两边标签必须相同；默认拼写对不上时才自定义 | 发布方必须 encode；SV 回调要还原成值时才需要 decode |
| C++ 发布 → 原始字节入口（SV `shuttle_subscribe_bytes`、C++ `subscribe_bytes` / `mailbox_bytes`） | 不需要，原始字节入口不按类型标签过滤 | 发布方必须 encode；接收方只读字节，不需要解码器 |
| SV 发布 → C++ 带类型订阅、`mailbox<T>` 或 `Requester` | 两边标签必须相同 | SV 发布方 encode，C++ 订阅方 decode；C++ 侧要提供该类型的编解码器 |
| SV 发布 → C++ 原始字节入口 | 不需要，原始字节入口不按类型标签过滤 | SV 发布方 encode；C++ 侧只读字节，不需要编解码器 |
| 同语言内把不同名字的类型归为同一标签，或需要稳定可移植的标签 | 需要 | 与类型标签无关 |
| 默认字节布局不合适，或类型没有可用编解码器 | 不需要改动 | 需要自定义编解码器 |

同一帧的各个目标独立结算：C++ 发布的帧不带编解码器也能到达带类型 C++ 订阅者；同一帧匹配到的 SV 或字节目标无法编码时按 `failed` 结算。失败细节见[类型标签](api/typetag.md)和[编解码](api/codec.md)。

### Publication：每一帧的投递结果都可查 {#publication-every-frame-is-accounted}

每个目标订阅者最终只会有五种终态之一，两种语言一致：

| 结果 | 含义 |
|---|---|
| `delivered` | 回调完整执行完 |
| `failed` | 回调抛异常 / 帧无法还原成消息 / 投递被取消 / 触发条件失败 |
| `retired` | 取快照之后、回调开始之前，订阅者退订了 |
| `revoked` | 撤销被接受时目标还没结束：尚未启动，或者回调已经启动但还没执行完 |
| `skipped` | 发布者策略决定不投递；只在 `NowPolicy::skip` 下出现 |

`deferred` 不是终态：`publish_now` 在 `NowPolicy::defer` 下把 blocking 目标交给后台链时，会先把它记为 deferred，之后它再结算为 `delivered`、`failed`、`retired` 或 `revoked`。

`Publication` 句柄把这些终态和临时的 deferred 计数都暴露出来，并保证三条不变式：`finished() ≤ subscriber_count()`，`done() ≡ finished() == subscriber_count()`，且 `subscriber_count() + skipped()` 等于本帧的完整目标集。一个订阅者失败，不会影响其他订阅者；所有目标都结束，也不代表每次投递都成功。

#### 计数器

计数器的名字对应上面这些结果。

- **帧级计数器**（`Publication`）：`subscriber_count()` 是快照时按名字 ∩ 类型确定的目标数，不含被 `skipped()` 排除的目标；`finished()` 统计已经结算为 `delivered`、`retired`、`failed` 或 `revoked` 的目标；`skipped()` 统计 `NowPolicy::skip` 排除的目标；`deferred()` 统计 `NowPolicy::defer` 交给后台链的目标；`retired()` 和 `revoked()` 是对应结局的分量；`done()` 表示 `finished() == subscriber_count()`。
- **订阅者级计数器**（`Subscription`）：`received()` 统计该订阅者结算为 `delivered` 的帧；`dropped()` 统计结算为 `retired`、`skipped`、`failed` 或 `revoked` 的帧；`revoked()` 是 `dropped()` 里的 `revoked` 分量。凡是名字 ∩ 类型目标集合包含该订阅者的帧，都计入 `received() + dropped()`。三个计数器退订后仍可读取。
- **主题级计数器**（`TopicInfo`）：`published` 是发布帧数；`delivered`、`retired`、`skipped`、`failed`、`revoked` 按结局统计目标；`dropped` 等于 `retired + skipped + failed + revoked`；`deferred` 统计交给后台链的投递数。

### 撤销一帧的语义

`unsubscribe()` 表示“这个订阅者退出”，`revoke()` 表示“这一帧不要送到”。两者针对的对象不同：撤销作用于 `Publication`，退订作用于订阅者；已经退订的目标即使被撤销扫到，仍记 `retired`，不记 `revoked`。

撤销不阻塞、可重复调用，只处理调用时仍在途的帧，不影响之后发布的帧。它尽力而为，不回滚：撤销生效时，回调可能已经改过应用状态。

关键在撤销被接受的时刻。当时目标还在排队或正在运行，最终都记 `revoked`，不管回调随后正常返回还是观察到取消。只有在撤销被接受前已经结束的目标才记 `delivered`。取消只在一个 weave 内阻塞点打断回调；weave 外阻塞和 `weave::shield` 区段都可能继续运行到结束，但目标仍记 `revoked`。

清理钩子属于订阅注册：注册订阅者时一并提供（C++ 用 `subscribe<T, C>(pattern, cb, on_cleanup)` 或 `subscribe_bytes(pattern, cb, on_cleanup)`，SV 用 `shuttle_sink_with_cleanup` / `shuttle_subscriber #(T)::sub_with_cleanup` 或 `shuttle_subscribe_bytes_with_cleanup`），它适用于该订阅者收到的每一帧。某个订阅者正是一帧的目标，且帧在它活跃时被撤销，钩子就运行一次；它在执行撤销的进程里同步运行，早于取消发出。钩子不能阻塞，必须幂等。钩子执行时，该目标的回调可能仍在运行：取消要等到下一个 weave 内阻塞点才生效，所以钩子必须允许回调继续使用这一帧。

SV 的清理钩子返回 `int`：0 表示成功，非 0 都是清理失败。清理钩子失败时，该目标记一条 `Failure` 并按 `failed` 结算；撤销本身不会因此取消。

批量撤销 `revoke_topic` / `revoke_all` 遵循同一规则：只把调用时仍在途的帧转入撤销，并返回本次新转入的数量。
