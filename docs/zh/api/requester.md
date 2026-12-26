# 请求与应答 {#request-and-response}

**C++ 头文件：** `<shuttle/requester.hpp>` ·
**SV package：** `shuttle_pkg`（`shuttle_requester`、`shuttle_request_handle`、`shuttle_publisher`、`shuttle_subscribe_with_cleanup`）

`Requester<TReq, TResp, CReq, CResp>` / `shuttle_requester #(TReq, TResp, CReq, CResp)` 负责请求 / 应答中的请求方；`RequestHandle<TResp>` / `shuttle_request_handle #(TResp)` 表示一次未完成请求的句柄。C++ 的请求方和 `serve` 的编解码器参数都默认取 `Codec<TReq>` / `Codec<TResp>`：带可用编解码器的类型自动跨 SV 或字节边界，没有可用编解码器的类型仍可在 C++ 内部使用。要换一种编码方式，就传另一个编解码器。SV 的编解码器参数默认取 `TReq` / `TResp`；两个类型标签分别由 `shuttle_type_tag #(TReq)::get()` 和 `shuttle_type_tag #(TResp)::get()` 解析，编解码器不决定类型标签。应答方在 C++ 里是 `serve`（另有带清理钩子的重载），在 SystemVerilog 里是一个普通订阅 sink 调用 `shuttle_publisher #(TResp, CResp)::reply`。两者都建立在普通发布订阅原语和帧头 `corr_id` 之上：请求方分配 id，订阅 nonblocking 应答入口并按 id 路由应答；应答方订阅请求 pattern，用 `publish_now` 加 `NowPolicy::skip` 发布处理函数返回的应答，同时回显 `corr_id`。

## 速览

| 概念 | C++ | SystemVerilog |
|---|---|---|
| 请求方 | `Requester<TReq, TResp, CReq, CResp>` | `shuttle_requester #(TReq, TResp, CReq, CResp)` |
| 未完成请求 | `RequestHandle<TResp>` | `shuttle_request_handle #(TResp)` |
| 应答方注册 | `serve`（blocking / nonblocking / 清理钩子） | `shuttle_subscribe` / `shuttle_subscribe_nb` / `shuttle_subscribe_with_cleanup` |
| 应答发布 | `serve` 内置 | `shuttle_publisher #(TResp, CResp)::reply` |
| 发送 | `send_now`、`send_serial`、`send_ordered`、`send_unordered` | 同样四个方法 |
| 接收 | `recv`、`try_recv`、`wait_for` | `recv`、`try_recv`、`wait_for` |

## 请求方 {#requester}

::: code-group

```cpp [C++]
template <typename TReq, typename TResp, typename CReq = Codec<TReq>,
          typename CResp = Codec<TResp>>
class Requester {
 public:
  Requester(std::string req_topic, std::string resp_topic);

  [[nodiscard]] bool valid() const;
  [[nodiscard]] const std::string& req_topic() const;
  [[nodiscard]] const std::string& resp_topic() const;
  [[nodiscard]] std::uint32_t next_corr_id() const;
  [[nodiscard]] std::size_t inflight() const;
  [[nodiscard]] std::uint64_t stale_responses() const;

  RequestHandle<TResp> send_serial(TReq req, Trigger trig = {}) const;
  RequestHandle<TResp> send_ordered(TReq req, Trigger trig = {}) const;
  RequestHandle<TResp> send_unordered(TReq req, Trigger trig = {}) const;
  RequestHandle<TResp> send_now(TReq req, NowPolicy policy = NowPolicy::defer) const;
};
```

```systemverilog [SystemVerilog]
class shuttle_requester #(type TReq, type TResp, type CReq = TReq, type CResp = TResp)
    extends shuttle_reply_target_;
  function new(string req_topic, string resp_topic);

  function bit valid();
  function string last_error();
  function string req_topic();
  function string resp_topic();
  function int inflight();
  function longint stale_responses();

  function shuttle_request_handle #(TResp) send_now(TReq req, int policy = SHUTTLE_NOW_DEFER);
  function shuttle_request_handle #(TResp) send_serial(TReq req, shuttle_trigger trig = null);
  function shuttle_request_handle #(TResp) send_ordered(TReq req, shuttle_trigger trig = null);
  function shuttle_request_handle #(TResp) send_unordered(TReq req, shuttle_trigger trig = null);
endclass
```

:::

### 构造与关联 id

请求和应答 topic 都必填，且不能相同；否则不会创建任何状态。C++ 的 `Requester` 抛 `std::invalid_argument`，错误文本为 `shuttle: request/response needs two non-empty topic names` 和 `shuttle: request/response topics must differ`。SV 的 `new` 让对象保持 `valid() == false`，写入 `last_error()`，并写一条 debug 日志。构造时，内部请求发布者按具体 topic 校验请求 topic，并绑定到 `TReq`；应答 topic 注册为 `TResp` 的 nonblocking 带类型订阅，具体应答 topic 也绑定到 `TResp`。名称格式错误时，C++ 抛 `TopicPatternError`；类型标签冲突时抛 `TypeMismatchError`。这两个具体 topic 名都在构造时立即绑定，不等首次发布。SV 先注册应答订阅，再构造请求发布者；请求发布者的 `valid()` 为 false 时，SV 退订应答订阅，清掉发布者，并用发布者的 `last_error()` 把构造标记为失败，同时写一条 debug 日志。C++ 构造不存在有意义的无效句柄状态；成功构造后 `valid()` 为 true。SV 的 `valid()` / `last_error()` 报告构造是否完整成功以及原因；即使构造失败，`req_topic()` / `resp_topic()` 也返回保存的名称。

`corr_id` 来自进程级 broker 计数器，跳过 0；C++ 的 `next_corr_id()` 报告下一个值。C++ 和 SV 请求方共用这个序列，所以共用同一个应答 topic 时，两个活跃请求不会拿到同一个 id。请求把 id 写入帧头 `Meta::corr_id`，应答方再把它回显到应答帧。`send_*` 返回的请求句柄上，`corr_id()` 就是分配到的 id。

### 发送

`send_serial` / `send_ordered` / `send_unordered` 走对应的后台发布方式，调用立即返回。`send_now` 在调用方栈上按给定策略运行 `publish_now`，默认策略是 `defer`。四种发送方式都先登记请求句柄槽，再发布帧。因此 nonblocking 应答方若在 `publish_now` 内立即应答，槽位已经存在，应答会直接入队；`send_now` 返回时 `queued()` 已经是 1。返回的句柄通过 `publication()` 暴露请求帧，可查看完成状态、失败、`subscriber_count()` 和 `revoke_requested()`。C++ 发布抛异常时，例如 `send_now` 遇到 `NowPolicy::reject` 或回调异常，异常向调用方传播，不会返回可用句柄。SV 发布失败时，槽位被删掉，`send_*` 返回 `null`，原因写入 `last_error()`；请求可能已经到达目标，失败针对的是完成句柄。

### 应答路由与计数器

应答订阅是类型为 `TResp` 的 nonblocking 入口，在应答方的栈上投递，或在 `publish_now` 中内联执行。C++ 的带类型订阅先解出 `TResp`，再按 `corr_id` 送进对应句柄的队列。SV 由 `shuttle_requester::accept_response_` 先确认 `corr_id` 对应活跃且尚未关闭的句柄，再用 `CResp` 解包，然后交给该句柄的 `push_`。如果应答帧找不到活跃且尚未关闭的句柄（请求可能已超时或被移除，句柄也可能已经关闭，或者应答在句柄关闭之后才发布），就计入 `stale_responses()`，不会悄悄丢掉；SV 不会解码这种帧，接收路径也不会因此抛异常。类型不匹配的应答不是该请求方的目标，根本不会到达这里。`inflight()` 报告活跃请求句柄槽数量，过期槽在发送时清理；SV 关闭的句柄要等下一次 `send_*` 才清理，所以在那之前仍可能被计数。

句柄会留在请求方表里，直到被关闭或清理。SV 没有弱引用，调用方单纯忘掉一个句柄，库无法察觉：用完应调用 `close()` 或 `revoke()`，关闭的句柄会在下一次发送时从表里清除。C++ 丢弃 `RequestHandle` 而不关闭时，句柄槽会过期；槽清理后到达的应答计入 `stale_responses()`。不再等待某个请求时，应显式调用 `close()` 或 `revoke()`。

## 请求句柄 {#request-handle}

::: code-group

```cpp [C++]
template <typename TResp>
class RequestHandle {
 public:
  RequestHandle() = default;
  [[nodiscard]] bool valid() const;
  [[nodiscard]] std::uint32_t corr_id() const;
  [[nodiscard]] Publication publication() const;
  [[nodiscard]] std::size_t queued() const;
  [[nodiscard]] bool closed() const;

  [[nodiscard]] std::optional<TResp> recv();
  [[nodiscard]] std::optional<TResp> recv(weave::duration timeout);
  [[nodiscard]] std::optional<TResp> try_recv();
  std::vector<TResp> wait_for(std::size_t n);
  std::vector<TResp> wait_for(std::size_t n, weave::duration timeout);

  bool revoke();
  void close();
};
```

```systemverilog [SystemVerilog]
class shuttle_request_handle #(type TResp);
  function int unsigned corr_id();
  function shuttle_publication publication();
  function int queued();
  function bit closed();

  function bit try_recv(output TResp msg);
  task automatic recv(output bit ok, output TResp msg, input longint timeout_fs = 0);
  task automatic wait_for(input int n, output TResp out[$], input longint timeout_fs = 0);

  function bit revoke();
  function void close();
endclass
```

:::

### 查询与发布句柄

C++ 默认构造的 `RequestHandle` 上，`valid()` 为 false，`corr_id()` 为 0，`publication()` 无效，`queued()` 为 0，`closed()` 为 true。`queued()` 是当前句柄尚未读取的应答数量；`closed()` 是粘性的关闭标志。`publication()` 返回请求帧的 `Publication`，可用来查看 `failures()`、`subscriber_count()` 和 `revoke_requested()`。请求帧完成后，`done()` 为 true。

SV 的 `corr_id()` 返回本次请求的关联 id，值不为 0。`publication()` 返回请求帧的 `shuttle_publication`，发布成功前为 null；它提供 `subscriber_count()`（全部目标订阅者，不是应答数）、`done()`、`wait_done()` 和 `first_error()`。

### 接收

C++ 的 `recv()` 阻塞到队列里出现应答或句柄被关闭，然后按 FIFO 返回最早的一条。已经入队的应答不会因超时或句柄关闭而变成错误结果：队列和关闭标志在任何阻塞点之前检查。等待任务被 weave 取消时抛 `weave::CancelledError`；句柄上的 `close()` 会让 `recv()` 返回 `std::nullopt`。`recv(timeout)` 先检查队列，再等待至多 `timeout`；超时或句柄已关闭时返回 `std::nullopt`。`timeout <= 0` 表示立即查询。

`try_recv()` 不阻塞，直接取走队首应答；句柄无效、队列为空或句柄已关闭时返回 `std::nullopt`。它不会等待尚未到达的应答。

`wait_for(n)` 阻塞到收满 `n` 条应答，或者句柄被关闭、撤销；后两种情况下返回已收到的部分应答。`wait_for(n, timeout)` 在一次等待共享的截止时间内收集至多 `n` 条应答，不会为每条应答重置截止时间。收满 `n` 条后立即返回；句柄被关闭或截止时间先到时也会提前返回，此时条数少于 `n`，并写一条 debug 日志。等待前先检查队列，已经送达的应答不会因截止时间丢失。

SV 使用输出参数。`recv(ok, msg, timeout_fs)` 把最早一条应答放进 `msg`，并令 `ok = 1`；超时或句柄已关闭时令 `ok = 0`，不改变 `msg`。`timeout_fs = 0` 表示永久等待；检查队列先于截止时间，所以已经入队的应答不会因超时丢失。`try_recv(msg)` 取走队首应答并返回 1；队列为空或句柄已关闭时立即返回 0。`wait_for(n, out, timeout_fs)` 与 C++ 形式语义相同；`timeout_fs = 0` 表示没有截止时间，一直等到收满 `n` 条或句柄关闭。`out` 总是新队列，调用前会先删除旧内容。C++ 无效句柄上的 `recv()` / `wait_for()` 不阻塞，返回 `std::nullopt` 或空 vector；SV 的失败句柄是 `null`，没有 `valid()` 检查；任务取消也直接以取消异常传播，不当作返回状态。

### 关闭与撤销

`close()` 不阻塞，且幂等。它置关闭标志、丢弃已入队的应答（不同于 `Mailbox::close()`，后者的队列仍可读）、唤醒停在阻塞点上的 `recv` 或等待（它们返回空 / `ok == 0`），并把请求句柄槽从请求方的表中删掉。之后到达的应答计入 `stale_responses()`。它不撤销请求帧。

`revoke()` 组合了 `publication().revoke()` 和 `close()`。它先尝试撤销请求帧，并返回帧上 `revoke()` 的结果：帧仍在进行中时，第一次调用把它转入撤销状态并返回 true / 1；帧已经进入终态、正在撤销，或者没有 publication 时为 false / 0。无论结果如何，随后都会关闭句柄。它不阻塞且幂等。先 `close()` 再 `revoke()` 时，C++ 仍会尝试撤销帧，因为它不会因句柄的关闭标志而短路；SV 在句柄已关闭时直接返回 0，不触碰帧。broker 结算已撤销的请求；之后即使还有应答，也会丢弃或计入 `stale_responses()`。

## 应答方 {#responder}

::: code-group

```cpp [C++]
template <typename TReq, typename TResp, typename CReq = Codec<TReq>,
          typename CResp = Codec<TResp>, typename F>
Subscription serve(std::string req_pattern, std::string resp_topic, F&& handler);
template <typename TReq, typename TResp, typename CReq = Codec<TReq>,
          typename CResp = Codec<TResp>, typename F>
Subscription serve(std::string req_pattern, std::string resp_topic,
                   NonBlocking<F> handler);
template <typename TReq, typename TResp, typename CReq = Codec<TReq>,
          typename CResp = Codec<TResp>, typename F, typename R>
Subscription serve(std::string req_pattern, std::string resp_topic,
                   F&& handler, R&& on_cleanup);
template <typename TReq, typename TResp, typename CReq = Codec<TReq>,
          typename CResp = Codec<TResp>, typename F, typename R>
Subscription serve(std::string req_pattern, std::string resp_topic,
                   NonBlocking<F> handler, R&& on_cleanup) = delete;
```

```systemverilog [SystemVerilog]
// A responder is an ordinary subscription callback plus a publisher:
//   shuttle_subscribe / shuttle_subscribe_nb / shuttle_subscribe_with_cleanup
//   shuttle_publisher #(TResp, CResp)::reply(resp, meta)
```

:::

### 注册应答方

C++ 的 `serve<TReq, TResp, CReq, CResp>(req_pattern, resp_topic, handler)` 要求 `handler(const TReq&, const Meta&) -> TResp`，这是 blocking 处理函数，可以挂起。`CReq` 和 `CResp` 的默认取值见页首。nonblocking 重载接受 `nb(handler)`，在发布方栈上同步调用处理函数，处理函数不得阻塞。四参数 `serve` 重载同时要求 `handler(const TReq&, const Meta&) -> TResp` 和 `on_cleanup(const TReq&, const Meta&) -> void`，注册的是 blocking 入口加清理钩子，形式对应 `subscribe` 的三参数重载；nonblocking 处理函数搭配 `on_cleanup` 会被 deleted 重载拒绝。返回的 `Subscription` 是请求注册。应答发布者按 `TResp` 建在 `resp_topic` 上；创建时校验具体名称并绑定 `TResp`，失败时抛 `TopicPatternError` 或 `TypeMismatchError`。

SV 没有应答方接口类，也没有 `serve` 工厂。应答方就是一个普通订阅回调：用 `shuttle_subscribe`、`shuttle_subscribe_nb` 或 `shuttle_subscribe_with_cleanup` 在请求 topic 上注册 `shuttle_sink`、`shuttle_sink_nb` 或 `shuttle_cleanup_sink`，用 `shuttle_packer #(TReq, CReq)::unpack(payload)` 解码请求，再用 `shuttle_publisher #(TResp, CResp)::reply(resp, meta)` 回应答。订阅的类型标签参数取请求类型标签 `shuttle_type_tag #(TReq)::get()`；跨语言应答方也可以直接写 `TReq::type_tag`。sink 持有应答发布者，回调不必实现应答方接口。`shuttle_subscribe` 注册 blocking 入口（`task shuttle_invoke`），它可以消耗仿真时间，运行在后台串行链上。`shuttle_subscribe_nb` 注册 nonblocking 入口（`function void shuttle_invoke_nb`），它在调用方栈上同步执行，包括在 `send_now` 内；这个回调不得进入阻塞点。一次注册只有一个入口；同一个对象同时需要 blocking 和 nonblocking 入口时，要注册两次。

### 请求与应答 topic

请求 `req_pattern` 可以是通配符 pattern；应答 `resp_topic` 是具体 topic。两者都不能为空，字符串也不能相同；否则 C++ 的 `serve` 在创建任何订阅或发布者之前抛 `std::invalid_argument`。应答 topic 若等于请求 pattern，会让串行链死锁，因此这种组合直接拒绝。SV 的订阅按普通路径校验请求 pattern，应答发布者也按普通路径校验应答 topic；`shuttle_requester` 在构造时拒绝相同的 topic 对，手写应答方要自己选不同的名字。

### 应答发布与结算

每个请求把解包后的 `TReq` 和元数据交给处理函数（C++）或 sink（SV）。应答通过 `publish_now` 加 `NowPolicy::skip` / `SHUTTLE_NOW_SKIP` 发布到 `resp_topic`，并带上请求的 `corr_id`；C++ 的 `serve` 直接发布处理函数返回的 `TResp`，SV 调用 `shuttle_publisher #(TResp, CResp)::reply(resp, meta)`。应答 topic 上的 blocking 订阅者绝不会成为应答目标，而是计入 `skipped()`。nonblocking 应答方在 `send_now` 返回之前就已在请求方栈上完成应答；blocking 应答方则在后台串行链上应答。C++ 的应答帧属于内部状态，不暴露其 `Publication`；SV 的 `reply` 返回应答的 `shuttle_publication`。如果请求帧已经撤销、应答被扣留，SV 返回 `null` 并写一条 debug 日志；这不属于错误。发布失败时写一条 error 日志并返回 `null`。

请求一旦撤销，就按撤销规则结算：broker 结算请求目标；撤销之后才计算出的应答不投递，结果以请求帧的终态为准。处理函数抛异常时按普通投递失败规则处理：C++ 中异常成为该请求目标的 `Failure`，不会抛给请求方；SV 没有异常，回调和发布失败都走普通订阅和发布者路径报告。`serve` / `shuttle_subscribe` 从不等待请求完成，也不管理 `RequestHandle` 对象；请求句柄由请求方自己持有。应答投递失败会记日志，或记录在内部应答帧上；除处理函数抛异常（C++）或请求被撤销外，请求目标按正常规则结算。

### 清理钩子

应答方的清理钩子就是普通订阅的清理钩子，附加在 blocking 注册上，结算规则也相同。运行时机、禁止事项和失败结算见[清理钩子](publish.md#清理钩子)。C++ 用带 `on_cleanup` 参数的 `serve` 附加，SV 用 `shuttle_subscribe_with_cleanup` 附加。C++ 钩子收到 `on_cleanup(const TReq&, const Meta&)`；SV 的 `shuttle_cleanup_sink::shuttle_cleanup(payload, meta)` 收到原始请求 payload 和元数据，需要带类型请求时自己解码。

## 失败

C++ 用异常报告这些错误；SV 让请求方或请求句柄保持无效状态（`valid() == false`、`last_error()` 或 `null`），并经普通路径记日志。

### 请求方与请求句柄

| 操作 | 条件 | C++ | SystemVerilog |
|---|---|---|---|
| 请求方构造 | 请求 / 应答 topic 为空或相同 | `std::invalid_argument` | `valid() == false`，写 `last_error()` 和 debug 日志 |
| 请求方构造 | 请求 topic 或应答 pattern 畸形；类型绑定冲突 | `TopicPatternError` / `TypeMismatchError` | `valid() == false`，写 `last_error()` 和 DPI 日志 |
| `send_now` | blocking 目标加 `NowPolicy::reject`、回调异常、编码错误 | 分别抛 `CapabilityError`、原异常、`PublishError` | 返回 `null` 并写 `last_error()`；请求可能已到达目标 |
| `send_serial` / `send_ordered` / `send_unordered` | 发布失败 | 异常向调用方传播 | 返回 `null` 并写 `last_error()` |
| `RequestHandle::recv`、`recv(d)`、`wait_for` / SV 的 `recv`、`wait_for` | 等待任务停在阻塞点期间被取消 | `weave::CancelledError` | 取消沿任务传播 |
| `RequestHandle::try_recv` / `shuttle_request_handle::try_recv` | 队列为空、句柄无效或已关闭 | `std::nullopt` | 返回 0 |
| `RequestHandle::recv(d)` / `wait_for(n, d)` | 截止时间先到 | `std::nullopt` / 应答不足（不抛异常） | `ok == 0` / 应答不足 |
| `RequestHandle::revoke` / `shuttle_request_handle::revoke` | 帧进入终态或正在撤销 | 返回 `false`；句柄仍被关闭 | 返回 `0`；句柄仍被关闭 |
| `shuttle_request_handle::revoke` | 句柄已关闭 | C++ 仍尝试撤销帧 | 直接返回 `0`，不触碰帧 |

### 应答方

| 操作 | 条件 | C++ | SystemVerilog |
|---|---|---|---|
| `serve` | topic 为空或相同 | `std::invalid_argument` | 手写应答方自己保证名称不同 |
| `serve` | pattern 或 topic 畸形；类型冲突 | `TopicPatternError` / `TypeMismatchError` | 订阅 / 发布者路径记日志 |
| `serve` / 应答回调 | 处理函数抛异常 | 请求目标 `failed`，记录在请求句柄的 publication 上；不向请求方抛 | SV 没有异常，失败经发布者 / 订阅路径记录 |
| `serve` 清理钩子重载 / `shuttle_subscribe_with_cleanup` | 撤销时钩子失败（C++ 抛异常；SV 返回非 0） | 目标 `failed`；记录为 `Failure` | 目标 `failed`；记录为 `Failure` |

## 示例

::: code-group

```cpp [C++]
// Responder: blocking entry (may suspend), optional cleanup hook
auto svc = shuttle::serve<Req, Resp>("dev.req", "dev.resp",
    [](const Req& r, const shuttle::Meta&) { return Resp{r.op * 2}; });
auto svc_nb = shuttle::serve<Req, Resp>("dev.rq2", "dev.rs2",
    shuttle::nb([](const Req& r, const shuttle::Meta&) { return Resp{r.op}; }));
auto svc_clean = shuttle::serve<Req, Resp>("dev.rq3", "dev.rs3",
    [](const Req& r, const shuttle::Meta&) { return Resp{r.op}; },
    [](const Req&, const shuttle::Meta&) { /* cleanup: no blocking */ });

// Requester
shuttle::Requester<Req, Resp> client("dev.req", "dev.resp");
auto handle = client.send_serial(Req{21});     // or send_now / send_ordered / send_unordered
auto first = handle.wait_for(1, 1_ms);         // explicit expected count
auto one = handle.recv(1_ms);                  // optional
auto queued = handle.try_recv();               // nonblocking: queued reply or nullopt
auto two = handle.wait_for(2);                 // no deadline: wait for two or close
auto by_deadline = handle.wait_for(2, 1_ms);   // the whole wait shares one deadline
handle.close();                                // stop accepting replies
handle.revoke();                               // close + revoke the request frame
handle.corr_id(); handle.publication(); handle.queued(); handle.closed();
client.inflight(); client.stale_responses();
```

```systemverilog [SystemVerilog]
class Doubler implements shuttle_sink;
  local shuttle_publisher #(XRqResp) pub_;
  function new(string resp_topic);
    pub_ = new (resp_topic);
  endfunction
  virtual task shuttle_invoke(const ref byte payload[], input shuttle_meta meta);
    XRqReq  req  = shuttle_packer #(XRqReq, XRqReq)::unpack(payload);
    XRqResp resp = new();
    #(10ns);                        // a blocking entry may consume time
    resp.data = req.op * 2;
    void'(pub_.reply(resp, meta));
  endtask
endclass

shuttle_subscription svc = shuttle_subscribe("sv.rq.req", new Doubler("sv.rq.resp"),
                                             XRqReq::type_tag);
if (svc == null) $fatal(1, "shuttle_subscribe failed");

shuttle_requester #(XRqReq, XRqResp) rq =
    new("sv.rq.req", "sv.rq.resp");
if (!rq.valid()) $fatal(1, "%s", rq.last_error());
shuttle_request_handle #(XRqResp) handle = rq.send_now(req);  // 应答由 requester 解码
if (handle != null) begin
  bit ok;
  XRqResp reply;
  handle.recv(ok, reply, weave_us(1));
  if (!ok) $fatal(1, "no reply");
end

// A nonblocking responder implements shuttle_sink_nb and registers with
// shuttle_subscribe_nb; a cleanup responder implements shuttle_cleanup_sink and
// registers with shuttle_subscribe_with_cleanup.
shuttle_subscription svc_nb = shuttle_subscribe_nb(
    "sv.rq2.req", new FastDoubler("sv.rq2.resp"), XRqReq::type_tag);
shuttle_subscription svc_clean = shuttle_subscribe_with_cleanup(
    "sv.rq3.req", new CleanDoubler("sv.rq3.resp"), XRqReq::type_tag);
```

:::
