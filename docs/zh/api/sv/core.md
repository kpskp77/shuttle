# 约定与诊断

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

## 选择原语

| 需求 | 使用 |
|---|---|
| 发后不管、立即执行、对顺序无要求 | `shuttle_publisher::publish_serial`（每个 topic 一条 FIFO） |
| 扇出，各回调时序独立 | `publish_ordered`（每个订阅者一个后台任务） |
| 回调彼此独立，不要求顺序 | `publish_unordered`（每个目标一个独立任务，不挂链） |
| 回调在 `publish_now` 返回前内联运行 | `publish_now` 配 nonblocking 注册（`shuttle_subscribe_nb`） |
| 解耦生产者与消费者，轮询或阻塞等下一帧 | `shuttle_mailbox #(T)`（项已解码）或 `shuttle_mailbox_bytes`（原始字节） |
| 一次请求后收到一个或多个回复 | `shuttle_requester` + sink 与 `shuttle_publisher::reply`（靠 `corr_id` 关联） |
| 延后开始一帧，或在边沿 / 发布 / 任务上开始 | `shuttle_trigger`（`after_delay`、`after_pub`、`after_edge`，或 SV 侧子类 / watch 包装类） |
| 在条件之外再要一个手动释放口 | C++ 用 `Gate`；SV 里在自定义触发器中让手动 `shuttle_trigger::new()` 与 `after_any` 风格的条件竞争 |
| 发送带队列或接口的类句柄 | 用 `` `shuttle_reflect_begin(T) `` + `` `shuttle_this(shuttle_ref #(T)) `` 反射，再配 `shuttle_publisher #(T)` / `shuttle_subscribe*` / `shuttle_mailbox #(T)` |
| 声明消息类型并编解码 | 反射宏 + `shuttle_publisher #(T)` / `sv/shuttle/codec.svh` |

## 失败与诊断

- **没有异常。** 构造和注册失败表现为 `null` 句柄或 `valid() == false`；类提供 `last_error()` 时从那里读原因，其余情况看 `shuttle_c_last_error_()`。等待通过 `ok == 0` 报告超时或取消，或者写 trace 日志；`wait_done` 不返回状态，超时/失败写 `error`，取消写 `trace`。
- **`error` 级日志** 标记调用方可能漏掉的失败：注册失败、`publish_serial` / `publish_ordered` / `publish_unordered` 失败、`wait_done` 超时/失败、批量等待或静默超时/失败、mailbox 解码或引用释放错误、对内置触发器调用 `fire()`。`debug`/`trace` 日志覆盖生命周期和热路径事件；用 `SIMLOG_LEVEL="shuttle*=debug"` 打开。
- **会结束运行的契约调用。** 自等待（在投递回调里调用 `shuttle_wait_all` / `shuttle_quiesce_all`，或者模式覆盖当前 topic）会在第一个阻塞点之前诊断，并通过 `weave::fatal` 结束运行；没有 SV 状态能表示它。`shuttle_sink_nb::invoke_nb` 在 `publish_now` 内到达阻塞点，会停住发布方自己的进程，违反 nonblocking 入口的契约。被撤销帧的目标无论回调是否观察到取消，都会结算为 `revoked`；`SHUTTLE_WAIT_CANCELLED` 不是失败。
- **终态记账。** `finished() = delivered + failed + retired + revoked`；订阅者级和 topic 级都满足 `dropped = retired + skipped + failed + revoked`。类型不匹配不算目标，不会出现在任何计数器里。诊断里的订阅者句柄，SV 写成 `sv sid N`，C++ 写成 `cpp sub N`。
