# shuttle 用户指南

[English](user-guide.md) | 简体中文

shuttle 的概念、术语与公开 API。建议在读完 [README](../README.md) 的快速上手之后再读本
文；每条保证背后的设计理由在 [architecture](architecture_zh.md)，DPI 协议在
[backends](backends_zh.md)。

## 执行模型

shuttle 的一切都从一条前提出发：**仿真进程是协程，不是线程。** 任一时刻只有一个进程在
跑，它只在 weave 的显式阻塞点挂起，没有任何东西能抢占它。由此而来的推论，日常都会用到：

- 回调一路跑到下一个挂起点，中间不受打扰。broker 里没有锁，订阅者代码里也不需要。
- "阻塞"指的是*本进程等仿真时间*，不是*线程停摆*。回调里等待，冻住的只有自己。
- `publish_now` 的同步段跑在发布者自己的栈上：发布者不会重入，也不会在那里挂起。

并发编排（任务、时间、事件）全部交给 weave。shuttle 没有自己的时钟和调度器——仿真时间
永远是 `weave::now()`。

## 核心概念

### topic、pattern、type tag

**topic** 是点分的名字（`uart0.tx`）。发布侧只用具体名。订阅侧可以用 NATS 风格的通配
**pattern**：`*` 恰好匹配一段，`>` 匹配任意非空尾巴且必须是最后一段（`uart0.*`、
`uart.>`）。发布名、声明名里写了通配符，抛 `TopicPatternError`。

每个 topic 在首次声明时绑定一个 **type tag**；同一 topic 用不同的 tag 再声明，抛
`TypeMismatchError`。tag 在 C++ 侧是 `SHUTTLE_REFLECT` 给的那个字符串；没写反射的类型回退
为 `typeid(T).name()`（编译器相关，只适合纯 C++ topic）。SV 侧是 `localparam type_tag` /
`type_tag` 实参——跨语言投递要求两边一致。

### 订阅者与入口

**订阅者**就是一次注册的回调。每次注册恰好声明一个**入口**，在注册调用那一刻定死，不是
运行时开关：

| 入口 | C++ 注册 | SV 注册 | 能否消耗仿真时间 |
|---|---|---|---|
| blocking | `subscribe<T>(topic, cb)` | `shuttle_subscribe(topic, sink, tag)` | 能 |
| nonblocking | `subscribe<T>(topic, nb(cb))` | `shuttle_subscribe_nb(topic, sink_nb, tag)` | 不能（零延迟） |

入口决定回调*能在哪里跑*：

- `publish_serial` / `publish_concurrent` 调注册时用的那个入口。
- `publish_now` **只同步调用 nonblocking 入口**（跑在发布者栈上）；blocking 目标先分流
  出去，按 `NowPolicy` 处理。

一次注册 = 一个订阅者 = 一个入口。同一个对象想要两种行为，就注册两次（两个句柄、两套
计数器、各自退订）。

`nb(fn)` 的约定（"这个回调绝不阻塞"）由用户自己守，broker 不做运行时检查。nonblocking
回调若在 `publish_now` 里挂起，挂起的就是发布者自己。

### 三种发布方式

`Publisher<T>`（C++）与 `shuttle_publisher #(T)`（SV）提供同样的三个发布方法。方法名只
表达**调度**；回调用哪个入口由订阅者的注册决定：

| 方式 | 回调在哪里跑 | 顺序 | 句柄 |
|---|---|---|---|
| `publish_now(msg, policy)` | 同步跑在发布者栈上（仅 nonblocking 入口） | 严格 FIFO | 同步段结束后返回 |
| `publish_serial(msg, trig)` | 后台，每 topic 一条串行链 | 每 topic FIFO，按入链顺序 | 立即返回 |
| `publish_concurrent(msg, trig)` | 后台，每订阅者一个任务 | 每 (topic, 订阅者) FIFO；订阅者之间并行 | 立即返回 |

三种方式都在调用那一刻做**快照**：报文拷贝与订阅者集合当场锁死，之后的订阅/退订不改变
本帧发给谁。退订仍然立即生效——快照里的订阅者若在回调运行前退订，这一帧落在 `retired`
终态，而不是 `delivered`。

不同发布方式之间不承诺顺序：同一 topic 的一个 `concurrent` 帧和一个 `serial` 帧可能互
相超车。

**自等待陷阱。** 在回调里向自己的 topic 发布，再对新帧 `wait()`——这样写本身就是死
锁：新帧排在当前帧后面，而当前帧正在等新帧。shuttle 会在等待点诊断出这种情况，经
`weave::fatal` 终止运行。只发布不等待（转发）没有问题；要等待就换一个 topic，或者用
`Mailbox`。

### NowPolicy

`publish_now` 遇到入口为 blocking 的订阅者（无法在发布者栈上调用）时怎么办：

- `NowPolicy::defer`（默认）——交给该 topic 的后台串行链；返回的 `Publication` 会跟踪
  它们的完成。
- `NowPolicy::skip`——从本帧目标集合中去掉；计入 `skipped()` 和 `dropped()` 的
  skipped 分量。
- `NowPolicy::reject`——抛 `CapabilityError`，帧根本不发布（类型绑定、seq、retained
  快照都不动）。

### Publication：每一帧都有账可查

每个目标订阅者恰好落在一个**终态**，两种语言一致：

| 终态 | 含义 |
|---|---|
| `delivered` | 回调跑到结束 |
| `failed` | 回调抛异常 / 帧无法还原成消息 / 投递被取消 / 触发条件失败 |
| `retired` | 快照之后、回调之前退了订 |
| `revoked` | 帧在途时被撤销：没启动，或为撤销而停下 |
| `skipped` | 发布者策略决定不投递（仅 `NowPolicy::skip`） |
| `deferred` | 被 `publish_now` 移交后台串行链（`NowPolicy::defer`） |

`Publication` 句柄把这些都暴露成计数器，不变式有两条：`finished() ≤
subscriber_count()`，`done() ≡ finished() == subscriber_count()`；且
`subscriber_count() + skipped()` 等于本帧的完整目标集。一个订阅者失败不影响其他订阅者；
`result()` 等待全部结束，再抛出第一个失败。`wait()` 返回只说明计数器到位了——先看过
`failures()`（C++）或 `first_error()`（SV）再下结论。

### 帧的标识与 Meta

每次投递都带一份 `Meta`（C++）/ `shuttle_meta`（SV），两边内容一致：

| 字段 | 含义 |
|---|---|
| `topic_name` | 实际发布的具体 topic（通配订阅拿到的也是真名，不是 pattern） |
| `type_tag` | 消息类型 tag |
| `topic_seq` | 每个 topic 一个从 1 起的计数器，由 broker 分配，两种语言、所有 publisher 共用一条序列——`(topic_name, topic_seq)` 就是帧的身份 |
| `corr_id` | 关联 id，由 `Requester` 分配、应答方回显；0 = 无关联。放在帧头里，payload 不需要加字段 |
| `time_fs` | 发布时的仿真时间（飞秒），取自 `weave::now()` |

### retained topic

`set_retained(true)` 让 broker 锁存每个 topic 的最新一帧，新订阅者在注册时立即收到重放
（SV blocking 入口走后台仿真进程异步重放，其余都在注册调用内同步完成）。没有 retained
历史，也没有 QoS 等级。

### Mailbox

**Mailbox** 是带队列的订阅："等下一帧"，而不是"让回调处理每一帧"。它注册的是
nonblocking 入口（内部回调只把帧拷进队列），所以 `publish_now` 会同步填满 mailbox。
mailbox 是普通订阅者：计入 `subscriber_count()`，收 retained 重放，也支持通配 pattern。

有界 mailbox（`SubOptions{max_pending, overflow}`）必须选 `drop_oldest`、
`drop_newest` 或 `reject`——构造时就拒绝 `block`，因为投递回调绝不能阻塞。溢出记账
与订阅记账分开：`overflowed()` 数的是进队后又被丢掉的帧，`Subscription::dropped()` 数的
是根本没到订阅者的帧。

### Requester / serve

请求/应答的语法糖，底下是同一组原语：一个请求 topic、一个应答 topic，关联 id 放在帧
头里。`Requester` 分配 `corr_id`、订阅应答 topic，把应答按 id 分派到每个 `Call` 的队
列；`serve` 订阅请求 topic，调用你的 handler，把返回值连同回显的 id 发出去。请求与应
答 topic 必须不同：应答方在请求回调里发应答，两边共用同一个 topic，串行链必然死锁。

`wait_all(timeout)` 采用"每个目标订阅者恰好应答一次"的约定（`n =
subscriber_count()`）；应答方可能不答时，用 `wait_for(n, timeout)` 或
`recv(timeout)`。

### Trigger

`Trigger` 推迟后台（`serial`/`concurrent`）发布的*启动*时机；快照仍在调用时做，所以
trigger 只决定*何时*，不决定*发给谁*、*发什么*。等待期间的帧不占住 topic 的链——触发时
才入链，所以延迟的 `publish_serial` 不会堵住同 topic 后到的帧（这类帧的投递顺序是入链
顺序，不是发布顺序）。

## 术语表

| 术语 | 定义 |
|---|---|
| topic | 点分的消息名；发布侧用具体名，订阅侧可用通配 pattern |
| pattern | 带通配符的订阅名：`*` = 一段，`>` = 结尾任意段 |
| type tag | 把 topic 绑定到一个消息类型的字符串；来自 `SHUTTLE_REFLECT`（无反射时回退 `typeid` 名）/ SV `type_tag` |
| frame | 一次发布的报文加它的 `Meta`；以 `(topic_name, topic_seq)` 标识 |
| subscriber | 一次注册的回调；一次注册 = 一个订阅者 |
| entry | 回调的能力类别：blocking 或 nonblocking，注册时定死 |
| target set | 按名字 ∩ 类型匹配到本帧的订阅者集合，快照时定死 |
| snapshot | 报文拷贝 + 目标集合，在发布调用时锁定 |
| chain | 每 topic（`serial`）或每订阅者（`concurrent`）的待投递 FIFO |
| terminal state | 一个目标的投递结局：delivered / failed / retired / skipped / deferred |
| publication | 一帧的完成句柄与计数器 |
| retained | 每 topic 锁存最新一帧，订阅时重放 |
| mailbox | 自带队列（有界或无界）的 nonblocking 订阅者 |
| corr_id | 帧头里的关联 id；请求/应答的分派键 |
| backend | `svdpi`（跨语言，跑在仿真器下）或 `systemc`（纯 C++） |

## 公开 API —— C++

头文件都在 `include/shuttle/` 下；包含总头 `<shuttle/shuttle.hpp>` 即可。任何阻塞调用
（`wait`、`recv`、trigger 等待）都需要 weave 任务上下文。

### 声明消息

```cpp
struct UartTx { std::uint32_t addr, data; };
SHUTTLE_REFLECT(UartTx, addr, data)          // 类型 tag "UartTx" + 编解码
SHUTTLE_REFLECT_DERIVED(Pkt, Frame, data)    // 派生类：基类经 Codec<Base> 编解码
```

codec 支持的成员类型：整数、浮点、`bool`、`std::string`、枚举（按底层宽度）、
`std::vector<T>`、`std::array<T,N>`、已注册的嵌套结构体——最多 64 个字段，按声明顺序、
大端编码。没写 `SHUTTLE_REFLECT` 的类型仍可用于纯 C++ topic（零拷贝）；跨语言投递必须有
注册。

### 发布

```cpp
shuttle::Publisher<UartTx> pub("uart0.tx");        // 构造时绑定 topic ↔ 类型

auto h0 = pub.publish_now(msg);                     // 默认 NowPolicy::defer
auto h1 = pub.publish_now(msg, shuttle::NowPolicy::skip);
auto h2 = pub.publish_serial(msg);                  // Trigger {} = 立即开始
auto h3 = pub.publish_serial(msg, shuttle::after(ev));
auto h4 = pub.publish_concurrent(msg, shuttle::after(10_us));

pub.set_retained(true);
pub.topic();                                        // topic 名
```

报文按值传入：prvalue 实参（`publish_serial(Msg{...})`）省掉拷贝直接进帧，不会多拷一次。

### 订阅

```cpp
auto s1 = shuttle::subscribe<UartTx>("uart0.tx",
    [](const UartTx& tx, const shuttle::Meta& m) { /* blocking 入口 */ });

auto s2 = shuttle::subscribe<UartTx>("uart0.*",
    shuttle::nb([](const UartTx& tx, const shuttle::Meta& m) { /* nonblocking 入口 */ }));

auto s3 = shuttle::subscribe_bytes("uart0.>",       // 原始字节，无 codec
    [](const std::vector<std::byte>& b, const shuttle::Meta& m) { });
```

`Subscription`（共享语义；最后一个句柄析构时自动退订）：`unsubscribe()`（幂等，计数器仍
可读）、`valid()`、`topic()`（pattern 原样保留）、`capability()`、`received()`、
`dropped()`。

### 等待发布完成

```cpp
h2.wait();                       // 所有目标结束（需要任务上下文）
if (!h2.wait(1_ms)) { /* 超时 */ }
h2.result();                     // 等待 + 重抛第一个失败

h2.subscriber_count();           // 快照时的目标数（不含 skipped）
h2.finished();                   // 已落终态的目标数
h2.done();                       // finished() == subscriber_count()
h2.skipped(); h2.deferred(); h2.retired();
for (const auto& f : h2.failures()) { /* f.subscriber, f.error */ }
```

### 撤销一帧

`unsubscribe()` 收回的是一个订阅者；`revoke()` 收回的是一帧还在途的发布。它不阻塞、可重
复调用：还没启动的目标永远不会被调用，正在跑的回调在下一个 weave 阻塞点被取消，帧照常走完
`wait()` / `done()`。

```cpp
auto s = shuttle::subscribe_with_cleanup<UartTx>("uart0.tx",
    [](const UartTx& tx, const shuttle::Meta& m) {
      try {
        // ... 中间可能走到 weave 阻塞点 ...
      } catch (const weave::CancelledError&) {
        throw;  // 让清理钩子跑完，再让帧记下这次撤销
      }
    },
    [](const UartTx& tx, const shuttle::Meta& m) { /* 清理钩子，不许阻塞 */ });

if (h2.revoke()) { /* 接受：它当时还在途 */ }
h2.revoke_requested();                  // 撤销被接受过（锁存）
h2.revoked();                           // 记为 revoked 的目标数

shuttle::revoke_topic("uart0.*");       // 所有主题匹配的在途帧
shuttle::revoke_all();                  // 所有在途帧
```

清理钩子是注册的属性（仅 blocking 入口、只跑一次），由撤销方进程在自己这边同步执行，跑在
取消**之前**，只对被调用的那一刻正在回调里的目标触发。`revoke_topic()` / `revoke_all()`
返回本次新推进到撤销中的帧数（重复调用返回 0），并且不等它们结束。

### 触发器

```cpp
shuttle::after(weave_event);        // 粘滞的 weave::Event
shuttle::after(pulse);              // weave::Pulse（边沿语义）
shuttle::after(edge);               // weave::sv::Edge，按名字跨语言
shuttle::after(10_us);              // 仿真延迟
shuttle::after(task);               // 某个 weave 任务到达终态
shuttle::after_all({t1, t2});
shuttle::after_any({t1, t2});       // 必须在任务上下文里构造
```

### Mailbox

```cpp
shuttle::Mailbox<Resp> mb("dev.resp", {16, shuttle::OverflowPolicy::drop_oldest});
auto item = mb.recv();              // 阻塞；排空后关闭抛 MailboxClosed
auto maybe = mb.recv(1_ms);         // std::optional；nullopt = 超时
auto now   = mb.try_recv();         // 不阻塞，不抛异常
mb.size(); mb.closed(); mb.received(); mb.overflowed(); mb.subscription();
mb.close();                         // 幂等；已入队的帧仍可读
shuttle::mailbox_bytes("raw.>");    // 字节 mailbox
```

### 请求 / 应答

```cpp
// 应答方（任意多个，任意语言）
shuttle::serve<Req, Resp>("dev.req", "dev.resp",
    [](const Req& r, const shuttle::Meta&) { return Resp{...}; });      // blocking 入口
shuttle::serve<Req, Resp>("dev.req", "dev.resp", shuttle::nb(handler)); // nonblocking

// 请求方
shuttle::Requester<Req, Resp> client("dev.req", "dev.resp");
auto call = client.send_serial(Req{21});        // 也有 send_now / send_concurrent
auto rsps = call.wait_all(1_ms);                // n = 请求帧的 subscriber_count()
auto rsp  = call.recv(1_ms);                    // 等一个应答，optional
call.wait_for(2, 1_ms); call.cancel();          // 不再接收回执
call.revoke();                                  // 同一件事加上撤销请求帧
call.corr_id(); call.publication(); call.queued(); call.cancelled();
client.inflight(); client.stale_responses();
```

### 内省

```cpp
shuttle::broker::topics();                       // 至少发布过一帧的 topic
auto info = shuttle::broker::topic_info("uart0.tx");
// info->published / delivered / dropped / retired / skipped / failed /
//      deferred / subscriber_count / type_tag / retained
```

### 异常

这些异常都派生自 `shuttle::ShuttleError`（它本身继承 `std::runtime_error`）：`PublishError`（类型绑
定冲突、编码失败）、`CapabilityError`（`NowPolicy::reject`）、`TypeMismatchError`、
`TopicPatternError`（通配符误用）、`DecodeError`、`MailboxClosed`、
`MailboxOverflowError`。

## 公开 API —— SystemVerilog

编译 `sv/shuttle_pkg.sv`（在 `weave_pkg.sv` 和 `simlog_pkg.sv` 之后），然后
`import shuttle_pkg::*;`。常量与 C++ 枚举一一对应（`SHUTTLE_NOW_DEFER`、
`SHUTTLE_CAP_BLOCKING`、`SHUTTLE_TRIG_DELAY` 等）。

### 声明消息

```systemverilog
class UartTx;
  logic [31:0] addr;
  logic [31:0] data;
  `shuttle_reflect_begin(UartTx)
    `shuttle_field(addr, shuttle_u32)
    `shuttle_field(data, shuttle_u32)
  `shuttle_reflect_end
endclass
```

reflect 宏生成 `type_tag`、`pack`、`unpack` 和 codec 接口，字节布局与 C++ 逐字节一致。
codec 辅助类：`shuttle_u8/u16/u32/u64`、`shuttle_i8/i16/i32/i64`、`shuttle_f32/f64`、
`shuttle_bool`、`shuttle_string`；继承用 `` `shuttle_base(Base) ``。手写 codec 遵循同一
约定（`{>>{...}}` 流式打包，字符串带 32 位长度前缀）。

### 发布

```systemverilog
shuttle_publisher #(UartTx) pub = new("uart0.tx");

shuttle_publication h0 = pub.publish_now(tx);                    // SHUTTLE_NOW_DEFER
shuttle_publication h1 = pub.publish_now(tx, SHUTTLE_NOW_SKIP);
shuttle_publication h2 = pub.publish_serial(tx);                 // trig = null：立即开始
shuttle_publication h3 = pub.publish_serial(tx, shuttle_trigger::after_delay(10_000));
shuttle_publication h4 = pub.publish_concurrent(tx, shuttle_trigger::after_edge(clk_edge));

pub.set_retained(1);
pub.reply(resp, req_meta);        // 应答方简写：回显 req_meta.corr_id
```

`publish_*` 失败返回 `null`（原因看 `shuttle_c_last_error()`；`serial`/`concurrent`
还会打一条 error 日志）。

### 订阅

```systemverilog
class Monitor implements shuttle_sink;                 // blocking 入口
  virtual task invoke(input byte payload[], input shuttle_meta meta);
    UartTx tx = UartTx::unpack(payload);
  endtask
endclass

class FastMon implements shuttle_sink_nb;              // nonblocking 入口
  virtual function void invoke_nb(input byte payload[], input shuttle_meta meta);
  endfunction
endclass

Monitor mon = new;
FastMon fast = new;
shuttle_subscription sub  = shuttle_subscribe("uart0.tx", mon, UartTx::type_tag);
shuttle_subscription subn = shuttle_subscribe_nb("uart0.*", fast, UartTx::type_tag);
sub.unsubscribe();                // 幂等
```

### 等待与触发器

```systemverilog
h2.wait_done();                   // 阻塞本进程；timeout_fs = 0 表示一直等
h2.wait_done(1_000_000);          // 单位飞秒
h2.done(); h2.subscriber_count(); h2.finished();
h2.skipped(); h2.deferred(); h2.retired();
h2.first_error();                 // "" = 无失败（SV 没有异常）

shuttle_trigger::after_delay(fs);        // 仿真延迟
shuttle_trigger::after_pub(h);           // 另一个 Publication 完成
shuttle_trigger::after_edge(new("clk")); // weave 边沿，按名字
```

### 撤销一帧

撤销经由框架自己掌握的等待点打进 SV 回调：对一个还在途的发布调 `wait_done()` 会立刻返回
`SHUTTLE_WAIT_CANCELLED`，同一回调里之后的每个 `wait_done()` / `wait()` 都继续带着这次取消。
卡在普通 `#delay` 或 SV event 的 `@` 上的回调中断不了，撤销只能等它返回。两种情况都不用声明
任何东西：目标一律记 `revoked`，`shuttle_serve` 的 adapter 会丢掉撤销之后才算出来的回执，被
撤销的请求永远不会被回答。

```systemverilog
class Mon implements shuttle_cleanup_sink;             // blocking 入口 + 清理钩子
  shuttle_publication gate;                           // 这个回调等的另一帧
  virtual task invoke(input byte payload[], input shuttle_meta meta);
    UartTx tx = UartTx::unpack(payload);
    gate.wait_done();                                 // 该帧被撤销时这次等待被取消
    // ...
  endtask
  virtual function void cleanup(input byte payload[], input shuttle_meta meta);
    // 在撤销方进程里跑、在取消之前跑：不许消耗时间，必须幂等
  endfunction
endclass

shuttle_subscription sub = shuttle_subscribe_with_cleanup("uart0.tx", mon, UartTx::type_tag);
h2.revoke();  h2.revoked();  h2.revoke_requested();
shuttle_revoke_topic("uart0.*");  shuttle_revoke_all();
```

从不等待任何东西的回调会照常跑完——帧确实到了；而在 `#delay` 里应答的服务仍会被记成
`revoked`，它算出的回执被扣下。

### Mailbox

```systemverilog
shuttle_mailbox mb = new("dev.resp", Resp::type_tag, 16,
                         SHUTTLE_OVERFLOW_DROP_OLDEST);
bit ok; byte payload[]; shuttle_meta meta;
mb.recv(ok, payload, meta);              // 阻塞；第三个实参给超时
if (mb.try_recv(payload, meta)) ...;     // 非阻塞
mb.size(); mb.received(); mb.overflowed(); mb.closed(); mb.close();
```

### 请求 / 应答

```systemverilog
class Doubler implements shuttle_responder_nb #(Req, Resp);
  virtual function Resp respond_nb(input Req req, input shuttle_meta meta);
    return ...;
  endfunction
endclass

Doubler doubler = new;
shuttle_serve #(Req, Resp) svc = shuttle_serve #(Req, Resp)::nonblocking(
    "dev.req", "dev.resp", doubler);     // ::nonblocking 在调用方栈上跑 respond_nb

// blocking 形态从 task 里应答，因此可以先消耗仿真时间；回执仍是回调的返回值，只是从后台链上到达。
class SlowDoubler implements shuttle_responder #(Req, Resp);
  virtual task respond(input Req req, input shuttle_meta meta, output Resp resp);
    #(10ns);
    resp = ...;
  endtask
endclass

shuttle_serve #(Req, Resp) slow = shuttle_serve #(Req, Resp)::blocking(
    "dev.slow.req", "dev.slow.resp", new SlowDoubler);

// ::with_cleanup 带上撤销时、释放 responder 之前执行的钩子；handler 实现
// shuttle_cleanup_responder（respond 加 cleanup），钩子拿到的是 respond 手上那份已解码的请求。
class GuardedDoubler implements shuttle_cleanup_responder #(Req, Resp);
  virtual task respond(input Req req, input shuttle_meta meta, output Resp resp);
    resp = ...;
  endtask
  virtual function void cleanup(input Req req, input shuttle_meta meta);
    // 释放 respond 占用的东西；在撤销进程里、cancel 之前执行
  endfunction
endclass

shuttle_serve #(Req, Resp) guarded = shuttle_serve #(Req, Resp)::with_cleanup(
    "dev.guard.req", "dev.guard.resp", new GuardedDoubler);

shuttle_requester #(Req, Resp) client = new("dev.req", "dev.resp");
shuttle_call #(Resp) call = client.send_serial(req);   // 也有 send_now / send_concurrent
Resp out[$];
call.wait_all(out, 1ms);                 // 还有 wait_for(n, out, timeout)、recv(...)
call.cancel();                           // 不再接收回执
call.revoke();                           // 一并撤销请求帧
call.corr_id(); call.publication(); call.cancelled();
client.inflight(); client.stale_responses(); client.last_error();
```

### 对象引用

codec 子集是*跨语言*的约束：SV 和 C++ 类型系统不同，要跨边界的消息只能带两边都能编码
的字段——这是必须接受、绕开设计就行的限制。语言内部本不该有这层限制，可一个带队列、
嵌套句柄或 interface 的 SV 类就是没法编码成值消息。**对象引用**补上这个缺口：对象留在
SV 侧，帧里只带一个 4 字节的内部 id（tag 默认 `$typename(T)`），于是这个 topic 和普通
topic 一样工作——名字 ∩ 类型匹配、retained 重放、trigger、顺序语义全都照旧。跨语言的
另一端也可以把它当不透明数据转发，只有持有对象的一侧才解析 id。

独立的封装有 `shuttle_ref_publisher #(T)`、`shuttle_ref_subscription #(T)`
（`::blocking` / `::with_cleanup` / `::nonblocking` 工厂，配 `shuttle_ref_sink` /
`shuttle_ref_cleanup_sink` / `shuttle_ref_sink_nb`）和 `shuttle_ref_mailbox #(T)`。值消息里要捎带引用，用
`typedef shuttle_ref_codec #(T) alias;` 加 `` `shuttle_field(f, alias) ``。生命周期动词
只有 `free(obj)` 和 `clear()`；id 单调递增，绝不复用。

## 该选哪个原语

| 你想要 | 用 |
|---|---|
| 立即投递，跑在我栈上，绝不挂起 | `publish_now` + nonblocking 订阅者 |
| 混合订阅者的有序投递 | `publish_serial` |
| 并行投递，慢订阅者不拖累别人 | `publish_concurrent` |
| 条件满足后再投递 | 任一后台方式 + `Trigger` |
| 在我进程里"等到 N 帧" | `Mailbox` |
| 带超时的问答 | `Requester` + `serve` |
| 迟到者也能拿到最新值 | retained topic |
| 旁观一个 topic，不关心类型 | `subscribe_bytes` / `shuttle_mailbox` |
