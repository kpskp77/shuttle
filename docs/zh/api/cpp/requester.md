# 请求与应答 {#requester}

**头文件：** `<shuttle/requester.hpp>`

`Requester<TReq, TResp>` 负责请求 / 应答中的请求方；`Call<TResp>` 表示一次未完成的请求；
`serve` / `serve_with_cleanup` 负责应答方。两者都建立在普通发布订阅原语和帧头 `corr_id`
之上。`Requester` 分配 id，订阅一个 nonblocking 应答入口，再按 id 路由回复；`serve` 订阅请求模式，
用 `publish_now` 加 `NowPolicy::skip` 发布处理函数的答案，同时回显 `corr_id`。

## 速览

- `Requester<TReq, TResp>` — 持有某个请求 / 应答 topic 对的请求发布者和应答订阅，追踪活跃调用。
- `Call<TResp>` — 一次未完成的请求及其回复队列。
- `serve` / `serve_with_cleanup` — 注册应答方的请求处理函数，并把每个答案发布到应答 topic。

## Requester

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
```

### 构造

请求和应答 topic 都必填，且不能相同。否则构造在创建任何状态之前抛出 `std::invalid_argument`，
错误文本分别是 `shuttle: request/response needs two non-empty topic names` 和
`shuttle: request/response topics must differ`。请求 topic 按具体 topic 校验，并由内部请求发布者
绑定到 `TReq`。应答 topic 注册为 `TResp` 的 nonblocking 带类型订阅；具体应答 topic 也会绑定到
`TResp`。名称畸形抛 `TopicPatternError`，标签冲突抛 `TypeMismatchError`。构造没有有意义的无效句柄
状态；成功构造后 `valid()` 为 true。

### 关联 id 与发送

`corr_id` 来自进程级 broker 计数器，跳过 0；`next_corr_id()` 报告下一个值。C++ 和 SV 请求方共用
这个序列，所以共享应答 topic 的两个活跃调用不会拿到同一个 id。请求把 id 写入帧头
`Meta::corr_id`，`serve` 再把它回显到应答帧。`send_*` 返回的 `Call` 上，`corr_id()` 就是分配到的
id。

`send_serial` / `send_ordered` / `send_unordered` 走对应的后台发布方式，调用立即返回。
`send_now` 在调用方栈上按给定策略运行 `publish_now`，默认策略是 `defer`。四种发送方式都先登记
调用槽，再发布帧。因此 nonblocking 应答方若在 `publish_now` 内立即回答，调用槽已经存在，回复会
直接入队；`send_now` 返回时 `queued()` 已经是 1。返回的 `Call` 上，`publication()` 是请求帧句柄，
可以查看完成状态、失败和 `subscriber_count()`。发布抛异常时，例如 `send_now` 遇到
`NowPolicy::reject` 或回调异常，异常向调用方传播，不会返回可用调用。

### 回复路由

应答订阅是类型为 `TResp` 的 nonblocking 入口。回复帧解包成 `TResp` 后，按 `corr_id` 送进对应调用
的队列。id 找不到活跃调用时，例如调用已超时、被移除、已取消，或者回复在取消之后才发布，该回复
计入 `stale_responses()`，不会悄悄丢掉；接收路径也不会因它抛异常。类型不匹配的应答不是该请求方的
目标，根本不会到达这里。`inflight()` 报告活跃调用槽数量，过期槽在发送时清理。
`stale_responses()` 统计所有找不到活跃且未取消调用的回复。

### 生命周期

`Call` 通过请求方的表保持调用槽存活；只要请求方和表活着，应答订阅就保持注册。丢弃 `Call` 而不
取消，调用槽会过期，槽清理后到达的回复计入 stale。不再等待某个调用时，应显式调用 `cancel()` 或
`revoke()`。

## Call

```cpp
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
```

### 查询

默认构造的 `Call` 上，`valid()` 为 false，`corr_id()` 为 0，`publication()` 无效，
`queued()` 为 0，`cancelled()` 为 true。在无效调用上调用 `recv()`、`wait_for()` 或
`wait_all()` 不会阻塞，分别返回 `std::nullopt` 或空 vector。`queued()` 是当前调用尚未读取的回复
数量。`cancelled()` 是粘性的取消标志。

### 接收

`recv()` 阻塞到队列里出现回复或者调用被取消，然后按 FIFO 返回最早的一条。已经入队的回复不会
因为超时或取消而变成错误：队列和取消标志在任何阻塞点之前检查。等待任务被 weave 取消时抛
`weave::CancelledError`；调用 `cancel()` 会让 `recv()` 返回 `std::nullopt`。

`recv(timeout)` 先检查队列，再等待至多 `timeout`。超时或调用已取消时返回 `std::nullopt`。
`timeout <= 0` 表示立即查询。

`wait_for(n, timeout)` 在一次调用共享的截止时间内收集至多 `n` 条回复，不会为每条回复重置截止
时间。收满 `n` 条后立即返回；调用被取消或截止时间先到时也会提前返回，此时条数少于 `n`，并写
一条 debug 日志。等待前先检查队列，已经送达的回复不会因截止时间丢失。

`wait_all(timeout)` 等价于 `wait_for(subscriber_count(), timeout)`：期望条数取请求帧的
`subscriber_count()`，没有 publication 句柄时为 0，在发布时固定。它假定每个目标恰好回答一次；
可能不回答的应答方应改用 `recv` 或 `wait_for`。被撤销的帧仍保留固定的快照计数，缺少的答案表现为
超时，不会无限等待。

### 取消与撤销

`cancel()` 不阻塞，且幂等。它会置取消标志、清空已入队的回复、唤醒停在阻塞点上的 `recv` 或等待
（它们返回空），并把调用槽从请求方的表中删掉。之后到达的回复计入 `stale_responses()`。它不撤销
请求帧。

`revoke()` 组合了 `publication().revoke()` 和 `cancel()`。它先尝试撤销请求帧，并返回帧上
`revoke()` 的结果：只有本次新接受撤销时为 `true`；帧已经进入终态、正在撤销，或者没有
publication 时为 `false`。无论结果如何，随后都会取消调用。它不阻塞且幂等；先 `cancel()` 再
`revoke()` 仍会尝试撤销帧，因为 C++ 不会因调用的取消标志而短路，SV 则会短路，见
[SV API](../sv/requester.md#request-and-response)。被撤销的请求由 broker 结算，之后即使还有回复，
也会被丢弃或计入 stale。

### 发布句柄

`publication()` 返回请求帧的 `Publication`，可用来查看 `failures()`、`subscriber_count()` 和
`revoke_requested()`。请求帧完成后，`done()` 为 true。

## serve

```cpp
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

### topic 与处理函数

请求 `req_pattern` 可以是订阅模式，允许通配符；应答 `resp_topic` 是具体 topic。两者都不能为空，
字符串也不能相同。否则在创建任何订阅或发布者之前抛出 `std::invalid_argument`。应答 topic 若等于
请求模式，会让串行链死锁，因此这种组合直接拒绝。

`serve<TReq, TResp>(req_pattern, resp_topic, handler)` 要求
`handler(const TReq&, const Meta&) -> TResp`，这是 blocking 处理函数，可以挂起。nonblocking
重载接受 `nb(handler)`，在发布方的栈上同步调用处理函数，处理函数不得阻塞。
`serve_with_cleanup` 同时要求 `handler(const TReq&, const Meta&) -> TResp` 和
`on_cleanup(const TReq&, const Meta&) -> void`，注册的是 blocking 入口加清理钩子，形式对应
`subscribe_with_cleanup`。

### 注册与回复

返回的 `Subscription` 是请求注册。应答发布者为 `TResp` 建在 `resp_topic` 上，创建时校验具体名称并
绑定 `TResp`，失败时抛 `TopicPatternError` 或 `TypeMismatchError`。每个请求把解包后的 `TReq` 和
元数据交给处理函数；处理函数返回的 `TResp` 通过 `publish_now` 加 `NowPolicy::skip` 发布到
`resp_topic`，并带上请求的 `corr_id`。因此应答 topic 上的 blocking 订阅者绝不会成为回复目标，而是
计入 `skipped()`。撤销后的请求按撤销规则处理：broker 结算请求目标，撤销之后才计算出的回复不会
作为回复投递，以请求帧的终态为准。处理函数抛异常时按普通投递失败规则处理，异常成为该请求目标的
`Failure`，不会抛给请求方。

### 清理钩子

`serve_with_cleanup` 携带 `on_cleanup(const TReq&, const Meta&)`。撤销命中时，钩子在撤销进程里运行，
时机早于处理任务在下一个 weave 内阻塞点处被取消的时刻；钩子收到解码后的请求和元数据。钩子不得
阻塞，必须幂等，并释放处理函数获取的资源。没有 nonblocking 清理变体。钩子抛异常时，异常记为该
目标的 `Failure`。

### 应答方边界

`serve` 从不等待请求完成，也不管理 `Call` 对象；调用由请求方自己持有。应答帧的计数器属于内部
状态，它的 `Publication` 不暴露给用户。应答投递失败会记日志，或记录在这个内部帧上；请求目标除非
处理函数抛异常，否则按正常规则结算。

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
