# 发布与订阅 {#publishing-and-subscribing}

## 接口与注册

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

## 订阅句柄

```systemverilog
class shuttle_subscription;
  function int id();
  function void unsubscribe();
endclass
```

`shuttle_subscription` 由 `shuttle_subscribe*` 返回，`shuttle_mailbox #(T)` 会持有它，以便 `close()` 退订。它没有 `valid()` 方法；检查句柄是否为 `null`。`id()` 返回这次注册的 SV id（在诊断里也有用）。`unsubscribe()` 是显式且幂等的，不等待在途投递。SV 对象被垃圾回收时不会自动退订——要自行调用 `unsubscribe()`，或者让所属门面的 `close()` 代为执行。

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

`T` 必须遵循消息类约定：一个 `localparam string type_tag`，以及静态的 `pack_obj(ref byte q[$], input T o)`、`unpack_into(const ref byte b[], ref int pos, ref T o)` 和 `unpack(const ref byte b[])`（反射宏会生成这几项，并附带实例方法 `pack(output byte q[$])` 作为简写）。框架通过 `T::pack_obj` 打包，所以句柄类为 `null` 时不会解引用 `this`。`publish_now` / `publish_serial` / `publish_ordered` / `publish_unordered` 与 C++ 的四种方式一一对应；方法名本身就表示调度方式，没有额外的模式参数。

| 方法 | 挂起 | 立即返回 | 失败报告 |
|---|---|---|---|
| `publish_now(msg, policy)` | 同步段不进入阻塞点；被跳过或推迟的 blocking 目标按策略处理 | 同步的 nonblocking 段结束后返回 | 返回 `null`；`now` 只写 debug 行，因为 reject 是预期内的结果 |
| `publish_serial(msg, trig)` | 否 | 是；帧先等 `trig` | 返回 `null` 并记 error |
| `publish_ordered(msg, trig)` | 否 | 是；每个目标一个后台任务 | 返回 `null` 并记 error |
| `publish_unordered(msg, trig)` | 否 | 是；每个目标一个独立后台任务 | 返回 `null` 并记 error |
| `reply(msg, request)` | 否 | 同步的 nonblocking 段结束后返回 | 返回 `null`：请求已撤销时扣下应答（写 debug 行）；发布失败写 error 行 |
| `set_retained(bit r)` | 否 | 是 | topic 非法时经 DPI 记日志；没有返回值 |

- **`publish_now`** 只在发布者栈上同步运行 nonblocking 入口。策略为 `SHUTTLE_NOW_REJECT` 时，只要碰到 blocking 目标，调用就失败、返回 `null`，帧也不会发布（序号、retained 和计数器都不变；原因在 `shuttle_c_last_error_()` 里）。`SHUTTLE_NOW_SKIP` 把这些 blocking 目标从本帧目标集合里移除，计入 `skipped()`。默认的 `SHUTTLE_NOW_DEFER` 把它们交给该 topic 的后台串行链；返回的句柄通过 `done()` / `wait_done()` 覆盖它们。句柄对整帧有效，包含被推迟的目标。
- **`publish_serial`** 在 topic 的串行 FIFO 链上排入一个后台帧；回调调用顺序就是加入顺序（立即触发器下等于发布顺序）。blocking 和 nonblocking 入口都支持。
- **`publish_ordered`** 为每个目标订阅者启动一个后台任务；订阅者之间并发，`(topic, subscriber)` 对内部保持 FIFO 顺序。两种入口都支持。
- **`publish_unordered`** 为每个目标订阅者启动一个独立的后台任务，并立即返回。它不加入任何链，所以同一订阅者的单元可以重叠、以任意顺序完成；同一 topic 上，`unordered` 单元可能越过 `serial`/`ordered` 帧，也可能被它们越过。两种入口都支持，触发器只控制这些单元自己的启动时刻。
- **`reply(msg, request)`** 以 `request` 的应答身份发布到发布者的 topic：使用 `publish_now` 加 `SHUTTLE_NOW_SKIP`，并把 `request.corr_id` 写进应答帧的 `Meta::corr_id`。这是 SV 侧唯一会设置关联 id 的发布路径；`publish_now` / `publish_serial` / `publish_ordered` / `publish_unordered` 把它留为 0，普通发布者不必处理关联 id。请求帧已经被撤销时，`reply` 会扣下应答：不发布任何帧，写一条 debug 行，返回 `null`。应答 topic 上的 blocking 入口绝不是回复目标，会计入 `skipped()`。
- **`publish_*` 失败**指的是 DPI 调用没有返回正的 pub id，原因在 `shuttle_c_last_error_()`。后台目标失败（回调异常，或者 SV 能发现的不可能解码）记录在返回的 `shuttle_publication` 上（`first_error()`、`failed` 计数器），不会由发布调用返回。
- **Retained。** `set_retained(true)` 让 broker 锁存该 topic 的最新一帧；新的匹配订阅者在注册时收到它。`set_retained(false)` 清除锁存。只有最新一帧会重放。SV blocking 入口通过后台仿真进程异步重放；C++ 和 nonblocking 入口在注册调用内完成重放。retained 状态不影响序号，也不影响撤销。
- **`T::type_tag`** 每次发布都会发送；空 tag 和 `"*"` 会在 DPI 边界被拒绝（通配符只属于订阅）。发布者对象只保存 topic 字符串；帧的副本各自保存自己的 payload 拷贝。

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
- **撤销。** `revoke()` 不阻塞且幂等，和 C++ 一致：未开始的目标直接丢弃，运行中的目标先拿清理钩子，再到下一个 weave 内阻塞点取消。处于 weave 外阻塞（普通 SV `#delay`、原生 `@` 等待）时取消保持生效，等回调到达下一个 weave 内阻塞点才落地；如果回调不再进入阻塞点而是直接返回，broker 根据自己的状态把它结算为 `revoked`，它产生的答案会被 `shuttle_publisher::reply` 扣下。`weave::shield` 保护段落永远不会被取消：回调在等它的代理时在代理处被打断，段落自己在下面跑完。已经完成的目标保持 `delivered`。
- **计数器。** `finished() = delivered + failed + retired + revoked`，被撤销目标同时计入 `finished()` 和 `revoked()`。`subscriber_count() + skipped()` 是快照时名字 ∩ 类型的完整目标集合。topic 和订阅者计数器满足 `dropped = retired + skipped + failed + revoked`。

## 批量操作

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
