# 请求与应答 {#request-and-response}

## 速览

- `shuttle_requester #(TReq, TResp)` — 请求方句柄：分配关联 id、订阅应答 topic，并追踪活跃调用。
- `shuttle_call #(TResp)` — 一次未完成的请求及其回复队列。
- `shuttle_sink` / `shuttle_sink_nb` / `shuttle_cleanup_sink` 加 `shuttle_publisher::reply` — 应答方
  由普通订阅和发布者组成。

## 应答请求

SV 没有应答方接口类，也没有 `serve` 工厂。应答方就是一个普通订阅回调：用 `shuttle_subscribe`、
`shuttle_subscribe_nb` 或 `shuttle_subscribe_with_cleanup` 在请求 topic 上注册
`shuttle_sink`、`shuttle_sink_nb` 或 `shuttle_cleanup_sink`，用 `TReq::unpack(payload)` 解码请求，
再用 `shuttle_publisher #(TResp)::reply(resp, meta)` 回应答。sink 持有应答发布者；回调不需要实现
应答方接口。

`shuttle_subscribe` 注册 blocking 入口（`task invoke`），它可以消耗仿真时间，运行在后台串行链上。
`shuttle_subscribe_nb` 注册 nonblocking 入口（`function void invoke_nb`），它在调用方栈上同步执行，
包括在 `send_now` 内；这个回调不得进入阻塞点。`shuttle_subscribe_with_cleanup` 注册带清理钩子的
blocking 入口。一次注册只有一个入口；同一个对象同时需要 blocking 和 nonblocking 入口时，要注册
两次。

`shuttle_publisher #(TResp)::reply(resp, meta)` 用 `publish_now` 加 `SHUTTLE_NOW_SKIP` 在应答 topic
上发布，把 `meta.corr_id` 回显到应答帧的 `shuttle_meta::corr_id`，并返回应答的
`shuttle_publication`。因此 nonblocking 回调在 `send_now` 返回之前就已在请求方栈上回答；blocking
回调则在后台串行链上回答。应答 topic 上的 blocking 订阅者绝不会成为回复目标，而是计入
`skipped()`。返回 null 并写一条 debug 日志表示请求帧已撤销、答案被扣留，这种情况不是错误；发布
失败会写 error 并返回 null。

订阅按普通路径校验请求模式，应答发布者也按普通路径校验应答 topic。请求和应答 topic 必须不同：
在请求回调里向同一个 topic 发回应答会锁死串行链。`shuttle_requester` 在构造时拒绝相同的 topic 对；
手写应答方要自己选不同的名字。

清理应答方实现 `shuttle_cleanup_sink`，并用 `shuttle_subscribe_with_cleanup` 注册。它的
`cleanup(payload, meta)` 收到原始请求 payload 和元数据，在撤销进程里运行，位置早于回调在下一个
weave 内阻塞点被取消；它不得阻塞，必须幂等。需要带类型请求时，钩子自己解码 payload。没有
nonblocking 清理钩子。

SV 没有异常。注册失败和发布失败都走普通订阅和发布者路径报告；回调不会向框架返回状态。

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

### 构造与关联 id

`new(req_topic, resp_topic)` 校验两个 topic：非空且互不相同。出错时，对象保持
`valid() == false`，写入 `last_error()`，并写一条 debug 日志。成功时，它把应答 topic 注册为类型为
`TResp` 的 nonblocking 入口，过滤标签用 `TResp::type_tag`，并让 `valid()` 为 true。
`valid()` / `last_error()` 报告构造是否完整成功以及失败原因；即使构造失败，`req_topic()` /
`resp_topic()` 也返回保存的名称。

`corr_id` 来自 `shuttle_c_take_corr_id_()`，它和 C++ 请求方共用 broker 级序列。值与 0 无关：0
留给没有关联的帧。调用槽在发布之前就登记到请求方的表里，所以同步应答方的回复能找到它。发布
失败时，调用槽被删掉，`send_*` 返回 `null`，原因写入 `last_error()`；请求可能已经到达目标，失败
针对的是完成句柄。

应答订阅是 nonblocking 入口，在应答方栈上投递，或者内联在 `publish_now` 中，所以接收回复只做
记账：解包 `TResp`，按 `corr_id` 路由，放进调用队列或计入 stale。找不到对应调用的帧，包括未知
调用或已取消调用，会被丢弃并计入 `stale_responses()`。类型不匹配的应答不是请求方的目标，不会
到达这里。`inflight()` 报告请求方调用表里活跃槽的数量；取消的调用要等下一次 `send_*` 才会清理，
所以在那之前仍可能被计数。

### 发送与调用生命周期

`send_now(req, policy)` 用 `publish_now` 发布，默认策略为 `SHUTTLE_NOW_DEFER`。它返回调用；失败时
返回 `null`，原因放在 `last_error()`。nonblocking 应答方的回复在 `send_now` 返回时已经入队。
`send_serial(req, trig)` 走后台串行发布，立即返回调用，回复稍后按 `corr_id` 路由。
`send_ordered(req, trig)` 走后台发布，按订阅者保持 FIFO。`send_unordered(req, trig)` 为每个目标
启动独立任务，不保证顺序。

调用会留在请求方表里，直到被取消或清理。`publication()` 是请求帧句柄；发布成功前为 null。它
提供 `subscriber_count()`（`wait_all()` 期望的回复数）、`done()`、`wait_done()` 和
`first_error()`。SV 没有弱引用，调用方单纯忘掉一个调用，库无法察觉：用完应调用 `cancel()` 或
`revoke()`；取消的调用会在下一次发送时从表里清除。

### 接收

`corr_id()` 返回本次请求的关联 id，值不为 0。`publication()` 返回请求帧的
`shuttle_publication`，发布成功前为 null。`queued()` 是当前调用尚未读取的回复数；`cancelled()`
是粘性取消标志。

`recv(ok, msg, timeout_fs)` 把最早一条回复放进 `msg`，并令 `ok = 1`。超时或取消时令 `ok = 0`，
不改变 `msg`。`timeout_fs = 0` 表示永久等待。检查队列先于截止时间，所以已经入队的回复不会因
超时丢失。

`wait_for(n, out, timeout_fs)` 在一次等待共享的截止时间内收集至多 `n` 条回复，不会为每条回复
重置截止时间。截止先到或调用被取消时，返回的回复少于 `n` 条。`out` 总是新队列：调用前会先删除
旧内容。

`wait_all(out, timeout_fs)` 等价于
`wait_for(publication().subscriber_count(), out, timeout_fs)`，`publication()` 为 null 时取
`n = 0`。它假定每个目标恰好回答一次；可能不回答的应答方应使用 `wait_for` 或 `recv`。

### 取消与撤销

`cancel()` 停止接收回复：置取消标志，删除已入队的回复，关闭唤醒通知但不挂起，并唤醒停在阻塞点
的 `recv` 或等待，让它们返回 `ok = 0`。之后到达的回复计入 stale。它幂等。

调用已取消时，`revoke()` 直接返回 0，不触碰帧。否则，如果 publication 有效，它先调用
`publication().revoke()`，再调用 `cancel()`，并返回帧上 `revoke()` 的结果：本次新接受撤销返回
`1`，帧已经进入终态或正在撤销返回 `0`。调用层面的 `revoke()` 幂等。

## 示例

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

// A nonblocking responder implements shuttle_sink_nb and registers with
// shuttle_subscribe_nb; a cleanup responder implements shuttle_cleanup_sink and
// registers with shuttle_subscribe_with_cleanup.
shuttle_subscription svc_nb = shuttle_subscribe_nb(
    "sv.rq2.req", new FastDoubler("sv.rq2.resp"), XRqReq::type_tag);
shuttle_subscription svc_clean = shuttle_subscribe_with_cleanup(
    "sv.rq3.req", new CleanDoubler("sv.rq3.resp"), XRqReq::type_tag);
```
