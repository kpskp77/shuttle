# 发布与订阅 {#publishing-and-subscribing}

## 入口、策略与常量 {#entry-policy-constants}

- 一次注册 = 一个订阅者 = 一个入口。`shuttle_subscribe` 注册 blocking 入口（`shuttle_sink`，task）；`shuttle_subscribe_nb` 注册 nonblocking 入口（`shuttle_sink_nb`，function）；`shuttle_subscribe_with_cleanup` 注册带清理钩子的 blocking 入口（`shuttle_cleanup_sink`）。不要根据类实现了哪个接口来推断入口；要用声明入口的那个函数注册对象。同一个对象需要两种入口时，两个接口都实现，并注册两次：两个句柄、两个入口。
- SV 没有闭包。要把两种行为放进一个入口，就建两个对象；同一个对象既要 blocking 又要 nonblocking，就注册两次。

```systemverilog
// Callback entry selector (registration-time)
localparam int SHUTTLE_CAP_BLOCKING    = 1;
localparam int SHUTTLE_CAP_NONBLOCKING = 2;

// publish_now policy when a blocking target is met
localparam int SHUTTLE_NOW_REJECT = 0;  // fail: frame not published, error in last_error
localparam int SHUTTLE_NOW_SKIP   = 1;  // skip blocking targets; counted in skipped()
localparam int SHUTTLE_NOW_DEFER  = 2;  // default: hand to the topic's background serial chain

// Wait status
localparam int SHUTTLE_WAIT_OK        = 0;
localparam int SHUTTLE_WAIT_TIMEOUT   = 1;
localparam int SHUTTLE_WAIT_FAILED    = 2;  // subscriber failure (see first_error/last_error)
localparam int SHUTTLE_WAIT_CANCELLED = 3;  // frame revoked while the wait was parked
```

## 速览

- `shuttle_sink` / `shuttle_sink_nb` / `shuttle_cleanup_sink` 和 `shuttle_subscribe*` — 注册
  blocking、nonblocking 或带清理钩子的订阅者。
- `shuttle_subscription` — 注册句柄，提供 `id()` 和 `unsubscribe()`。
- `shuttle_publisher #(T)` — 带类型的发布者，支持 now、serial、ordered、unordered 和 reply
  路径。
- `shuttle_publication` — 一帧的完成、计数器、等待和撤销句柄。
- `shuttle_revoke_*`、`shuttle_wait_*`、`shuttle_quiesce_*` — 批量撤销与静默。

## 接口与注册

```systemverilog
interface class shuttle_sink;
  pure virtual task invoke(input byte payload[], input shuttle_meta meta);
endclass

interface class shuttle_sink_nb;
  pure virtual function void invoke_nb(input byte payload[], input shuttle_meta meta);
endclass

interface class shuttle_cleanup_sink extends shuttle_sink;
  pure virtual function void cleanup(input byte payload[], input shuttle_meta meta);
endclass

function automatic shuttle_subscription shuttle_subscribe(
    string topic, shuttle_sink cb, string type_tag);
function automatic shuttle_subscription shuttle_subscribe_nb(
    string topic, shuttle_sink_nb cb, string type_tag);
function automatic shuttle_subscription shuttle_subscribe_with_cleanup(
    string topic, shuttle_cleanup_sink cb, string type_tag);
```

`shuttle_subscribe(topic, cb, tag)` 注册 blocking 入口：回调实现 `task invoke(payload, meta)`，
可以消耗仿真时间，运行在后台链上。`shuttle_subscribe_nb(topic, cb, tag)` 注册 nonblocking
入口：回调实现 `function void invoke_nb(payload, meta)`，不能消耗时间，`publish_now` 也会内联
调用它。`shuttle_subscribe_with_cleanup(topic, cb, tag)` 注册带清理钩子的 blocking 入口：回调
实现 `task invoke` 和 `function void cleanup`，其中 `cleanup` 不得阻塞。一次注册只建立一个
入口；同一个对象同时需要 blocking 和 nonblocking 入口时，要注册两次。

### 类型标签与注册失败

每个注册入口都要求 `type_tag`。按类型过滤时传 `T::type_tag`（或 `$typename(T)`）；要匹配该
模式下的所有帧、不看 tag，就传 `"*"`（相当于 C++ 的 `subscribe_bytes`）。空 tag 会在 DPI 边界
被拒绝：注册失败、记一条 error 日志并返回 `null`；不存在静默通配符。具体 tag 还要和 topic 的
类型绑定校验，冲突由 C++ 侧报告，注册同样失败。

模式校验与 C++ 使用同一套规则：空模式、空段（多余的 `.`）、非通配段里嵌通配符，或者 `>` 不在
末段，都会记一条 error 并返回 `null`，不创建订阅者。注册失败返回 `null`，并在订阅 logger 上
写一条 `error` 级日志，具体原因就在这条日志里。成功注册的生命周期日志只由 broker 自己的注册
报告写一条，SV 包装层不再重复。

### Payload 与清理钩子

回调拿到原始 `byte payload[]`；用反射宏生成的 `T::unpack(payload)` 解包，也可以直接处理字节。
broker 从不会替 SV 接收方重新解释 payload 字节，因此 `"*"` 过滤器能收到任意 tag 的帧。

每次 SV 注册都会得到一个本地 SV id（`sid`），它同时也是 DPI 句柄。
`shuttle_subscription::unsubscribe()` 幂等；调用后注册表把这个 id 标为 retired。已经进入快照、
却在退订之后才到达的投递会被丢弃，并以 retired 回报给 C++，所以这一帧把它计为 `retired`，绝不
记为 `delivered`，也不产生失败。从未注册过的 id 属于错误。

`shuttle_subscribe_with_cleanup` 接收 `shuttle_cleanup_sink`：`cleanup` 在撤销方进程里运行，
位置在回调任务于下一个 weave 内阻塞点取消之前，收到的 `payload` 和 `meta` 与回调当时一致，
只在本次调用期间有效。它不能阻塞，必须幂等，还要释放 `invoke` 获取的资源。每个目标都能被撤销，
无论有没有钩子；钩子只规定清理在哪里运行。无论回调是否观察到 `SHUTTLE_WAIT_CANCELLED`，broker
都会把被撤销帧的目标结算为 `revoked`。没有 nonblocking 清理钩子。

## 元数据 {#metadata}

`shuttle_meta` 是 `shuttle::Meta` 的 SV 镜像：

```systemverilog
class shuttle_meta;
  string       topic_name;
  string       type_tag;
  longint      topic_seq;
  longint      stamp;      // simulation time at publish, femtoseconds
  int unsigned corr_id;    // publisher-assigned correlation id, 0 = uncorrelated

  function new(string topic_name, string type_tag, longint topic_seq, longint stamp,
               int unsigned corr_id = 0);
endclass
```

`stamp` 是发布时的 `weave_now()`，与 C++ 的 `weave::time_point` 是同一个时刻。`topic_name` 是具体 topic，绝不是订阅模式；`(topic_name, topic_seq)` 标识一帧；`type_tag` 是发布方的标签。每次投递都会给订阅者一份这个对象的副本。

在分发回调内部（`shuttle_sink::invoke` 或 `shuttle_sink_nb::invoke_nb`），辅助函数 `shuttle_frame_bytes_(output byte b[])` 把当前帧的 payload 取成动态字节数组。它只在分发函数体执行期间有效，依据是同一时刻只有一个活动进程的约定；不要从任意 SV 进程里调用它。带类型的消息回调通常改用自己的 `unpack(payload)`。

## 订阅句柄

```systemverilog
class shuttle_subscription;
  function int id();
  function void unsubscribe();
endclass
```

`shuttle_subscription` 由 `shuttle_subscribe*` 返回，`shuttle_mailbox #(T)` 也会持有它，以便
`close()` 退订。它没有 `valid()` 方法；检查句柄是否为 `null`。`id()` 返回这次注册的 SV id，在
诊断里也有用。`unsubscribe()` 是显式且幂等的，不等待在途投递。SV 对象被垃圾回收时不会自动
退订：要自行调用 `unsubscribe()`，或者让所属门面的 `close()` 代为执行。

## 发布者

```systemverilog
class shuttle_publisher #(type T = byte);
  function new(string topic);

  function shuttle_publication publish_now(T msg, int policy = SHUTTLE_NOW_DEFER);
  function shuttle_publication publish_serial(T msg, shuttle_trigger trig = null);
  function shuttle_publication publish_ordered(T msg, shuttle_trigger trig = null);
  function shuttle_publication publish_unordered(T msg, shuttle_trigger trig = null);
  function shuttle_publication reply(T msg, shuttle_meta request);

  function void set_retained(bit r);
endclass
```

`T` 必须遵循消息类约定：一个 `localparam string type_tag`，以及静态的
`pack_obj(ref byte q[$], input T o)`、`unpack_into(const ref byte b[], ref int pos, ref T o)`
和 `unpack(const ref byte b[])`（反射宏会生成这几项，并附带实例方法 `pack(output byte q[$])`
作为简写）。框架通过 `T::pack_obj` 打包，所以句柄类为 `null` 时不会解引用 `this`。

### 调度方法

`publish_now(msg, policy)` 只在发布者栈上同步运行 nonblocking 入口。策略为
`SHUTTLE_NOW_REJECT` 时，只要碰到 blocking 目标，调用就失败、返回 `null`，帧也不会发布（序号、
retained 和计数器都不变）。`SHUTTLE_NOW_SKIP` 把这些
blocking 目标从本帧目标集合里移除，计入 `skipped()`。默认的 `SHUTTLE_NOW_DEFER` 把它们交给
该 topic 的后台串行链；返回的句柄通过 `done()` / `wait_done()` 覆盖它们。句柄对整帧有效，
包含被推迟的目标。`now` 的失败只写 debug 行，因为 reject 是预期内的结果。

`publish_serial(msg, trig)` 在 topic 的串行 FIFO 链上排入一个后台帧；回调调用顺序就是加入
顺序（立即触发器下等于发布顺序）。blocking 和 nonblocking 入口都支持。
`publish_ordered(msg, trig)` 为每个目标订阅者启动一个后台任务；订阅者之间并发，
`(topic, subscriber)` 对内部保持 FIFO 顺序。两种入口都支持。
`publish_unordered(msg, trig)` 为每个目标订阅者启动一个独立的后台任务，并立即返回。它不加入
任何链，所以同一订阅者的单元可以重叠、以任意顺序完成；同一 topic 上，`unordered` 单元可能
越过 `serial`/`ordered` 帧，也可能被它们越过。两种入口都支持，触发器只控制这些单元自己的启动
时刻。

`publish_serial`、`publish_ordered` 和 `publish_unordered` 都不会挂起；传入触发器时，帧先等
`trig`。三者都在 DPI 调用没有返回正的 pub id 时返回 `null` 并记 error，具体原因就在这条日志里。

### 回复

`reply(msg, request)` 以 `request` 的应答身份发布到发布者的 topic：使用 `publish_now` 加
`SHUTTLE_NOW_SKIP`，并把 `request.corr_id` 写进应答帧的 `Meta::corr_id`。它只同步运行
nonblocking 入口，并在同步段结束后返回。这是 SV 侧唯一会设置关联 id 的发布路径；
`publish_now`、`publish_serial`、`publish_ordered` 和 `publish_unordered` 把它留为 0，普通
发布者不必处理关联 id。

请求帧已经被撤销时，`reply` 会扣下应答：不发布任何帧，写一条 debug 行，返回 `null`。发布失败
会写一条 error 并返回 `null`。应答 topic 上的 blocking 入口绝不是回复目标，会计入 `skipped()`。

### Retained 与失败

`set_retained(true)` 让 broker 锁存该 topic 的最新一帧；新的匹配订阅者在注册时收到它。
`set_retained(false)` 清除锁存。只有最新一帧会重放。SV blocking 入口通过后台仿真进程异步重放；
C++ 和 nonblocking 入口在注册调用内完成重放。retained 状态不影响序号，也不影响撤销。
`set_retained` 不挂起；topic 非法时经 DPI 记日志，没有返回值。

每次发布都发送 `T::type_tag`；空 tag 和 `"*"` 会在 DPI 边界被拒绝（通配符只属于订阅）。发布者
对象只保存 topic 字符串；帧的副本各自保存自己的 payload 拷贝。后台目标失败（回调异常，或者 SV
能发现的不可能解码）记录在返回的 `shuttle_publication` 上（`first_error()`、`failed` 计数器），
不会由发布调用返回。

## 发布句柄

```systemverilog
class shuttle_publication;
  function int id();
  function bit valid();
  function bit done();
  task wait_done(longint timeout_fs = 0);
  function int subscriber_count();
  function int finished();
  function int skipped();
  function int deferred();
  function int retired();
  function int revoked();
  function bit revoke();
  function bit revoke_requested();
  function string first_error();
endclass
```

`shuttle_publication` 对应 C++ 的 `Publication`，状态报告改成 SV 的方式。`id()` 返回数字帧 id；
无效句柄返回 `0`。null 或未发布的句柄令 `valid()` 为 `false`，完成后它仍为 true。
`done()` 表示 `finished() == subscriber_count()`；无效句柄返回 false。

### 计数器

`subscriber_count()` 是快照时的目标数，不含 skipped；`finished()` 是终态目标数（delivered 或
failed/retired/revoked）；无效句柄下两者都返回 0。`skipped()` 统计被 `NowPolicy::skip` 排除的
目标，`deferred()` 统计 `publish_now` 推迟给后台串行链的目标（过渡计数），`retired()` 统计快照
之后、回调开始之前退订的目标，`revoked()` 统计结算为 revoked 的目标。
`finished() = delivered + failed + retired + revoked`，被撤销目标同时计入 `finished()` 和
`revoked()`。`subscriber_count() + skipped()` 是快照时名字 ∩ 类型的完整目标集合。
`first_error()` 返回第一条订阅者失败的文本；没有失败或无效句柄返回空串。topic 和订阅者计数器
满足 `dropped = retired + skipped + failed + revoked`。

### 等待

`wait_done(timeout_fs)` 挂起，直到完成或截止；`0` 表示一直等。它没有返回状态：超时或失败写一条
`error` 级日志，带上 `first_error()`（没有订阅者文本时走 DPI 错误通道）；正常完成或取消完成只
写一条 `trace` 日志。内部收到的是 `SHUTTLE_WAIT_OK`（所有目标完成，可能带失败）、
`SHUTTLE_WAIT_TIMEOUT`、`SHUTTLE_WAIT_FAILED`（订阅者失败或内部错误）或
`SHUTTLE_WAIT_CANCELLED`（等待停在阻塞点期间帧被撤销）。取消不是错误，也不是失败，broker 会把
该目标结算为 revoked。`wait_done` 不抛异常，也不返回状态；需要分支时，在它返回后调用 `done()`，
再检查 `first_error()` 或计数器。

### 撤销

`revoke()` 不阻塞且幂等：本次调用新接受撤销时返回 `1`，帧已经终态、正在撤销或句柄无效时返回
`0`，从不等待。一旦接受过撤销，`revoke_requested()` 就锁存为 `1`，完成后仍为 true。

未开始的目标直接丢弃；运行中的目标先拿清理钩子，再到下一个 weave 内阻塞点取消。处于 weave 外
阻塞（普通 SV `#delay`、原生 `@` 等待）时取消保持生效，等回调到达下一个 weave 内阻塞点才落地；
如果回调不再进入阻塞点而是直接返回，broker 根据自己的状态把它结算为 `revoked`，它产生的答案会
被 `shuttle_publisher::reply` 扣下。`weave::shield` 保护段落永远不会被取消：回调在等它的代理时
在代理处被打断，段落自己在下面跑完。已经完成的目标保持 `delivered`。

## 批量操作

```systemverilog
function automatic int shuttle_revoke_topic(string pattern);
function automatic int shuttle_revoke_all();

task automatic shuttle_wait_topic(string pattern, longint timeout_fs = 0);
task automatic shuttle_wait_all(longint timeout_fs = 0);

task automatic shuttle_quiesce_topic(string pattern, longint timeout_fs = 0);
task automatic shuttle_quiesce_all(longint timeout_fs = 0);
```

### 撤销与等待

`shuttle_revoke_topic(pattern)` 和 `shuttle_revoke_all()` 不挂起，返回本次新推入撤销状态的在途
帧数，从不等待。`shuttle_revoke_topic` 使用订阅模式语法；模式畸形时返回 0，并在错误通道写一条
error。批量撤销语义与 C++ 相同：只作用于活动集合（不影响之后的发布、retained 值、序号和 topic
生命周期），先拷贝快照再撤销，返回值是幂等计数（对同一批帧再调一次返回 0）。

`shuttle_wait_topic(pattern, timeout_fs)` 和 `shuttle_wait_all(timeout_fs)` 挂起在调用时的
活动帧快照上，只等这份快照；之后发布的帧不在其中。`timeout_fs = 0` 一直等。超时或失败记一条
error；被撤销的帧仍然会完成并满足等待。失败不会汇总：需要 `first_error()` 时请保留
`shuttle_publication` 句柄。在投递回调里调用 `shuttle_wait_all` 属于自等待致命错误，因为快照
包含正在投递的帧；`shuttle_wait_topic` 只在模式覆盖当前具体 topic 时致命，等待无关 topic
合法。`shuttle_quiesce_*` 适用同一规则。

### 静默

`shuttle_quiesce_topic(pattern, timeout_fs)` 和 `shuttle_quiesce_all(timeout_fs)` 循环取新
快照，直到某一轮看到的匹配集合为空；从这次检查到返回之间没有阻塞点。超时会记一条 error。持续
发布能让无时限静默永远等下去；带时限的形式会在截止后返回并写一条 error。静默不取消也不撤销
任何帧。

## 失败

| 操作 | 失败 / 结果 |
|---|---|
| 注册（`shuttle_subscribe*`） | 模式非法、tag 为空或类型冲突时返回 `null` 并记 error；原因就在这条日志里。 |
| `publish_now` 配 `SHUTTLE_NOW_REJECT` | 遇到 blocking 目标时返回 `null`，帧不发布；只写 debug 行。 |
| `reply` 遇到已撤销请求 | 扣下应答，写 debug 行并返回 `null`。 |
| `publish_serial` / `publish_ordered` / `publish_unordered` | DPI 没有返回 pub id 时返回 `null` 并记 error。 |
| `wait_done` | 超时或失败记 `error`，正常或取消完成记 `trace`；不返回状态。 |
| `shuttle_wait_*` / `shuttle_quiesce_*` 超时 | 记 error；带时限的静默在截止后返回。 |

`error` 级日志标记调用方可能漏掉的失败：注册失败、`publish_serial` / `publish_ordered` / `publish_unordered` 失败、`wait_done` 超时/失败、批量等待或静默超时/失败、mailbox 解码或引用释放错误、对内置触发器调用 `fire()`。`debug`/`trace` 日志覆盖生命周期和热路径事件；用 `SIMLOG_LEVEL="shuttle*=debug"` 打开。

自等待（在投递回调里调用 `shuttle_wait_all` / `shuttle_quiesce_all`，或者模式覆盖当前 topic）会在第一个阻塞点之前诊断，并通过 `weave::fatal` 结束运行；没有 SV 状态能表示它。`shuttle_sink_nb::invoke_nb` 在 `publish_now` 内遇到阻塞点，发布方自己的进程会挂起，违反 nonblocking 入口的契约。被撤销帧的目标无论回调是否观察到取消，都会结算为 `revoked`；`SHUTTLE_WAIT_CANCELLED` 不是失败。

终态记账：`finished() = delivered + failed + retired + revoked`；订阅者级和 topic 级都满足 `dropped = retired + skipped + failed + revoked`。类型不匹配不算目标，不会出现在任何计数器里。诊断里的订阅者句柄，SV 写成 `sv sid N`，C++ 写成 `cpp sub N`。
