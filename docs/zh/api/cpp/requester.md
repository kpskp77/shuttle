# 请求与应答 {#requester}

**头文件：** `<shuttle/requester.hpp>`

`Requester<TReq, TResp>` 是请求 / 应答的请求方；`Call<TResp>` 是一次未完成的请求；`serve` / `serve_with_cleanup` 是应答方。两者都建立在普通发布订阅原语和帧头 `corr_id` 之上：`Requester` 分配 id，订阅一个 nonblocking 应答入口，并按 id 路由回复；`serve` 订阅请求模式，再用 `publish_now` + `NowPolicy::skip` 发布处理函数的答案，同时回显 `corr_id`。

## 速览

| 符号 | 挂起 | 可取消 | 失败 |
|---|---|---|---|
| `Requester<TReq, TResp>(req_topic, resp_topic)` | 否 | — | `std::invalid_argument`（topic 为空或相同）；`TopicPatternError`；`TypeMismatchError` |
| `Requester::valid()` / `req_topic()` / `resp_topic()` / `next_corr_id()` / `inflight()` / `stale_responses()` | 否 | — | 有效句柄上不抛异常 |
| `Requester::send_serial(req, trig)` / `send_ordered(req, trig)` / `send_unordered(req, trig)` / `send_now(req, policy)` | 否（返回 `Call`；`send_now` 执行同步段） | — | 空句柄抛 `std::logic_error`；`send_now` 的发布错误向外传播；后台失败记在调用的 publication 上 |
| `Call<TResp>()` | 否 | — | 空句柄（查询安全） |
| `Call::valid()` / `corr_id()` / `publication()` / `queued()` / `cancelled()` | 否 | — | 不抛异常 |
| `Call::recv()` | 是，直到有回复或取消 | 是 | 空句柄返回 `nullopt`；等待任务被取消时抛 `weave::CancelledError` |
| `Call::recv(timeout)` | 有截止时间 | 是 | 超时或取消返回 `std::nullopt`；`weave::CancelledError` |
| `Call::wait_for(n, timeout)` / `wait_all(timeout)` | 有截止时间 | 是 | 超时或取消时返回较少的回复；`weave::CancelledError` |
| `Call::cancel()` | 否 | — | 幂等；空句柄安全 |
| `Call::revoke()` | 否 | — | 帧进入终态或正在撤销时返回 `false`；幂等 |
| `serve<TReq, TResp>(pattern, resp_topic, handler, opts)` | 否 | — | `std::invalid_argument`；`TopicPatternError`；`TypeMismatchError` |
| `serve<TReq, TResp>(..., nb(handler), opts)` | 否 | — | 同上（nonblocking 注册） |
| `serve_with_cleanup<TReq, TResp>(..., handler, on_cleanup, opts)` | 否 | — | 同上；钩子失败在撤销时记录 |

```cpp
template <typename TReq, typename TResp>
class Requester {
 public:
  Requester(std::string req_topic, std::string resp_topic);

  [[nodiscard]] bool valid() const;
  [[nodiscard]] const std::string& req_topic() const;
  [[nodiscard]] const std::string& resp_topic() const;
  [[nodiscard]] std::uint32_t next_corr_id() const;
  [[nodiscard]] std::size_t inflight() const;
  [[nodiscard]] std::uint64_t stale_responses() const;

  Call<TResp> send_serial(TReq req, Trigger trig = {}) const;
  Call<TResp> send_ordered(TReq req, Trigger trig = {}) const;
  Call<TResp> send_unordered(TReq req, Trigger trig = {}) const;
  Call<TResp> send_now(TReq req, NowPolicy policy = NowPolicy::defer) const;
};

template <typename TResp>
class Call {
 public:
  Call() = default;
  [[nodiscard]] bool valid() const;
  [[nodiscard]] std::uint32_t corr_id() const;
  [[nodiscard]] Publication publication() const;
  [[nodiscard]] std::size_t queued() const;
  [[nodiscard]] bool cancelled() const;

  [[nodiscard]] std::optional<TResp> recv();
  [[nodiscard]] std::optional<TResp> recv(weave::duration timeout);
  std::vector<TResp> wait_for(std::size_t n, weave::duration timeout);
  std::vector<TResp> wait_all(weave::duration timeout);

  bool revoke();
  void cancel();
};

template <typename TReq, typename TResp, typename F>
Subscription serve(std::string req_pattern, std::string resp_topic, F&& handler,
                   SubOptions opts = {});
template <typename TReq, typename TResp, typename F>
Subscription serve(std::string req_pattern, std::string resp_topic,
                   NonBlocking<F> handler, SubOptions opts = {});
template <typename TReq, typename TResp, typename F, typename R>
Subscription serve_with_cleanup(std::string req_pattern, std::string resp_topic,
                                F&& handler, R&& on_cleanup, SubOptions opts = {});
```

## 契约

### Requester

- **构造。** 请求和应答 topic 都必填，且不能相同；否则在创建任何状态之前抛 `std::invalid_argument`（`shuttle: request/response needs two non-empty topic names`、`shuttle: request/response topics must differ`）。请求 topic 按具体 topic 校验，并经内部请求发布者绑定到 `TReq`；应答 topic 作为 `TResp` 的 nonblocking 带类型订阅注册（具体应答 topic 同时绑定到 `TResp`）。名称畸形抛 `TopicPatternError`，标签冲突抛 `TypeMismatchError`。构造没有“无效句柄”状态；成功构造后 `valid()` 为 true。
- **关联 id。** `corr_id` 由进程级 broker 计数器分配，跳过 0（`next_corr_id()` 报告下一个值）。C++ 与 SV 请求方共用这个序列，共享应答 topic 的两个活跃调用不会拿到同一个 id。id 写进请求帧的 `Meta::corr_id`，`serve` 再把它回显到应答帧。`send_*` 返回的 `Call` 的 `corr_id()` 就是分配到的 id。
- **发送。** `send_serial` / `send_ordered` / `send_unordered` 走对应的后台发布方式，立即返回；`send_now` 在调用方栈上按给定策略（默认 `defer`）执行 `publish_now`。四种方式都先把调用槽登记进表，再发布帧；因此 nonblocking 应答方在 `publish_now` 内立即回答时，调用槽已经存在，回复直接入队；`send_now` 返回时 `queued()` 已经是 1。返回的 `Call` 的 `publication()` 是请求帧句柄，可查完成、失败和 `subscriber_count()`。发布抛异常时（例如 `send_now` 遇到 `NowPolicy::reject` 或回调异常），异常向调用方传播，不会返回可用调用。
- **回复路由。** 应答订阅是 `TResp` 的 nonblocking 入口。回复帧解包为 `TResp`，按 `corr_id` 送进对应调用的队列。id 找不到活跃调用的帧（超时、被移除、已取消，或者取消后才发布）计入 `stale_responses()`，不会悄悄丢掉；接收路径也不因它们抛异常。类型不匹配的应答不会到达该请求方（不是目标）。`inflight()` 报告活跃调用槽数量（过期槽在发送时清理）。`stale_responses()` 统计每条找不到活跃且未取消调用的回复。
- **生命周期。** `Call` 通过请求方的表保持调用槽存活；只要请求方和表存在，应答订阅就保持注册。丢弃 `Call` 而不取消，调用槽会过期；槽清理后到达的回复计入 stale。不再等待某个调用时，显式调用 `cancel()` 或 `revoke()`。

### Call

- **查询。** 默认构造的 `Call` `valid()` 为 false；此时 `corr_id()` 为 0，`publication()` 无效，`queued()` 为 0，`cancelled()` 为 true。无效调用上的 `recv()` / `wait_for()` / `wait_all()` 不阻塞，分别返回 `std::nullopt` / 空 vector。`queued()` 是当前未读回复数，`cancelled()` 是粘性取消标志。
- **`recv()`** 阻塞到有回复入队或者调用被取消，然后按 FIFO 返回最早一条。它不会把已经入队的回复变成超时或取消：队列和取消标志的检查先于进入阻塞点。等待任务被 weave 取消时抛 `CancelledError`；调用 `cancel()` 则让它返回 `std::nullopt`。
- **`recv(timeout)`** 先检查队列，再最多等 `timeout`；超时或调用已取消时返回 `std::nullopt`。`timeout <= 0` 是立即查询。
- **`wait_for(n, timeout)`** 在一个整次调用共享的截止时间内收集最多 `n` 条回复，截止时间不按每条回复重置。收满 `n` 条就返回；调用被取消或截止先到也提前返回，此时条数少于 `n`，并写一条 debug 日志。等待前先检查队列，已经送达的回复不会因截止而丢失。
- **`wait_all(timeout)`** 等价于 `wait_for(subscriber_count(), timeout)`：期望条数取请求帧的 `subscriber_count()`（没有 publication 句柄时为 0），发布时已经固定。它假定每个目标恰好回答一次；可能不回答的应答方要用 `recv` 或 `wait_for`。被撤销的帧仍保留固定快照计数；缺少的答案表现为超时，而不是无限等待。
- **`cancel()`** 不阻塞，且幂等。它置取消标志、清空队列中的回复、唤醒停在阻塞点上的 `recv` / 等待（它们返回空），并从请求方的表里移除调用槽；之后到达的回复计入 `stale_responses()`。它不撤销请求帧。
- **`revoke()`** 是 `publication().revoke()` 加 `cancel()`：它先尝试撤销请求帧（返回帧的 `revoke()` 结果：只有本次新接受撤销才为 `true`；帧已经进入终态、正在撤销或者没有 publication 时为 `false`），然后无论结果如何都取消调用。它不阻塞且幂等；先 `cancel()` 再 `revoke()` 仍会尝试撤销帧（C++ 不会因为调用的取消标志而短路；SV 会短路，见 [SV API](../sv/requester.md#request-and-response)）。被撤销的请求由 broker 结算，之后即使有回复也会被丢弃或计入 stale。
- **`publication()`** 返回请求帧的 `Publication`；可以用它查看 `failures()`、`subscriber_count()` 和 `revoke_requested()`。请求帧完成后 `done()` 为 true。

### serve

- **Topic。** 请求 `req_pattern` 可以是订阅模式（允许通配符）；应答 `resp_topic` 是具体 topic。两者都不能为空，且字符串不能相同；否则在创建任何订阅或发布者之前抛 `std::invalid_argument`。应答 topic 等于请求模式会让串行链死锁，所以直接拒绝。
- **处理函数形态。** `serve<TReq, TResp>(req_pattern, resp_topic, handler)` 要求 `handler(const TReq&, const Meta&) -> TResp`，这是 blocking 处理函数，可以到达阻塞点。nonblocking 重载接受 `nb(handler)`，在发布方栈上同步调用，处理函数不得进入阻塞点。`serve_with_cleanup` 同时要求 `handler(const TReq&, const Meta&) -> TResp` 和 `on_cleanup(const TReq&, const Meta&) -> void`，它注册 blocking 入口加清理钩子，对应 `subscribe_with_cleanup`。
- **注册与回复。** 返回的 `Subscription` 是请求注册；应答发布者为 `TResp` 建在 `resp_topic` 上（校验具体名称并绑定 `TResp`，失败时抛 `TopicPatternError` / `TypeMismatchError`）。每个请求把解包后的 `TReq` 和元数据交给处理函数，再通过 `publish_now` + `NowPolicy::skip` 把返回的 `TResp` 发布到 `resp_topic`，同时带上请求的 `corr_id`；因此应答 topic 上的 blocking 订阅者绝不会成为回复目标（计入 `skipped()`）。撤销后的请求按撤销规则处理：broker 结算请求目标，撤销之后才计算出的回复不会作为回复投递（以请求帧的终态为准）。处理函数异常按普通投递失败规则处理：成为该请求目标的 `Failure`，不会抛给请求方。
- **清理钩子。** `serve_with_cleanup` 携带 `on_cleanup(const TReq&, const Meta&)`。撤销命中时，它在撤销进程里、处理任务于下一个 weave 内阻塞点取消之前运行，收到解码后的请求和元数据；它不能阻塞，必须幂等，并释放处理函数获取的资源。没有 nonblocking 清理变体。钩子抛异常时记为该目标的 `Failure`。
- **没有请求方状态。** `serve` 从不等待请求完成，也不管理 `Call` 对象；调用由请求方自己持有。应答帧自己的计数器属于内部状态（它的 `Publication` 不暴露）；应答投递失败记在这个内部帧上，请求目标除非处理函数抛异常，否则按正常规则结算。

## 失败

| 操作 | 条件 | 结果 |
|---|---|---|
| `Requester` 构造 | 请求 / 应答 topic 为空或相同 | `std::invalid_argument` |
| `Requester` 构造 | 请求 topic 或应答模式畸形；类型绑定冲突 | `TopicPatternError` / `TypeMismatchError` |
| `send_now` | blocking 目标加 `NowPolicy::reject`、回调异常、编码错误 | 分别抛 `CapabilityError`、原异常、`PublishError` |
| `Call::recv`、`recv(d)`、`wait_for`、`wait_all` | 等待任务停在阻塞点期间被取消 | `weave::CancelledError` |
| `Call::recv(d)` / `wait_for(d)` / `wait_all(d)` | 截止时间先到 | `std::nullopt` / 回复不足（不抛异常） |
| `Call::revoke` | 帧进入终态或正在撤销 | 返回 `false`；调用仍被取消 |
| `serve` | topic 为空或相同 | `std::invalid_argument` |
| `serve` | 模式或 topic 畸形；类型冲突 | `TopicPatternError` / `TypeMismatchError` |
| `serve` | 处理函数抛异常 | 请求目标 `failed`，记录在请求方的调用 publication 上；不向请求方抛 |
| `serve_with_cleanup` | 撤销时钩子抛异常 | 目标 `failed`；记录为 `Failure` |

## 示例

```cpp
// Responder: blocking entry (may suspend), optional cleanup hook
auto svc = shuttle::serve<Req, Resp>("dev.req", "dev.resp",
    [](const Req& r, const shuttle::Meta&) { return Resp{r.op * 2}; });
auto svc_nb = shuttle::serve<Req, Resp>("dev.rq2", "dev.rs2",
    shuttle::nb([](const Req& r, const shuttle::Meta&) { return Resp{r.op}; }));
auto svc_clean = shuttle::serve_with_cleanup<Req, Resp>("dev.rq3", "dev.rs3",
    [](const Req& r, const shuttle::Meta&) { return Resp{r.op}; },
    [](const Req&, const shuttle::Meta&) { /* cleanup: no blocking */ });

// Requester
shuttle::Requester<Req, Resp> client("dev.req", "dev.resp");
auto call = client.send_serial(Req{21});       // or send_now / send_ordered / send_unordered
auto rsps = call.wait_all(1_ms);               // n = request subscriber_count()
auto one = call.recv(1_ms);                    // optional
auto two = call.wait_for(2, 1_ms);
call.cancel();                                 // stop accepting replies
call.revoke();                                 // cancel + revoke the request frame
call.corr_id(); call.publication(); call.queued(); call.cancelled();
client.inflight(); client.stale_responses();
```
