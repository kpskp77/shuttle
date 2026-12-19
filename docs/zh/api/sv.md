# SystemVerilog API

SV 侧的公开接口都在包 `sv/shuttle/shuttle_pkg.sv` 里，编译时依赖 `weave_pkg` 和 `simlog_pkg`，用 `import shuttle_pkg::*;` 引入。消息反射宏在 `sv/shuttle/reflect.svh`，在包之后、编译单元作用域里包含。包定义了下文所述的公开类、接口和函数；以 `_` 结尾的标识符是内部辅助项，本页不再列出。

SV 侧没有异常。返回句柄的构造函数或工厂用 `null` 报告失败，或者返回一个 `valid()` 为 false 的对象；如果类有 `last_error()`，失败原因就从那里读取。其余失败写入 simlog trace，等待则通过 `ok == 0` 输出或 `SHUTTLE_WAIT_*` 状态报告超时和失败。`shuttle_c_last_error_()` 是 DPI 错误通道，供那些没有 `last_error()` 的立即返回入口使用。

## 约定 {#conventions}

### 时间与超时

所有 SV 超时都是 `longint ..._fs` 参数，单位为飞秒，这是整个仿真统一的单位；`0` 表示一直等。构建时间界用 `weave_ns` / `weave_us` / `weave_ms` / `weave_s`，不要写裸整数字面量去赌某个 timescale；读当前时间用 `weave_now()`。包自己的 timeunit/timeprecision 是 `1ps/1ps`，时间值过边界时仍然一律用飞秒。

### 入口与调度术语

- 一次注册 = 一个订阅者 = 一个入口。`shuttle_subscribe` 注册 blocking 入口（`shuttle_sink`，task）；`shuttle_subscribe_nb` 注册 nonblocking 入口（`shuttle_sink_nb`，function）；`shuttle_subscribe_with_cleanup` 注册带清理钩子的 blocking 入口（`shuttle_cleanup_sink`）。不要根据类实现了哪个接口来推断入口；要用声明入口的那个函数注册对象。同一个对象需要两种入口时，两个接口都实现，并注册两次：两个句柄、两个入口。
- `publish_now` 只在发布者栈上同步调用 nonblocking 入口；blocking 目标交给策略处理，默认 `SHUTTLE_NOW_DEFER`，另外可选 `SHUTTLE_NOW_SKIP` 或 `SHUTTLE_NOW_REJECT`。`publish_serial` / `publish_ordered` / `publish_unordered` 按注册时的入口调用。
- SV 没有闭包。要把两种行为放进一个入口，就建两个对象；同一个对象既要 blocking 又要 nonblocking，就注册两次。
- topic 模式沿用 C++ 的 NATS 语法。通配符只属于订阅模式；畸形模式或者发布名称里带通配符，都会被 DPI 层拒绝，报成失败调用或 trace 错误。

### 共享常量

```systemverilog
// Entry capability (mirrors C++ Capability)
localparam int SHUTTLE_CAP_BLOCKING    = 1;
localparam int SHUTTLE_CAP_NONBLOCKING = 2;

// publish_now policy when a blocking target is met
localparam int SHUTTLE_NOW_REJECT = 0;  // fail: frame not published, error in last_error
localparam int SHUTTLE_NOW_SKIP   = 1;  // skip blocking targets; counted in skipped()
localparam int SHUTTLE_NOW_DEFER  = 2;  // default: hand to the topic's background serial chain

// Trigger kinds
localparam int SHUTTLE_TRIG_NONE  = 0;  // immediate
localparam int SHUTTLE_TRIG_DELAY = 1;  // trig_arg = delay in femtoseconds
localparam int SHUTTLE_TRIG_PUB   = 2;  // trig_arg = pub_id of another publication
localparam int SHUTTLE_TRIG_EDGE  = 3;  // trig_name = weave_edge name; trig_arg = fires to wait
localparam int SHUTTLE_TRIG_SV    = 4;  // trig_arg = SV-side trigger registry id

// Wait status
localparam int SHUTTLE_WAIT_OK        = 0;
localparam int SHUTTLE_WAIT_TIMEOUT   = 1;
localparam int SHUTTLE_WAIT_FAILED    = 2;  // subscriber failure (see first_error/last_error)
localparam int SHUTTLE_WAIT_CANCELLED = 3;  // frame revoked while the wait was parked

// Mailbox overflow policy (mirrors shuttle::OverflowPolicy)
localparam int SHUTTLE_OVERFLOW_DROP_OLDEST = 0;
localparam int SHUTTLE_OVERFLOW_DROP_NEWEST = 1;
```

`SHUTTLE_OVERFLOW_BLOCK` 和 `SHUTTLE_OVERFLOW_REJECT` 在 SV 侧没有对应项：投递回调不能阻塞，SV 也没有异常可以用来拒绝。

### 元数据与 payload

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

## 发布与订阅 {#publishing-and-subscribing}

### 接口与注册

```systemverilog
interface class shuttle_sink;
  pure virtual task invoke(input byte payload[], input shuttle_meta meta);
endclass

interface class shuttle_sink_nb;
  pure virtual function void invoke_nb(input byte payload[], input shuttle_meta meta);
endclass

interface class shuttle_cleanup_sink extends shuttle_sink;
  pure virtual task invoke(input byte payload[], input shuttle_meta meta);
  pure virtual function void cleanup(input byte payload[], input shuttle_meta meta);
endclass

function automatic shuttle_subscription shuttle_subscribe(
    string topic, shuttle_sink cb, string type_tag);
function automatic shuttle_subscription shuttle_subscribe_nb(
    string topic, shuttle_sink_nb cb, string type_tag);
function automatic shuttle_subscription shuttle_subscribe_with_cleanup(
    string topic, shuttle_cleanup_sink cb, string type_tag);
```

| 入口函数 | 入口 | 回调形态 | 能否消耗时间 |
|---|---|---|---|
| `shuttle_subscribe(topic, cb, tag)` | blocking | `task invoke(payload, meta)` | 能；运行在后台链上 |
| `shuttle_subscribe_nb(topic, cb, tag)` | nonblocking | `function void invoke_nb(payload, meta)` | 不能；`publish_now` 也会内联调用它 |
| `shuttle_subscribe_with_cleanup(topic, cb, tag)` | blocking + cleanup | `task invoke` + `function void cleanup` | 能；cleanup 不得阻塞 |

- **每个注册入口都要求 `type_tag`。** 按类型过滤时传 `T::type_tag`（或 `$typename(T)`）；要匹配该模式下的所有帧、不看 tag，就传 `"*"`（相当于 C++ 的 `subscribe_bytes`）。空 tag 会在 DPI 边界被拒绝：注册失败、记一条 error 日志并返回 `null`；不存在静默通配符。具体 tag 还要和 topic 的类型绑定校验，冲突由 C++ 侧报告，注册同样失败。
- **模式校验**与 C++ 用同一套规则：空模式、空段（多余的 `.`）、非通配段里嵌通配符，或者 `>` 不在末段，都会记一条 error 并返回 `null`，不创建订阅者。
- **注册失败**返回 `null`，并在订阅 logger 上写一条 `error` 级日志；具体原因可以通过 `shuttle_c_last_error_()` 读取。成功注册的生命周期日志只由 broker 自己的注册报告写一条，SV 包装层不再重复。
- **带类型的 payload。** 回调拿到的是原始 `byte payload[]`；用反射宏生成的 `T::unpack(payload)` 解包，也可以直接处理字节。broker 从不会替 SV 接收方重新解释 payload 字节，因此 `"*"` 过滤器能收到任意 tag 的帧。
- **退订与退休。** 每次 SV 注册都会得到一个本地 SV id（`sid`），它同时也是 DPI 句柄。`shuttle_subscription::unsubscribe()` 幂等；调用后注册表把这个 id 标为 retired。已经进入快照、却在退订之后才到达的投递会被丢弃，并以 retired 回报给 C++，所以这一帧把它计为 `retired`，绝不记为 `delivered`，也不产生失败。从未注册过的 id 属于错误。
- **清理钩子。** `shuttle_subscribe_with_cleanup` 接收 `shuttle_cleanup_sink`：`cleanup` 在撤销方进程里运行，位置在回调任务于下一个 weave 内阻塞点取消之前，收到的 `payload` 和 `meta` 与回调当时一致，只在本次调用期间有效。它不能阻塞，必须幂等，还要释放 `invoke` 获取的资源。每个目标都能被撤销，无论有没有钩子；钩子只规定清理在哪里运行。无论回调是否观察到 `SHUTTLE_WAIT_CANCELLED`，broker 都会把被撤销帧的目标结算为 `revoked`。没有 nonblocking 清理钩子。

### 订阅句柄

```systemverilog
class shuttle_subscription;
  function int id();
  function void unsubscribe();
endclass
```

`shuttle_subscription` 由 `shuttle_subscribe*` 返回，`shuttle_mailbox`、`shuttle_serve`、`shuttle_requester` 和 `shuttle_ref_subscription` 也会持有它。它没有 `valid()` 方法；检查句柄是否为 `null`。`id()` 返回这次注册的 SV id（在诊断里也有用）。`unsubscribe()` 是显式且幂等的，不等待在途投递。SV 对象被垃圾回收时不会自动退订——要自行调用 `unsubscribe()`，或者让所属门面的 `close()` 代为执行。

### 发布者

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

`T` 必须遵循消息类约定：一个 `localparam string type_tag` 和一个 `function void pack(output byte q[$])`（反射宏会生成这两项，以及 `unpack` 和嵌套编解码接口）。`publish_now` / `publish_serial` / `publish_ordered` / `publish_unordered` 与 C++ 的四种方式一一对应；方法名本身就表示调度方式，没有额外的模式参数。

| 方法 | 挂起 | 立即返回 | 失败报告 |
|---|---|---|---|
| `publish_now(msg, policy)` | 同步段不进入阻塞点；被跳过或推迟的 blocking 目标按策略处理 | 同步的 nonblocking 段结束后返回 | 返回 `null`；`now` 只写 debug 行，因为 reject 是预期内的结果 |
| `publish_serial(msg, trig)` | 否 | 是；帧先等 `trig` | 返回 `null` 并记 error |
| `publish_ordered(msg, trig)` | 否 | 是；每个目标一个后台任务 | 返回 `null` 并记 error |
| `publish_unordered(msg, trig)` | 否 | 是；每个目标一个独立后台任务 | 返回 `null` 并记 error |
| `reply(msg, request)` | 否 | 同步的 nonblocking 段结束后返回 | 返回 `null` 并记 error |
| `set_retained(bit r)` | 否 | 是 | topic 非法时经 DPI 记日志；没有返回值 |

- **`publish_now`** 只在发布者栈上同步运行 nonblocking 入口。策略为 `SHUTTLE_NOW_REJECT` 时，只要碰到 blocking 目标，调用就失败、返回 `null`，帧也不会发布（序号、retained 和计数器都不变；原因在 `shuttle_c_last_error_()` 里）。`SHUTTLE_NOW_SKIP` 把这些 blocking 目标从本帧目标集合里移除，计入 `skipped()`。默认的 `SHUTTLE_NOW_DEFER` 把它们交给该 topic 的后台串行链；返回的句柄通过 `done()` / `wait_done()` 覆盖它们。句柄对整帧有效，包含被推迟的目标。
- **`publish_serial`** 在 topic 的串行 FIFO 链上排入一个后台帧；回调调用顺序就是加入顺序（立即触发器下等于发布顺序）。blocking 和 nonblocking 入口都支持。
- **`publish_ordered`** 为每个目标订阅者启动一个后台任务；订阅者之间并发，`(topic, subscriber)` 对内部保持 FIFO 顺序。两种入口都支持。
- **`publish_unordered`** 为每个目标订阅者启动一个独立的后台任务，并立即返回。它不加入任何链，所以同一订阅者的单元可以重叠、以任意顺序完成；同一 topic 上，`unordered` 单元可能越过 `serial`/`ordered` 帧，也可能被它们越过。两种入口都支持，触发器只控制这些单元自己的启动时刻。
- **`reply(msg, request)`** 以 `request` 的应答身份发布到发布者的 topic：使用 `publish_now` 加 `SHUTTLE_NOW_SKIP`，并把 `request.corr_id` 写进应答帧的 `Meta::corr_id`。这是 SV 侧唯一会设置关联 id 的发布路径；`publish_now` / `publish_serial` / `publish_ordered` / `publish_unordered` 把它留为 0，普通发布者不必处理关联 id。应答 topic 上的 blocking 入口绝不是回复目标，会计入 `skipped()`。
- **`publish_*` 失败**指的是 DPI 调用没有返回正的 pub id，原因在 `shuttle_c_last_error_()`。后台目标失败（回调异常，或者 SV 能发现的不可能解码）记录在返回的 `shuttle_publication` 上（`first_error()`、`failed` 计数器），不会由发布调用返回。
- **Retained。** `set_retained(true)` 让 broker 锁存该 topic 的最新一帧；新的匹配订阅者在注册时收到它。`set_retained(false)` 清除锁存。只有最新一帧会重放。SV blocking 入口通过后台仿真进程异步重放；C++ 和 nonblocking 入口在注册调用内完成重放。retained 状态不影响序号，也不影响撤销。
- **`T::type_tag`** 每次发布都会发送；空 tag 和 `"*"` 会在 DPI 边界被拒绝（通配符只属于订阅）。发布者对象只保存 topic 字符串；帧的副本各自保存自己的 payload 拷贝。

### 发布句柄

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

下表与 C++ `Publication` 对应，只是状态处理方式改成 SV 的：

| 成员 | 挂起 | 结果 / 失败 |
|---|---|---|
| `id()` | 否 | 数字帧 id；无效句柄返回 `0` |
| `valid()` | 否 | null 或未发布的句柄返回 `false`；完成后仍为 true |
| `done()` | 否 | `finished() == subscriber_count()`；无效句柄返回 false |
| `wait_done(timeout_fs = 0)` | 是，直到完成或截止 | 没有返回状态；有错误就记日志（超时/失败写 `error`，正常或被取消的完成写 `trace`），然后返回。`0` = 一直等。返回后要区分 `FAILED` 和 `OK`，请检查 `first_error()` / 计数器。 |
| `subscriber_count()` | 否 | 快照时的目标数，不含 skipped；无效句柄返回 0 |
| `finished()` | 否 | 终态目标数（delivered 或 failed/retired/revoked）；无效句柄返回 0 |
| `skipped()` | 否 | 被 `NowPolicy::skip` 排除的目标数；无效句柄返回 0 |
| `deferred()` | 否 | `publish_now` 推迟给后台串行链的目标数；过渡计数 |
| `retired()` | 否 | 快照后、回调开始前退订的目标数；计入 `finished()` |
| `revoked()` | 否 | 撤销成功的目标数；计入 `finished()` |
| `revoke()` | 否 | 本次调用新接受撤销返回 `1`；已经终态、正在撤销或无效返回 `0`；从不等待 |
| `revoke_requested()` | 否 | 一旦接受过撤销就锁存为 `1`，完成后仍为 true |
| `first_error()` | 否 | 第一条订阅者失败的文本；没有失败或无效句柄返回空串 |

- **`wait_done` 状态映射。** 内部收到的是 `SHUTTLE_WAIT_OK`（所有目标完成，可能带失败）、`SHUTTLE_WAIT_TIMEOUT`、`SHUTTLE_WAIT_FAILED`（订阅者失败或内部错误）或 `SHUTTLE_WAIT_CANCELLED`（等待停在阻塞点期间帧被撤销）。超时或失败写一条 `error` 级日志，带上 `first_error()`（没有订阅者文本时走 DPI 错误通道）。被取消的等待只写一条 `trace` 日志：它不是错误，也不是失败，broker 会把该目标结算为 revoked。`wait_done` 不抛异常，也不返回状态；需要分支时，在它返回后调用 `done()`，再检查 `first_error()` / 计数器。
- **撤销。** `revoke()` 不阻塞且幂等，和 C++ 一致：未开始的目标直接丢弃，运行中的目标先拿清理钩子，再到下一个 weave 内阻塞点取消。处于 weave 外阻塞（普通 SV `#delay`、原生 `@` 等待）时取消保持生效，等回调到达下一个 weave 内阻塞点才落地；如果回调不再进入阻塞点而是直接返回，broker 根据自己的状态把它结算为 `revoked`，它产生的答案会被 `shuttle_serve` 适配器压住。`weave::shield` 保护段落永远不会被取消：回调在等它的代理时在代理处被打断，段落自己在下面跑完。已经完成的目标保持 `delivered`。
- **计数器。** `finished() = delivered + failed + retired + revoked`，被撤销目标同时计入 `finished()` 和 `revoked()`。`subscriber_count() + skipped()` 是快照时名字 ∩ 类型的完整目标集合。topic 和订阅者计数器满足 `dropped = retired + skipped + failed + revoked`。

### 批量操作

```systemverilog
function automatic int shuttle_revoke_topic(string pattern);
function automatic int shuttle_revoke_all();

task automatic shuttle_wait_topic(string pattern, longint timeout_fs = 0);
task automatic shuttle_wait_all(longint timeout_fs = 0);

task automatic shuttle_quiesce_topic(string pattern, longint timeout_fs = 0);
task automatic shuttle_quiesce_all(longint timeout_fs = 0);
```

| 调用 | 挂起 | 返回 | 失败 / 日志 |
|---|---|---|---|
| `shuttle_revoke_topic(pattern)` | 否 | 本次新推入撤销状态的在途帧数 | 模式无效返回 0（写错误通道）；不等待 |
| `shuttle_revoke_all()` | 否 | 本次新撤销的帧数 | 不等待 |
| `shuttle_wait_topic(pattern, timeout_fs)` | 是，等待调用时的快照 | `void` | 超时/失败记 error；`timeout_fs = 0` 一直等；被撤销的帧会满足等待 |
| `shuttle_wait_all(timeout_fs)` | 是，等待调用时的快照 | `void` | 同上 |
| `shuttle_quiesce_topic(pattern, timeout_fs)` | 是，循环取新快照 | `void` | 超时记 error；某一轮找不到匹配的活动帧才返回 |
| `shuttle_quiesce_all(timeout_fs)` | 是，循环取新快照 | `void` | 同上 |

- **批量撤销语义**与 C++ 相同：只作用于活动集合（不影响之后的发布、retained 值、序号和 topic 生命周期），先拷贝快照再撤销，返回值是幂等计数（对同一批帧再调一次返回 0）。`shuttle_revoke_topic` 使用订阅模式语法；模式畸形时返回 0 并写一条 error。
- **批量等待**在调用时给活动帧拍快照，只等这份快照；停在阻塞点期间发布的帧不在其中。失败不会汇总——需要 `first_error()` 时请保留 `shuttle_publication` 句柄。被撤销的帧仍然会完成并满足等待。在投递回调里调用 `shuttle_wait_all` 属于自等待致命错误（快照包含正在投递的帧）；`shuttle_wait_topic` 只在模式覆盖当前具体 topic 时致命，等待无关 topic 合法。`shuttle_quiesce_*` 适用同一规则。
- **静默**循环取新快照，直到某一轮看到的匹配集合为空；从这次检查到返回之间没有阻塞点。持续发布的系统能让无时限静默永远等下去；带时限的形式会在截止后返回并写一条 error。静默不取消也不撤销任何帧。

## 延迟触发 {#triggers}

### 触发器类

```systemverilog
class shuttle_trigger;
  int     kind_ = SHUTTLE_TRIG_SV;
  longint arg_  = 0;
  string  edge_name_ = "";

  static function shuttle_trigger none();
  static function shuttle_trigger after_delay(longint fs);
  static function shuttle_trigger after_pub(shuttle_publication h);
  static function shuttle_trigger after_edge(weave_edge e);

  virtual task wait_ready();     // override point for an SV-side condition
  task wait_release();           // internal: called by the DPI export
  function void fire();
  function bit fired();
  function void drop();
  function int publish_id();

  static function shuttle_trigger from_id_(int id); // internal
endclass
```

| 成员 | 挂起 | 契约 |
|---|---|---|
| `shuttle_trigger::none()` | 否 | 立即触发器（`kind = SHUTTLE_TRIG_NONE`）；帧马上开始。 |
| `after_delay(fs)` | 否（分发时等待） | 经过 `fs` 飞秒仿真时间后开始。 |
| `after_pub(h)` | 否（分发时等待） | 发布 `h` 完成后开始（成功或失败都算完成）。`h` 必须有效；构造时捕获 `id()`。 |
| `after_edge(e)` | 否（分发时等边） | 名为 `weave_edge` 的边触发后开始。只有边名称跨边界，C++ 在 weave 的边表里解析它。这是边沿语义，不是锁存：等待建立之前的 fire 会丢失，要等下一次 fire。单次 fire 时 C++ 会把 `arg_ = 0` 夹到 1；需要计数条件时用 watch 包装类的 `after(n)`。边为 null 或无效时记 error。 |
| `new()`（无参） | 否 | **SV 侧条件**（默认 `kind_ = SHUTTLE_TRIG_SV`），基类实现是经 `fire()` 手动释放。子类可以覆写 `wait_ready()`。 |
| `wait_ready()` | 是（在帧的投递进程里） | SV 侧条件的完整扩展点：直接写设计需要的等待（`repeat (3) @(posedge vif.clk);`、`@(vif.valid);`）。它按需运行在这一帧自己的投递进程里；不会预先启动后台检查器，也不会为每条边加 DPI。 |
| `wait_release()` | 是 | 内部/为导出而公开：让 `wait_ready()` 和手动释放竞争，并丢掉输的一方。用户代码不要调用。 |
| `fire()` | 否 | SV 侧触发器的手动释放：置位粘性的 `fired_` 标志，唤醒当前和以后等待这个对象的所有帧。幂等。对内置触发器（delay/pub/edge）调用会记 error 并什么都不做。走正常投递，不撤销。 |
| `fired()` | 否 | `fire()` 是否已经锁存这个触发器；一旦为真，晚到的等待会立即返回。 |
| `drop()` | 否 | 移除这个对象的注册表项。之后创建的帧会等一个失效 id，并报告触发器失败；已经在途的等待不受影响。可选用，用来限制长运行期间的注册表大小。 |
| `publish_id()` | 否 | 内部/公开访问器：首次发布时分配并返回 SV 对象注册表 id。只有 id 跨 DPI 边界，对象及其全部状态都留在 SV 侧。 |

- **SV 侧条件与 `fire()`。** 默认构造的 `shuttle_trigger` 或者它的子类把等待放在 SV 侧；只有注册表 id 放在 `arg_` 里。`fire()` 表示“条件现在成立”，走正常投递；它不是 `revoke()`（后者不投递，直接把帧结算掉）。`wait_release()` 让覆写的等待和手动释放并行等待，所以 `fire()` 能及时放弃覆写中的等待（哪怕是原生 `@`）。
- **内置与 SV 侧。** `after_delay`、`after_pub` 和 `after_edge` 是由 C++/weave 求值的内置类型；`new()`/子类属于 SV 侧类型。`fire()` 只对 SV 侧类型有效。watch 宏创建的 `shuttle_trigger` 对象也是 SV 侧条件。
- **先取快照。** 与 C++ 相同，触发器只推迟帧的后台开始；payload 拷贝和目标集合在发布时就固定。等待中的触发器不占住 topic 串行链，帧释放后才加入链。一个触发器可以被多个帧共享，每个帧独立等待同一个对象/条件；`fire()` 放行所有帧。

### 接口边沿 watch 包装类

`@(posedge vif.clk)` 是过程代码，`always` 只能出现在模块或接口作用域里，因此包提供三个宏，生成持有接口句柄并提供 `after(n)` 触发器工厂的包装类：

```systemverilog
`shuttle_edge_watch_class(uart_clk_watch, uart_if, clk)       // any change (both edges)
`shuttle_posedge_watch_class(uart_pos_watch, uart_if, clk)    // posedge
`shuttle_negedge_watch_class(uart_neg_watch, uart_if, clk)    // negedge

// Generated wrapper:
//   class NAME;
//     function new(virtual IF vif);
//     function shuttle_trigger after(int n = 1);
//   endclass
//   class _NAME_trigger_ extends shuttle_trigger; // wait_ready(): repeat(n) @(...)

uart_pos_watch w = new(vif);             // once, where the agent is built
pub.publish_serial(tx, w.after());       // one posedge
pub.publish_serial(tx, w.after(3));      // three posedges
```

- 两个生成的类并排放在包或编译单元作用域里；触发器类先产出，因为包装类的 `after()` 要引用它。
- `after(n)` 返回一个新的 `shuttle_trigger` 子类，它的 `wait_ready()` 执行 `repeat(n) @(...)`；`n < 1` 夹到 1。计数是参数，不是类：一个包装类能服务所有计数，每个触发器都是独立条件，有自己的 `fire()` 和粘性标志。反复发布时把结果提出来（`shuttle_trigger t = w.after(3);`）；每次调用都会分配一个触发器和注册表 id。
- 极性由宏名决定，永远不做运行时参数。门控（`@(posedge vif.clk iff vif.ready)`）和多信号条件要自定义 `shuttle_trigger` 子类并覆写 `wait_ready()`。
- **原生等待的撤销边界。** 原生 `@` 等待处于 weave 外阻塞：它不是阻塞点，取消也无处落地。被撤销的帧会立即结算，绝不会再投递（分发在等待返回时会重新检查目标的终态），但这次投递的 SV 进程会一直停到边沿（或 `fire()`）到来。这与 SV 回调里的裸 `#delay` 是同一个边界。使用 `after(weave::sv::Edge)` 的 C++ 等待方，或者基于 `weave_edge` 的 SV 条件，拥有的是可取消的 `Edge::wait()`。
- VCS 2018.09 把 `edge` 当作保留字（Verilog-AMS）；内部使用 `edge_name_`，用户给信号命名时要避开这个词。这个版本的仿真器不支持类方法重载，所以 `after_edge` 和包装类的 `after(n)` 采用不同名字。

### 触发器示例

```systemverilog
shuttle_publisher #(Txn) pub = new("uart0.tx");
shuttle_trigger d  = shuttle_trigger::after_delay(weave_us(2));
shuttle_trigger p  = shuttle_trigger::after_pub(other);
shuttle_trigger e  = shuttle_trigger::after_edge(weave_edge("clk"));
shuttle_trigger s  = new();              // SV-side manual trigger
shuttle_trigger w  = pos_w.after(3);     // three posedges of vif.clk

pub.publish_serial(tx, d);
pub.publish_ordered(tx, s);
pub.publish_unordered(tx, w);
s.fire();                                 // release now; sticky and idempotent
```

## Mailbox {#mailbox}

SV 的 mailbox 是纯 SV 的订阅队列：通过 `shuttle_subscribe_nb` 注册（推入从不阻塞），自己持有 SV 队列和一个 `weave_notify` 唤醒，不需要任何 DPI mailbox 入口。

```systemverilog
class shuttle_mailbox_item;
  byte         value[];
  shuttle_meta meta;
  function new(input byte d[], input shuttle_meta m);
endclass

class shuttle_mailbox;
  function new(string pattern, string type_tag, int capacity = 0,
               int overflow = SHUTTLE_OVERFLOW_DROP_OLDEST);

  function bit valid();
  function bit try_recv(output shuttle_mailbox_item item);
  task automatic recv(output bit ok, output shuttle_mailbox_item item,
                      input longint timeout_fs = 0);

  function int size();
  function longint received();
  function longint overflowed();
  function bit closed();
  function void close();
endclass
```

| 成员 | 挂起 | 契约 |
|---|---|---|
| `new(pattern, type_tag, capacity, overflow)` | 否 | 用显式 `type_tag` 注册 nonblocking 订阅者（`"*"` 匹配所有 tag；`""` 被拒绝）。`capacity == 0` 表示无界。`overflow` 取 `SHUTTLE_OVERFLOW_DROP_OLDEST`（默认）或 `SHUTTLE_OVERFLOW_DROP_NEWEST`。模式或类型失败会让 mailbox 不可用，DPI 会记录原因。 |
| `valid()` | 否 | 构造时注册成功为 true；它是句柄检查，不是“是否打开”的检查——`close()` 之后仍为 true。打开状态看 `closed()`。 |
| `try_recv(item)` | 否 | 成功则返回 `1` 并弹出最早一项；为空则返回 `0`，且 `item = null`。不阻塞，对已关闭的 mailbox 也能用来排空剩下的项。 |
| `recv(ok, item, timeout_fs)` | 是，最多等 `timeout_fs` | 阻塞到有项可取、截止时间到，或者 mailbox 关闭且排空。成功时 `ok = 1`，`item` 是最早一项；超时或关闭排空时 `ok = 0`、`item = null`。`timeout_fs = 0` 一直等。队列先于截止时间检查，已经投递的帧不会变成超时。 |
| `size()` | 否 | 当前队列中的项数。 |
| `received()` | 否 | 推入队列的帧数（包含之后被 `drop_oldest` 驱逐的项）。关闭后的 mailbox 忽略新推入。 |
| `overflowed()` | 否 | 因有界队列被丢弃的项数：`drop_oldest` 弹掉队首并计数；`drop_newest` 丢掉新来的项并计数。 |
| `closed()` | 否 | `close()` 之后为 true。 |
| `close()` | 否 | 幂等：退订（不再有新帧以它为目标；进入快照但尚未开始的投递退休），并唤醒所有阻塞的 `recv`；队列中的帧仍可读到排空。对已关闭的 mailbox 再调 `close()` 不做任何事。 |

- **顺序。** 队列顺序 = 回调调用顺序：`publish_serial` 是加入顺序，`publish_ordered` 是每个订阅者链上的顺序（发布顺序），`publish_now` 是 nonblocking 入口之间的注册顺序；`publish_unordered` 不保证顺序。跨发布方式不承诺顺序。
- **计数器。** 队列层的 `received()` / `overflowed()` / `size()` 与底层订阅的投递层 `dropped` 计数器分开统计；mailbox 是普通订阅者，也像其他订阅一样收到 retained 重放。`try_recv` / `recv` / `recv(timeout)` 把项移出队列；`close()` 不会清空它们。
- **Mailbox 项。** `shuttle_mailbox_item` 带着原始编码 payload 字节 `value[]` 和帧的 `shuttle_meta`；它是 `shuttle::MailboxItem<T>` 的无类型 SV 镜像。带类型、持有引用的版本是 `shuttle_ref_mailbox #(T)`，对应项为 `shuttle_ref_mailbox_item #(T)`。
- **失败报告。** SV 没有异常：模式/类型注册错误经订阅路径记日志；`drop_*` 下的队列溢出计入 `overflowed`；关闭后的空 `recv` 由 `ok == 0` 报告，不抛异常。对 null mailbox 句柄调用 `recv` 是空对象解引用；构造后先检查 `valid()`。

## 请求与应答 {#request-and-response}

### 应答接口与 serve

```systemverilog
interface class shuttle_responder #(type TReq, type TResp);
  pure virtual task respond(input TReq req, input shuttle_meta meta, output TResp resp);
endclass

interface class shuttle_responder_nb #(type TReq, type TResp);
  pure virtual function TResp respond_nb(input TReq req, input shuttle_meta meta);
endclass

interface class shuttle_cleanup_responder #(type TReq, type TResp)
    extends shuttle_responder #(TReq, TResp);
  pure virtual task respond(input TReq req, input shuttle_meta meta, output TResp resp);
  pure virtual function void cleanup(input TReq req, input shuttle_meta meta);
endclass

class shuttle_serve #(type TReq, type TResp);
  static function shuttle_serve blocking(string req_pattern, string resp_topic,
                                         shuttle_responder #(TReq, TResp) handler);
  static function shuttle_serve with_cleanup(string req_pattern, string resp_topic,
                                             shuttle_cleanup_responder #(TReq, TResp) handler);
  static function shuttle_serve nonblocking(string req_pattern, string resp_topic,
                                             shuttle_responder_nb #(TReq, TResp) handler);

  function bit valid();
  function string last_error();
  function shuttle_subscription subscription();
endclass
```

`shuttle_serve` 管理一次应答注册。工厂名直接说明入口，与 C++ 的 `serve(handler)`、`serve(nb(handler))`、`serve_with_cleanup` 对应：

| 工厂 | 入口 | 处理函数形态 |
|---|---|---|
| `::blocking(pattern, resp, handler)` | blocking；运行在后台链上，可以消耗时间 | `task respond(req, meta, output resp)` |
| `::nonblocking(pattern, resp, handler)` | nonblocking；在调用方栈上内联调用（包括 `send_now` 里） | `function TResp respond_nb(req, meta)` |
| `::with_cleanup(pattern, resp, handler)` | blocking + 清理钩子 | `task respond(req, meta, output resp)` 和 `function void cleanup(req, meta)` |

- **校验。** `req_pattern` 和 `resp_topic` 都必须非空，且不能相同；否则返回的服务 `valid() == false`，`last_error()` 分别是 `shuttle: serve needs two non-empty topic names` 或 `shuttle: request and response topics must differ`（并写一条 debug 日志）。这种情况不会创建发布者或订阅。订阅失败（模式或类型 tag 不合法）同样让 `valid() == false`，`last_error()` 取 DPI 错误通道。成功注册由 broker 自己的注册行报告；服务的 `valid()` 为 true，`subscription()` 返回注册句柄。
- **处理函数与回复。** 适配器用 `TReq::unpack(payload)` 解包请求，把解码后的请求和 `shuttle_meta` 交给处理函数，再经 `shuttle_publisher::reply(resp, meta)` 发布返回的 `TResp`：应答是一个带 `SHUTTLE_NOW_SKIP` 的 `publish_now` 帧，并带上请求的 `corr_id`。因此 nonblocking 应答方在 `send_now` 返回之前就在请求方栈上回答；blocking 应答方从后台链回答。应答 topic 上注册的 blocking 入口绝不是回复目标（计入 `skipped()`）。
- **清理钩子。** `::with_cleanup` 注册带 `shuttle_cleanup_responder::cleanup(TReq req, shuttle_meta meta)` 的 blocking 入口；适配器先解码请求再调用它，所以钩子拿到和处理函数相同的带类型请求。钩子在撤销方进程里运行，位置在处理任务于下一个 weave 内阻塞点取消之前，不能阻塞，必须幂等。没有 nonblocking 清理版本。
- **被撤销的请求。** blocking 适配器在发布前检查 broker 的帧撤销标志：如果请求帧已被撤销，处理函数算出的答案会被丢弃，绝不会发布给已经放弃的请求方。nonblocking 处理函数没有阻塞点可供取消，所以总会内联跑完。处理函数只经服务调用；被撤销帧的目标仍由 broker 状态结算为 `revoked`。
- **失败。** SV 没有异常。处理函数失败会由 broker 记为请求目标的失败（SV 没有异常可传播）；`shuttle_serve` 自己只通过 `valid()` / `last_error()` 报告构造和注册失败。`last_error()` 是服务自身的校验或注册原因。

### 请求方与调用

```systemverilog
class shuttle_requester #(type TReq, type TResp) extends shuttle_reply_target_;
  function new(string req_topic, string resp_topic);

  function bit valid();
  function string last_error();
  function string req_topic();
  function string resp_topic();
  function int inflight();
  function longint stale_responses();

  function shuttle_call #(TResp) send_now(TReq req, int policy = SHUTTLE_NOW_DEFER);
  function shuttle_call #(TResp) send_serial(TReq req, shuttle_trigger trig = null);
  function shuttle_call #(TResp) send_ordered(TReq req, shuttle_trigger trig = null);
  function shuttle_call #(TResp) send_unordered(TReq req, shuttle_trigger trig = null);
endclass

class shuttle_call #(type TResp);
  function int unsigned corr_id();
  function shuttle_publication publication();
  function int queued();
  function bit cancelled();

  task automatic recv(output bit ok, output TResp msg, input longint timeout_fs = 0);
  task automatic wait_for(input int n, output TResp out[$], input longint timeout_fs = 0);
  task automatic wait_all(output TResp out[$], input longint timeout_fs = 0);

  function bit revoke();
  function void cancel();
endclass
```

| 请求方成员 | 挂起 | 契约 |
|---|---|---|
| `new(req_topic, resp_topic)` | 否 | 校验 topic 非空且不同；出错时 `valid() == false`、`last_error()` 有值，并写 debug 日志。把应答 topic 注册为带 `TResp::type_tag` 的 nonblocking 带类型入口；构造完全成功时 `valid() == true`。 |
| `valid()` / `last_error()` | 否 | 构造是否完全成功，以及原因。`req_topic()` / `resp_topic()` 返回保存的名称（构造失败也返回）。 |
| `inflight()` | 否 | 请求方调用表中存活槽的数量；已取消的调用在下一次 `send_*` 时才清理，所以已取消的调用可能暂时仍被计数。 |
| `stale_responses()` | 否 | `corr_id` 没有匹配到存活调用的回复：已取消、已超时或已丢弃的调用。只计数，不作为错误报告。 |
| `send_now(req, policy)` | 否（同步段） | 用默认 `SHUTTLE_NOW_DEFER` 的 `publish_now` 发布；成功返回调用，失败返回 `null`（原因在 `last_error()`）。nonblocking 应答方的回复在这里返回前已经入队。 |
| `send_serial(req, trig)` | 否 | 后台串行发布；立即返回调用；回复稍后到达并按 `corr_id` 路由。 |
| `send_ordered(req, trig)` | 否 | 后台发布，每个订阅者按 FIFO 顺序收到帧；立即返回调用。 |
| `send_unordered(req, trig)` | 否 | 后台发布，每个目标一个独立任务，不保证顺序；立即返回调用。 |

- **关联。** `corr_id` 来自 `shuttle_c_take_corr_id_()`，与 C++ 请求方共用同一个 broker 级序列。取值永不为 0（0 保留给无关联的帧）。调用槽在发布之前就登记进请求方的表，所以同步应答方的回复能找到它；发布失败时槽被移除，`send_*` 返回 `null` 并设置 `last_error()`（请求可能已经到达部分目标；失败只涉及完成句柄）。
- **回复路由。** 应答订阅是 nonblocking 的，在应答方栈上（或 `publish_now` 内联时）投递，所以接收回复只是记账：解包 `TResp`，按 `corr_id` 路由，入队到对应调用或者计入 stale。未知或已取消调用的帧会被丢弃，计入 `stale_responses()`。类型不匹配的回复绝不会到达该请求方（不在目标集合里）。
- **调用生命周期。** 调用一直留在请求方表里，直到取消或被清理；`publication()` 是请求帧句柄（发布成功前为 null），提供 `subscriber_count()`（`wait_all()` 期望的回复数）、`done()`、`wait_done()` 和 `first_error()`。SV 没有弱引用，调用方仅仅忘掉一个调用无法检测：用完就调用 `cancel()` 或 `revoke()`；已取消调用在下一次发送时从表里移除。

#### 调用方法

| 成员 | 挂起 | 契约 |
|---|---|---|
| `corr_id()` | 否 | 这次请求的关联 id（永不为 0）。 |
| `publication()` | 否 | 请求帧的 `shuttle_publication`；发布成功前为 `null`。 |
| `queued()` | 否 | 这个调用当前排队未读的回复数。 |
| `cancelled()` | 否 | 粘性的取消标志。 |
| `recv(ok, msg, timeout_fs)` | 是，最多等给定时间界 | 把最早一条回复放进 `msg` 并置 `ok = 1`；超时或被取消时 `ok = 0`，`msg` 不赋值。`timeout_fs = 0` 一直等。队列先于截止时间检查，已经入队的回复不会因超时丢失。 |
| `wait_for(n, out, timeout_fs)` | 有界 | 在一次等待共用的截止时间内收集最多 `n` 条回复（不按每条回复重新计时）。截止或调用被取消时返回少于 `n` 条；`out` 总是一个新队列（先删除原内容）。 |
| `wait_all(out, timeout_fs)` | 有界 | 等价于 `wait_for(publication().subscriber_count(), out, timeout_fs)`；`publication()` 为 null 时 `n = 0`。假定每个目标恰好回答一次；应答方可能不回答时改用 `wait_for`/`recv`。 |
| `revoke()` | 否 | 已经取消则返回 0，不碰帧。否则先调用 `publication().revoke()`（若有效），再 `cancel()`；返回帧的 `revoke()` 结果（`1` 新接受撤销，`0` 已经终态或正在撤销）。对调用幂等。 |
| `cancel()` | 否 | 不再接受回复：置取消标志、清空已排队回复、关闭唤醒通知（不进入阻塞点）、唤醒阻塞的 `recv`/等待让它们以 `ok == 0` 返回。之后的回复计入 stale。幂等。 |

### 请求 / 应答示例

```systemverilog
class Doubler implements shuttle_responder #(XRqReq, XRqResp);
  virtual task respond(input XRqReq req, input shuttle_meta meta, output XRqResp resp);
    #(10ns);                        // a blocking responder may consume time
    resp      = new();
    resp.data = req.op * 2;
  endtask
endclass

shuttle_serve #(XRqReq, XRqResp) svc =
    shuttle_serve #(XRqReq, XRqResp)::blocking("sv.rq.req", "sv.rq.resp", new Doubler());
if (!svc.valid()) $fatal(1, "%s", svc.last_error());

shuttle_requester #(XRqReq, XRqResp) rq = new("sv.rq.req", "sv.rq.resp");
if (!rq.valid()) $fatal(1, "%s", rq.last_error());
shuttle_call #(XRqResp) call = rq.send_now(req);
if (call != null) begin
  bit ok;
  XRqResp reply;
  call.recv(ok, reply, weave_us(1));
  if (!ok) $fatal(1, "no reply");
end

// Nonblocking service and cleanup service
shuttle_serve #(XRqReq, XRqResp) svc_nb =
    shuttle_serve #(XRqReq, XRqResp)::nonblocking("sv.rq2.req", "sv.rq2.resp",
                                                   new FastDoubler());
shuttle_serve #(XRqReq, XRqResp) svc_clean =
    shuttle_serve #(XRqReq, XRqResp)::with_cleanup("sv.rq3.req", "sv.rq3.resp",
                                                   new CleanDoubler());
```

## 对象引用 {#object-references}

引用消息把对象句柄跨帧发送，不引入新的传输机制。payload 是 4 字节大端 `u32` id；类型标签默认取 `$typename(T)`。它仍是普通值帧，因此名字 ∩ 类型的目标过滤、retained 重放、触发器、顺序和跨语言路由都与反射消息一致。id 表是内部的，按 `#(T)` 特化分开；只有持有对象的一侧能解析 id。id 单调分配，永不复用；表里保存强引用。

### 引用接口与编解码

```systemverilog
interface class shuttle_ref_sink #(type T);
  pure virtual task invoke_ref(input T value, input shuttle_meta meta);
endclass

interface class shuttle_ref_sink_nb #(type T);
  pure virtual function void invoke_ref_nb(input T value, input shuttle_meta meta);
endclass

interface class shuttle_ref_cleanup_sink #(type T) extends shuttle_ref_sink #(T);
  pure virtual task invoke_ref(input T value, input shuttle_meta meta);
  pure virtual function void cleanup_ref(input T value, input shuttle_meta meta);
endclass

class shuttle_ref_msg #(type T);
  static function T unpack(input byte payload[]);
endclass

class shuttle_ref_codec #(type T);  // for use as a nested field codec
endclass
```

- `invoke_ref` 是 task：blocking 接收方可以消耗仿真时间（运行在串行链上）。`invoke_ref_nb` 是 function，不得进入阻塞点（`publish_now` 也会内联调用它）。`cleanup_ref` 是钩子形态：在撤销方进程里运行，位置在投递任务取消之前，收到解析后的句柄。`cleanup_ref` 不能阻塞、不能抛异常，且必须幂等。
- 同一个类不能同时实现 `shuttle_ref_sink #(A)` 和 `shuttle_ref_sink #(B)`：两者都声明 `invoke_ref`，编译器会报重复声明。选一种形态：实现一次无类型 `shuttle_sink` / `shuttle_sink_nb`，在 `meta.type_tag` 上分支，每个分支用 `shuttle_ref_msg #(T)::unpack(payload)`；对继承层次用一个 `shuttle_ref_sink #(Base)`，在 `invoke_ref` 里用 `$cast` 向下转；或者每种类型配一个 `shuttle_ref_mailbox #(T)`，由服务循环排空。
- `shuttle_ref_codec #(T)` 是反射值消息里某个字段的编解码器：声明 `typedef shuttle_ref_codec #(FObj) FObj_link;`，再用 `` `shuttle_field(obj, FObj_link) ``。它把引用编码成 `shuttle_u32` 形式的 id（与 C++ `Reader`/`Writer` 的大端 `u32` 一致），并通过同一个按 `T` 分开的表解析。请求 / 应答不需要引用版本：`shuttle_requester` / `shuttle_serve` 能承载任意反射消息，消息内部可以用这个编解码器嵌入引用。

### 引用发布者

```systemverilog
class shuttle_ref_publisher #(type T);
  function new(string topic, string type_tag = $typename(T));

  function shuttle_publication publish_now(T obj, int policy = SHUTTLE_NOW_DEFER);
  function shuttle_publication publish_serial(T obj, shuttle_trigger trig = null);
  function shuttle_publication publish_ordered(T obj, shuttle_trigger trig = null);
  function shuttle_publication publish_unordered(T obj, shuttle_trigger trig = null);
  function void set_retained(bit r);

  function void free(T obj);
  function void clear();
endclass
```

- `new(topic, type_tag)` 默认用 `$typename(T)`。tag 绝不能为空，也不能是 `"*"`：通配符只属于订阅。跨语言对端要显式传镜像的拼写（默认值带有声明作用域，例如 `my_module.FObj`）；C++ 对端反射一个只含一个 `u32` 字段的结构体。
- `publish_now` / `publish_serial` / `publish_ordered` / `publish_unordered` 的调度契约与 `shuttle_publisher` 相同；它们编码对象的 id，失败返回 `null`（`now` 走错误通道，`serial` / `ordered` / `unordered` 记 error 日志）。对象句柄为 `null` 时记一条 error，返回 `null`，不发布。`set_retained(bit r)` 打开或清除该 topic 的 retained 锁存。
- `free(obj)` 丢弃绑定到这个对象的 id。等到没有在途帧或 retained 帧再携带这个对象之后，再调用它。之后携带已释放 id 的帧到达时，记一条 error 并解析为 `null`（绝不静默变成别名）；引用 mailbox 会把它计入 `unresolved()`。`clear()` 丢弃这个发布者发出过的所有 id（用于拆除）。没有 `alloc`、id→对象查找、id 表访问，也没有查询用的 DPI 入口。用 `free` 这个名字是因为 VCS 2018.09 把 `release` 当保留字。

### 引用订阅

```systemverilog
class shuttle_ref_subscription #(type T);
  static function shuttle_ref_subscription blocking(string topic,
                                                    shuttle_ref_sink #(T) sink,
                                                    string type_tag = $typename(T));
  static function shuttle_ref_subscription nonblocking(string topic,
                                                       shuttle_ref_sink_nb #(T) sink,
                                                       string type_tag = $typename(T));
  static function shuttle_ref_subscription with_cleanup(string topic,
                                                        shuttle_ref_cleanup_sink #(T) sink,
                                                        string type_tag = $typename(T));

  function bit valid();
  function int id();
  function void unsubscribe();
endclass
```

- `blocking` / `nonblocking` / `with_cleanup` 通过工厂名选择入口，与 `shuttle_subscribe` / `shuttle_subscribe_nb` / `shuttle_subscribe_with_cleanup` 对应。sink 为 null 时记一条 error，返回无效句柄（`valid() == false`）。`with_cleanup` 只支持 blocking；function 入口没有阻塞点，放不了钩子。
- `type_tag` 默认取 `$typename(T)`；传 `"*"` 接收该 topic 模式下的所有 tag（对应 C++ 的 `subscribe_bytes`），跨语言类型传镜像的拼写。空 tag 在 DPI 边界被拒绝。`valid()`、`id()` 和 `unsubscribe()` 的语义与 `shuttle_subscription` 相同。

### 引用 mailbox

```systemverilog
class shuttle_ref_mailbox_item #(type T);
  T            value;
  shuttle_meta meta;
  function new(T value, shuttle_meta meta);
endclass

class shuttle_ref_mailbox #(type T);
  function new(string topic, string type_tag = $typename(T), int capacity = 0,
               int overflow = SHUTTLE_OVERFLOW_DROP_OLDEST);

  function bit valid();
  function bit try_recv(output shuttle_ref_mailbox_item #(T) item);
  task automatic recv(output bit ok, output shuttle_ref_mailbox_item #(T) item,
                      input longint timeout_fs = 0);

  function int size();
  function longint received();
  function longint overflowed();
  function longint unresolved();
  function bit closed();
  function void close();
endclass
```

引用 mailbox 的队列语义与 `shuttle_mailbox` 相同，只是项里保存解析后的句柄 `value`，不再保存原始字节。`unresolved()` 统计这些帧：payload 不是 4 字节 id（`0`），或者 id 对 `#(T)` 表未知（已释放，或者来自其他类型）；这类帧不入队，并记一条 error。`recv`/`try_recv`/`close`/`closed`/`size`/`received`/`overflowed` 的行为与无类型 mailbox 相同。`valid()` 是注册检查；`close()` 退订并唤醒等待者，队列中的项仍可读取。

## 编解码 {#codec}

SV 编解码器与 `<shuttle/codec.hpp>` 逐字节兼容：

- 字段按声明顺序编码，没有名称，也没有填充；
- 整数按宽度大端排列；有符号数用二进制补码；
- `shortreal` / `real` 使用 IEEE-754 位模式，大端；
- `bool` 是一个字节，`0`/`1`；
- `string` 是大端 `u32` 字节数，后跟字节内容；
- vector（`T x[$]`）是大端 `u32` 元素个数，后跟各元素；
- 嵌套反射类递归内联展开，不带长度前缀；
- 枚举通过 shim 编解码器按底层宽度编码；SV 底层宽度必须和 C++ 的 underlying type 匹配。

SV 打包使用 `{>>{...}}`（声明顺序），绝不用 `{<<{...}}`。

### 反射消息类

`` `shuttle_reflect_begin(T) `` / `` `shuttle_field(f, k) `` / `` `shuttle_base(Base) `` / `` `shuttle_reflect_end `` 生成 `shuttle_publisher #(T)` 和嵌套编解码接口所要求的消息类约定：

```systemverilog
class Txn;
  logic [31:0] addr;
  string       tag;
  `shuttle_reflect_begin(Txn)
    `shuttle_field(addr, shuttle_u32)
    `shuttle_field(tag, shuttle_string)
  `shuttle_reflect_end
endclass

class Derived extends Base;
  `shuttle_reflect_begin(Derived)
    `shuttle_base(Base)
    `shuttle_field(data, shuttle_u32)
  `shuttle_reflect_end
endclass
```

宏生成：

- `localparam string type_tag = "T"`（类名的字符串形式；跨语言投递时必须等于 C++ 的结构体名）；
- `function void pack(output byte q[$])`；
- `static function T unpack(const ref byte b[])`（整帧，供 sink 使用）；
- `static function void pack_obj(ref byte q[$], T o)`；
- `static function void unpack_into(const ref byte b[], ref int pos, ref T o)`；
- 内部的 `_codec_` 双模字段函数。

`shuttle_field(field, codec)` 指定一个编解码类，它暴露统一接口 `pack_obj(ref byte q[$], input <type> v)` 和 `unpack_into(const ref byte b[], ref int pos, output <type> v)`。内置标量编解码器：

| 编解码器 | SV 类型 |
|---|---|
| `shuttle_u8` / `shuttle_u16` / `shuttle_u32` / `shuttle_u64` | 无符号 `byte` / `shortint` / `int` / `longint` |
| `shuttle_i8` / `shuttle_i16` / `shuttle_i32` / `shuttle_i64` | 同宽度有符号数 |
| `shuttle_f32` / `shuttle_f64` | `shortreal` / `real` |
| `shuttle_bool` | `bit` |
| `shuttle_string` | `string` |
| `shuttle_vec_u8` … `shuttle_vec_u64`、`shuttle_vec_i8` … `shuttle_vec_i64`、`shuttle_vec_f32`、`shuttle_vec_f64`、`shuttle_vec_bool`、`shuttle_vec_string` | 对应元素的带类型队列 |

- **vector** 使用带类型队列（`int unsigned samples[$]` 配 `shuttle_vec_u32`）；字段声明必须和元素类型完全一致。自定义类的 vector 要写一个名为 `shuttle_vec_Inner` 的 shim 编解码器，提供 `pack_obj(ref byte q[$], input Inner v[$])` 和 `unpack_into(const ref byte b[], ref int pos, output Inner v[$])`，先写 `u32` 计数，再经 `Inner::pack_obj` / `Inner::unpack_into` 逐个处理元素。
- **枚举** 每个需要一个单行 shim 编解码器：`pack_obj(ref byte q[$], input int unsigned v)` 调用 `shuttle_u32::pack_obj`，`unpack_into(const ref byte b[], ref int pos, output my_e v)` 调用 `shuttle_u32::unpack_into` 再 `v = my_e'(t)`（SV 宏无法生成所需的强制转换）。
- **`shuttle_base(Base)`** 把直接基类子对象当作一个整体，经基类生成的 `pack_obj` / `unpack_into` 编解码；继承链可以组合。基类本身也必须用反射宏。
- **上限与失败。** SV 的单字段宏没有参数个数上限，但对应的 C++ `SHUTTLE_REFLECT` 最多支持 64 个字段，并要求声明顺序一致。不能假定畸形数据解码一定安全：字符串长度超出数组会触发 `$fatal(1, "shuttle_codec: string length out of bounds")`；其他越界访问没有保护（编解码器是线格式契约，不是会校验所有输入的解析器）。目标句柄为 `null` 时，`unpack_into` 会新分配一个对象。
- **VCS 2018.09 说明**（这些约束已体现在编解码器设计里）：`ref` 形参要求类型完全一致；`input`/`output` 形参按值拷贝，可以接受赋值兼容的实参；无类型形参不是泛型，会静默变成 1 位 `logic`；function 不能返回非压缩数组，所以 vector 编解码器写进 output 队列；多行宏体除最后一行外每行都要写反斜杠；类方法不能重载，所以引用回调使用不同名字 `invoke_ref` / `invoke_ref_nb` / `cleanup_ref`。

### Payload 辅助

`shuttle_frame_bytes_(output byte b[])` 是唯一的 payload 拉取辅助函数：它查询当前分发上下文的 payload 长度，分配 `b = new [n]` 并填入内容。它只能在 `shuttle_sink::invoke` / `shuttle_sink_nb::invoke_nb` 函数体内使用（依据同一时刻只有一个活动进程的约定），不能从任意 SV 进程里调用。带类型消息类改用各自的 `unpack(payload)`。

## 选择原语

| 需求 | 使用 |
|---|---|
| 发后不管、立即执行、对顺序无要求 | `shuttle_publisher::publish_serial`（每个 topic 一条 FIFO） |
| 扇出，各回调时序独立 | `publish_ordered`（每个订阅者一个后台任务） |
| 回调彼此独立，不要求顺序 | `publish_unordered`（每个目标一个独立任务，不挂链） |
| 回调在 `publish_now` 返回前内联运行 | `publish_now` 配 nonblocking 注册（`shuttle_subscribe_nb`） |
| 解耦生产者与消费者，轮询或阻塞等下一帧 | `shuttle_mailbox`（要对象句柄时用 `shuttle_ref_mailbox #(T)`） |
| 一次请求后收到一个或多个回复 | `shuttle_requester` + `shuttle_serve`（靠 `corr_id` 关联） |
| 延后开始一帧，或在边沿 / 发布 / 任务上开始 | `shuttle_trigger`（`after_delay`、`after_pub`、`after_edge`，或 SV 侧子类 / watch 包装类） |
| 在条件之外再要一个手动释放口 | C++ 用 `Gate`；SV 里在自定义触发器中让手动 `shuttle_trigger::new()` 与 `after_any` 风格的条件竞争 |
| 发送带队列或接口的类句柄 | `shuttle_ref_publisher` + `shuttle_ref_subscription` / `shuttle_ref_mailbox` |
| 声明消息类型并编解码 | 反射宏 + `shuttle_publisher #(T)` / `sv/shuttle/codec.svh` |

## 失败与诊断

- **没有异常。** 构造和注册失败表现为 `null` 句柄或 `valid() == false`；类提供 `last_error()` 时从那里读原因，其余情况看 `shuttle_c_last_error_()`。等待通过 `ok == 0` 报告超时或取消，或者写 trace 日志；`wait_done` 不返回状态，超时/失败写 `error`，取消写 `trace`。
- **`error` 级日志** 标记调用方可能漏掉的失败：注册失败、`publish_serial` / `publish_ordered` / `publish_unordered` 失败、`wait_done` 超时/失败、批量等待或静默超时/失败、mailbox 解码或引用释放错误、对内置触发器调用 `fire()`。`debug`/`trace` 日志覆盖生命周期和热路径事件；用 `SIMLOG_LEVEL="shuttle*=debug"` 打开。
- **会结束运行的契约调用。** 自等待（在投递回调里调用 `shuttle_wait_all` / `shuttle_quiesce_all`，或者模式覆盖当前 topic）会在第一个阻塞点之前诊断，并通过 `weave::fatal` 结束运行；没有 SV 状态能表示它。`shuttle_sink_nb::invoke_nb` 在 `publish_now` 内到达阻塞点，会停住发布方自己的进程，违反 nonblocking 入口的契约。被撤销帧的目标无论回调是否观察到取消，都会结算为 `revoked`；`SHUTTLE_WAIT_CANCELLED` 不是失败。
- **终态记账。** `finished() = delivered + failed + retired + revoked`；订阅者级和 topic 级都满足 `dropped = retired + skipped + failed + revoked`。类型不匹配不算目标，不会出现在任何计数器里。诊断里的订阅者句柄，SV 写成 `sv sid N`，C++ 写成 `cpp sub N`。

## 相关页面

- [C++ API](cpp.md) — 这里每个类在 C++ 侧的对应接口。
- [概念](../concepts.md) — 顺序、快照、终态和撤销这些共用规则。
- [做法](../recipes.md) — 面向任务的 SV 与混合语言示例。
- [后端](../backends.md) — DPI 入口表、错误通道和 `SvScopeGuard` 行为。
