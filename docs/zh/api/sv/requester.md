# 请求与应答 {#request-and-response}

## 应答请求

SV 没有应答接口类，也没有 `serve` 工厂。应答方就是普通的订阅回调：在请求 topic 上用
`shuttle_subscribe`、`shuttle_subscribe_nb` 或 `shuttle_subscribe_with_cleanup` 注册
`shuttle_sink` / `shuttle_sink_nb` / `shuttle_cleanup_sink`，通过 `TReq::unpack(payload)` 解出请求，
再调用 `shuttle_publisher #(TResp)::reply(resp, meta)` 应答。sink 自己持有应答发布者；回调不需要实现
任何应答接口。

```systemverilog
class Doubler implements shuttle_sink;
  local shuttle_publisher #(XRqResp) pub_;
  function new(string resp_topic);
    pub_ = new (resp_topic);
  endfunction
  virtual task invoke(input byte payload[], input shuttle_meta meta);
    XRqReq  req  = XRqReq::unpack(payload);
    XRqResp resp = new();
    #(10ns);                        // a blocking entry may consume time
    resp.data = req.op * 2;
    void'(pub_.reply(resp, meta));
  endtask
endclass

shuttle_subscription sub = shuttle_subscribe(
    "sv.rq.req", new Doubler("sv.rq.resp"), XRqReq::type_tag);
if (sub == null) $fatal(1, "%s", shuttle_c_last_error_());
```

- **入口形态。** `shuttle_subscribe` 注册 blocking 入口（`task invoke`），它可以消耗仿真时间，运行在后台链上。`shuttle_subscribe_nb` 注册 nonblocking 入口（`function void invoke_nb`），调用发生在调用方栈上（包括 `send_now` 内部），不能进入阻塞点。`shuttle_subscribe_with_cleanup` 注册带清理钩子的 blocking 入口。一次注册只对应一个入口；同一个对象需要两种入口时注册两次。
- **应答。** `shuttle_publisher #(TResp)::reply(resp, meta)` 通过 `publish_now` 加 `SHUTTLE_NOW_SKIP` 发布到应答 topic，把 `meta.corr_id` 写进应答帧的 `shuttle_meta::corr_id`，并返回应答的 `shuttle_publication`。因此 nonblocking 回调在 `send_now` 返回之前就在请求方栈上回答，blocking 回调从后台链回答。应答 topic 上的 blocking 入口绝不会成为回复目标，会计入 `skipped()`。返回 `null` 并写一条 debug 行（不是 error）表示请求帧已被撤销，应答被扣下；发布失败则写 error 行并返回 `null`。
- **校验。** 订阅按普通路径校验请求模式，应答发布者按普通路径校验应答 topic。请求 topic 和应答 topic 必须不同：在请求回调里向同一个 topic 发布应答，会让串行链死锁。`shuttle_requester` 在构造时拒绝相等的两个名字；手写应答方需要自己选择不同的名字。
- **清理钩子。** 通过 `shuttle_subscribe_with_cleanup` 注册 `shuttle_cleanup_sink`。它的 `cleanup(payload, meta)` 收到原始请求载荷和元数据，在撤销方进程里运行，位置在回调于下一个 weave 内阻塞点取消之前；它不能阻塞，必须幂等，需要带类型请求时自行解码载荷。没有 nonblocking 清理钩子。
- **失败。** SV 没有异常。注册和发布失败走普通的订阅和发布者路径报告；回调不向框架返回状态。

## 请求方与调用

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

### 调用方法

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

## 请求 / 应答示例

```systemverilog
class Doubler implements shuttle_sink;
  local shuttle_publisher #(XRqResp) pub_;
  function new(string resp_topic);
    pub_ = new (resp_topic);
  endfunction
  virtual task invoke(input byte payload[], input shuttle_meta meta);
    XRqReq  req  = XRqReq::unpack(payload);
    XRqResp resp = new();
    #(10ns);                        // a blocking entry may consume time
    resp.data = req.op * 2;
    void'(pub_.reply(resp, meta));
  endtask
endclass

shuttle_subscription svc = shuttle_subscribe("sv.rq.req", new Doubler("sv.rq.resp"),
                                             XRqReq::type_tag);
if (svc == null) $fatal(1, "%s", shuttle_c_last_error_());

shuttle_requester #(XRqReq, XRqResp) rq = new("sv.rq.req", "sv.rq.resp");
if (!rq.valid()) $fatal(1, "%s", rq.last_error());
shuttle_call #(XRqResp) call = rq.send_now(req);
if (call != null) begin
  bit ok;
  XRqResp reply;
  call.recv(ok, reply, weave_us(1));
  if (!ok) $fatal(1, "no reply");
end

// nonblocking sink 实现 shuttle_sink_nb，用 shuttle_subscribe_nb 注册；带清理钩子的 sink
// 实现 shuttle_cleanup_sink，用 shuttle_subscribe_with_cleanup 注册。
shuttle_subscription svc_nb = shuttle_subscribe_nb(
    "sv.rq2.req", new FastDoubler("sv.rq2.resp"), XRqReq::type_tag);
shuttle_subscription svc_clean = shuttle_subscribe_with_cleanup(
    "sv.rq3.req", new CleanDoubler("sv.rq3.resp"), XRqReq::type_tag);
```
