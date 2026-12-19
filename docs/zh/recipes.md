# 常见任务

这里按任务列出常用写法。每条只点出关键规则，完整签名见 [C++](api/cpp.md) 与 [SystemVerilog](api/sv.md) 参考页。

## 发布第一帧

publisher 在构造时绑定 topic 和类型。下面的 blocking 订阅者可以等待，示例里只记录收到的内容。

```cpp
#include <shuttle/shuttle.hpp>

struct UartTx { std::uint32_t addr, data; };
SHUTTLE_REFLECT(UartTx, addr, data)

shuttle::Publisher<UartTx> pub("uart0.tx");
auto sub = shuttle::subscribe<UartTx>("uart0.tx",
    [](const UartTx& tx, const shuttle::Meta&) { /* 处理 tx */ });

auto h = pub.publish_serial(UartTx{0x10, 0xA5});
h.result();                 // 等所有目标完成，并重抛第一个失败
```

`publish_serial` 在每个 topic 上按 FIFO 投递。投递在后台 weave 任务里执行，所以 blocking 订阅者即使消耗仿真时间，也不会卡住发布者。

## 跨语言边界

两边声明必须编出相同的字节序列：字段相同、顺序相同、类型标签相同。

```cpp
struct UartTx { std::uint32_t addr, data; };
SHUTTLE_REFLECT(UartTx, addr, data)              // 类型标签 "UartTx"
```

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

依次编译 `weave_pkg.sv`、`simlog_pkg.sv`、`sv/shuttle/shuttle_pkg.sv`，再编译 testbench。之后两边都可以在 `uart0.tx` 上发布和订阅，帧由 `svdpi` 后端搬运。没有 `SHUTTLE_REFLECT` 的类型仍可在 C++ 组件之间使用，但过不了语言边界。

## 选发布方式

| 方式 | 同步段 | 投递 |
| --- | --- | --- |
| `publish_now(msg)` | 有，跑在调用者栈上 | nonblocking 入口就地调用；blocking 目标按 `NowPolicy` 处理（默认 `defer` 交给后台链，`skip` 计入 skipped，`reject` 抛异常） |
| `publish_serial(msg)` | 无 | 每 topic 一条串行 FIFO，后台执行 |
| `publish_ordered(msg)` | 无 | 每个（topic, 订阅者）一条链，慢订阅者不拖累别人 |
| `publish_unordered(msg)` | 无 | 每个目标一个独立任务；不挂链，也不保证顺序 |

入口能力由注册决定：C++ 写 `subscribe(nb(fn))`，SV 写 `shuttle_subscribe_nb`。发布调用不会为了让某个目标接住而改写入口能力。

## 等投递完成并读计数器

```cpp
h.wait();                       // 每个目标都到达终态
if (!h.wait(1_ms)) { /* 超时 */ }
h.result();                     // 等待，并重抛第一个失败
h.subscriber_count(); h.finished(); h.done();
h.skipped(); h.deferred(); h.retired(); h.revoked();
for (const auto& f : h.failures()) { /* f.subscriber, f.error */ }
```

被撤销的帧同样会结束，所以也能满足等待。失败不会跨帧汇总；要读失败，就从自己保留的句柄上取。SV 侧被撤销的 `wait_done()` 返回 `SHUTTLE_WAIT_CANCELLED`；`first_error()` 返回空串表示没有失败。

## 只等想要的那批帧

```cpp
std::size_t n = shuttle::wait_topic("uart0.*");   // 本次调用时 active 的帧
shuttle::wait_all();                              // 所有 active 帧
if (!shuttle::wait_all(1_ms)) { /* 到期 */ }
```

两种批量等待都在调用时对 active 集合拍一份快照，只等这份快照。之后再发布的帧不在其中。如果在投递回调里调用 `wait_all()`，进程必然致命，因为快照包含正在投递的那一帧；`wait_topic()` 只有在 pattern 覆盖该帧时才会致命。诊断在进入第一个阻塞点之前完成，经 `weave::fatal` 结束运行。

## 等到 topic 安静

```cpp
shuttle::quiesce_topic("uart0.*");   // 没有匹配的 active 帧
shuttle::quiesce_all();              // 没有任何 active 帧
if (!shuttle::quiesce_all(1_ms)) { /* 到期时仍忙 */ }
```

quiesce 会循环取新快照，而不是把一次快照放大。只有某一轮看到匹配集合为空才返回，所以持续发布的系统可以让不带超时的 quiesce 一直等下去。它不取消，也不撤销任何帧。

## 留住最新值

```cpp
pub.set_retained(true);
pub.publish_serial(UartTx{0x13, 0x01});

// 之后才订阅也能拿到：
auto late = shuttle::subscribe<UartTx>("uart0.tx",
    [](const UartTx& tx, const shuttle::Meta&) { /* 收到 retained 帧 */ });
```

retained 为每个 topic 锁存一帧，在注册时重放。C++ 订阅者和 SV nonblocking 入口同步收到；SV blocking 入口异步收到。没有历史，也没有 QoS 等级。

## 用 mailbox 缓冲帧

```cpp
auto mb = shuttle::mailbox<Resp>("dev.resp", {16, shuttle::OverflowPolicy::drop_oldest});
auto item  = mb.recv();        // 阻塞；排空并关闭后抛 MailboxClosed
auto maybe = mb.recv(1_ms);    // std::optional；超时为 nullopt
auto now   = mb.try_recv();    // 不阻塞，不抛异常
mb.close();                    // 幂等；已入队的项仍可读
```

mailbox 是订阅者加队列，构造上就是 nonblocking。它计入 `subscriber_count()`，遵守通配 pattern，也接收 retained 重放。有界 mailbox 必须在 `drop_oldest`、`drop_newest`、`reject` 中选一个；`OverflowPolicy::block` 在构造时就被拒绝。溢出记在 `overflowed()`，不记在 `Subscription::dropped()`。

## 带超时的问答

```cpp
// 应答方，语言不限，可以有多个
shuttle::serve<Req, Resp>("dev.req", "dev.resp",
    [](const Req& r, const shuttle::Meta&) { return Resp{/* ... */}; });

// 请求方
shuttle::Requester<Req, Resp> client("dev.req", "dev.resp");
auto call = client.send_serial(Req{21});
auto rsps = call.wait_all(1_ms);   // 最多收 subscriber_count() 个应答
auto one  = call.recv(1_ms);       // 收一个，std::optional
call.cancel();                     // 不再接收应答
call.revoke();                     // 连请求帧一起撤销
```

应答 topic 和 `corr_id` 只是约定，broker 并不理解它们。requester 不会隐式取消；要停就显式调用 `cancel()` 或 `revoke()`。SV 侧请求方用 `shuttle_requester` 和 `shuttle_call`；应答方是注册在请求 topic 上的普通 `shuttle_sink` / `shuttle_sink_nb` / `shuttle_cleanup_sink`，在回调里调用 `shuttle_publisher #(Resp)::reply(resp, meta)` 应答。

## 稍后投递

```cpp
auto h1 = pub.publish_serial(msg, shuttle::after(10_us));     // 仿真延时
auto h2 = pub.publish_serial(msg, shuttle::after(ev));        // 粘性 weave Event
auto h3 = pub.publish_serial(msg, shuttle::after_all({t1, t2}));

shuttle::Gate gate(shuttle::after(10_us));
auto h4 = pub.publish_serial(msg, gate.trigger());
gate.fire();                                                   // 立即放行；重复调用返回 false
```

trigger 在发布时随快照一起固定。`fire()` 的含义是“条件成立”，被放行的帧正常投递。另一个动词是 `h.revoke()`：只结算、不投递，共享同一个 trigger 的其他帧不受影响。SV 里裸的 `shuttle_trigger` 就是一个只能放行、没有其他条件的 gate。

## 撤销在途的帧

```cpp
auto sub = shuttle::subscribe_with_cleanup<UartTx>("uart0.tx",
    [](const UartTx& tx, const shuttle::Meta& m) {
      try {
        // ... 可能到达 weave 内阻塞点 ...
      } catch (const weave::CancelledError&) {
        throw;   // 先跑 cleanup 钩子，再记录撤销
      }
    },
    [](const UartTx&, const shuttle::Meta&) { /* 清理钩子：不许阻塞 */ });

if (h.revoke()) { /* 在途时被接受 */ }
shuttle::revoke_topic("uart0.*");    // 匹配 topic 上所有在途帧
shuttle::revoke_all();
```

还没启动的目标立即结算为 `revoked`。停在 weave 内阻塞点的目标在那里被取消。处于 weave 外阻塞的回调——SV 的普通 `#delay`、SV 事件上的 `@`——会先把那段跑完；shield 保护段落永远不会被取消，回调在等它的代理时在代理处被打断，段落自己在下面跑完。两者仍记为 `revoked`，算出的应答会被丢掉。cleanup 钩子在取消之前运行，不能阻塞。SV 侧看不到专门的撤销异常，只能看到一次被取消的等待。

## 诊断挂死

最常见的首个故障，是回调等待一帧，而能投递这一帧的只有它自己。`serial` 和 `ordered` 都按链 FIFO：在回调里向自己的 topic 发布，再调用 `wait()`，构造上就是死锁。shuttle 在等待处诊断，带等待图经 `weave::fatal` 结束运行。`unordered` 不挂链，所以回调可以向自己的 topic 发布，并等到那一帧完成。

另一种合法写法是向自己的 topic 发布但不等待，也就是转发。需要等待就换一个 topic，或者用 mailbox。运行打出了通过标记却显得很慢，可能是半死锁：比较 `finished()` 和 `subscriber_count()`。

## 查看 broker 状态

```cpp
shuttle::broker::topics();                        // 至少发布过一次的 topic
auto info = shuttle::broker::topic_info("uart0.tx");
// published、delivered、dropped、retired、skipped、failed、revoked、deferred、
// subscriber_count、type_tag、retained
```

topic 和订阅者两级都满足 `dropped = retired + skipped + failed + revoked`。计数器对不上时，沿着这个等式查是哪一层丢了帧。
