# C++ API

这里是 C++ 公开接口的全貌。头文件都在 `include/shuttle/` 下，包含总头 `<shuttle/shuttle.hpp>` 即可。任何阻塞调用（`wait`、`recv`、trigger 等待）都需要 weave 任务上下文。

## 声明消息

```cpp
struct UartTx { std::uint32_t addr, data; };
SHUTTLE_REFLECT(UartTx, addr, data)          // 类型 tag "UartTx" + 编解码
SHUTTLE_REFLECT_DERIVED(Pkt, Frame, data)    // 派生类：基类经 Codec<Base> 编解码
```

codec 支持的成员类型有整数、浮点、`bool`、`std::string`、枚举（按底层宽度）、`std::vector<T>`、`std::array<T,N>` 和已注册的嵌套结构体。最多 64 个字段，按声明顺序以大端编码。没写 `SHUTTLE_REFLECT` 的类型仍可用于纯 C++ topic（零拷贝）；跨语言投递必须先注册。

## 发布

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

报文按值传入：prvalue 实参（`publish_serial(Msg{...})`）会直接放进帧，省掉一次拷贝。

## 订阅

```cpp
auto s1 = shuttle::subscribe<UartTx>("uart0.tx",
    [](const UartTx& tx, const shuttle::Meta& m) { /* blocking 入口 */ });

auto s2 = shuttle::subscribe<UartTx>("uart0.*",
    shuttle::nb([](const UartTx& tx, const shuttle::Meta& m) { /* nonblocking 入口 */ }));

auto s3 = shuttle::subscribe_bytes("uart0.>",       // 原始字节，无 codec
    [](const std::vector<std::byte>& b, const shuttle::Meta& m) { });
```

`Subscription` 是共享句柄，最后一个句柄析构时会自动退订。它提供 `unsubscribe()`（幂等，退订后计数器仍可读）、`valid()`、`topic()`（pattern 原样保留）、`capability()`、`received()`、`dropped()` 和 `revoked()`。

## 等待发布完成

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

## 一次等多个帧

```cpp
std::size_t n = shuttle::wait_topic("uart0.*");  // 调用时在途的帧
shuttle::wait_all();                              // 所有在途帧
if (!shuttle::wait_all(1_ms)) { /* 到期 */ }
```

两者都在调用时对 `Broker::active_pubs` 拍一份快照，只等这份快照，之后发布的帧不在其中。`wait_topic` 返回快照里的帧数；带超时的形式到期时返回 false。被撤销的帧仍然会结束，因此也能满足等待。失败不会聚合；要读失败，仍从自己保留的句柄上取 `failures()`。

在投递回调里调用 `wait_all()` 永远等不完：快照必然包含这个回调正在投递的帧。它会经 `weave::fatal` 结束运行。`wait_topic()` 只有在 pattern 命中该帧时才会如此；等待无关 topic 则合法。

## 等到一个 topic 安静下来

```cpp
shuttle::quiesce_topic("uart0.*");   // 匹配的帧都不在途
shuttle::quiesce_all();              // 没有任何在途帧
if (!shuttle::quiesce_all(1_ms)) { /* 到期时仍未安静 */ }
```

quiesce 不是快照等待。每一轮都重新取快照并等完，下一轮再检查调用挂起期间发布的帧；只有某一轮看到匹配集合为空才返回。因此持续发布的系统可以让不带超时的 quiesce 一直等下去；带超时的形式在截止时仍有匹配帧在途，就返回 false。两种形式都不取消、不撤销任何帧。自等待规则和批量等待相同：投递回调里的 `quiesce_all()`，或者 `quiesce_topic()` 的 pattern 覆盖当前投递帧时，都会致命；quiesce 无关 topic 则合法。

## 撤销一帧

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

哪些目标会被打断、够不到的目标怎么办、计数器怎么记，两种语言是同一套规则，见[概念](../concepts.md#撤销一帧的语义)；本节只给 C++ 的写法。

## 触发器

```cpp
shuttle::after(weave_event);        // 粘滞的 weave::Event
shuttle::after(pulse);              // weave::Pulse（边沿语义）
shuttle::after(edge);               // weave::sv::Edge，按名字跨语言
shuttle::after(10_us);              // 仿真延迟
shuttle::after(task);               // 某个 weave 任务到达终态
shuttle::after_all({t1, t2});
shuttle::after_any({t1, t2});       // 必须在任务上下文里构造

shuttle::Gate gate(shuttle::after(10_us));   // "条件，或我手动 fire()"
auto h = pub.publish_serial(msg, gate.trigger());
gate.fire();                                 // 立即放行；重复调用返回 false
```

## Mailbox

```cpp
// 工厂是唯一的创建方式：构造函数是私有的
auto mb = shuttle::mailbox<Resp>("dev.resp", {16, shuttle::OverflowPolicy::drop_oldest});
auto item = mb.recv();              // 阻塞；排空后关闭抛 MailboxClosed
auto maybe = mb.recv(1_ms);         // std::optional；nullopt = 超时
auto now   = mb.try_recv();         // 不阻塞，不抛异常
mb.size(); mb.closed(); mb.received(); mb.overflowed(); mb.subscription();
mb.close();                         // 幂等；已入队的帧仍可读
shuttle::mailbox_bytes("raw.>");    // 字节 mailbox
```

## 请求 / 应答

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
call.revoke();                                  // 同一件事，外加撤销请求帧
call.corr_id(); call.publication(); call.queued(); call.cancelled();
client.inflight(); client.stale_responses();
```

## 内省

```cpp
shuttle::broker::topics();                       // 至少发布过一帧的 topic
auto info = shuttle::broker::topic_info("uart0.tx");
// info->published / delivered / dropped / retired / skipped / failed /
//      revoked / deferred / subscriber_count / type_tag / retained
```

## 异常

这些异常都派生自 `shuttle::ShuttleError`（它本身继承 `std::runtime_error`）：`PublishError`（编码失败、载荷长度超限、`publish_now` 嵌套超过重入上限）、`CapabilityError`（`NowPolicy::reject`）、`TypeMismatchError`（类型绑定冲突）、`TopicPatternError`（通配符误用）、`DecodeError`、`MailboxClosed`、`MailboxOverflowError`。
