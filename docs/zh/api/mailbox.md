# Mailbox {#mailbox}

**C++ 头文件：** `<shuttle/mailbox.hpp>` ·
**SV package：** `shuttle_pkg`（`shuttle_mailbox`、`shuttle_mailbox_bytes`、`shuttle_mailbox_item`）

mailbox 是带队列的订阅者：它把“每帧都跑回调”换成“等下一帧”。它注册一个 nonblocking 入口，入口只负责把帧推进队列。因此它和普通订阅者一样进入目标集合、参与计数，队列本身独立于 broker 状态。C++ 提供 `Mailbox<T>` 和 `mailbox_bytes`；SystemVerilog 用 `shuttle_mailbox #(T, C)` 和 `shuttle_mailbox_bytes` 对应它们，二者都是建立在 `shuttle_subscribe_nb` 上的纯 SV 队列，不需要 DPI mailbox 入口。

## 速览

| 概念 | C++ | SystemVerilog |
|---|---|---|
| 带类型 mailbox | `Mailbox<T>` | `shuttle_mailbox #(T, C)` |
| 原始 mailbox | `mailbox_bytes` | `shuttle_mailbox_bytes` |
| 队列项 | `MailboxItem<T>` | `shuttle_mailbox_item #(T)` |
| 溢出策略 | `OverflowPolicy::{drop_oldest,drop_newest,reject}` | `SHUTTLE_OVERFLOW_DROP_OLDEST`、`SHUTTLE_OVERFLOW_DROP_NEWEST` |
| 接收 | `recv`、`recv(timeout)`、`try_recv` | `recv(ok, item, timeout_fs)`、`try_recv(item)` |
| 关闭与查询 | `close`、`valid`、`closed`、`size`、`received`、`overflowed` | `close`、`valid`、`closed`、`size`、`received`、`overflowed` |

## Mailbox

::: code-group

```cpp [C++]
enum class OverflowPolicy { drop_oldest, drop_newest, reject };

template <typename T>
struct MailboxItem {
  T value;
  Meta meta;
};

template <typename T>
class Mailbox {
 public:
  Mailbox() = default;
  [[nodiscard]] bool valid() const;

  MailboxItem<T> recv();
  std::optional<MailboxItem<T>> recv(weave::duration timeout);
  [[nodiscard]] std::optional<MailboxItem<T>> try_recv();

  [[nodiscard]] std::size_t size() const;
  [[nodiscard]] bool closed() const;
  [[nodiscard]] std::uint64_t received() const;
  [[nodiscard]] std::uint64_t overflowed() const;
  [[nodiscard]] std::string pattern() const;
  [[nodiscard]] Subscription subscription() const;
  void close();
};

template <typename T, typename CodecToken = void>
Mailbox<T> mailbox(std::string pattern, std::size_t capacity = 0,
                   OverflowPolicy overflow = OverflowPolicy::drop_oldest);
inline Mailbox<std::vector<std::byte>> mailbox_bytes(
    std::string pattern, std::size_t capacity = 0,
    OverflowPolicy overflow = OverflowPolicy::drop_oldest);
```

```systemverilog [SystemVerilog]
typedef byte shuttle_bytes_t[];

localparam int SHUTTLE_OVERFLOW_DROP_OLDEST = 0;
localparam int SHUTTLE_OVERFLOW_DROP_NEWEST = 1;

class shuttle_mailbox_item #(type T = shuttle_bytes_t);
  T            value;
  shuttle_meta meta;
  function new(input T d, input shuttle_meta m);
endclass

class shuttle_mailbox #(type T, type C = T, parameter string TAG = $typename(T));
  function new(string pattern, int capacity = 0,
               int overflow = SHUTTLE_OVERFLOW_DROP_OLDEST);

  function bit valid();
  function bit try_recv(output shuttle_mailbox_item #(T) item);
  task automatic recv(output bit ok, output shuttle_mailbox_item #(T) item,
                      input longint timeout_fs = 0);

  function int size();
  function longint received();
  function longint overflowed();
  function bit closed();
  function void close();
endclass

class shuttle_mailbox_bytes;
  function new(string pattern, int capacity = 0,
               int overflow = SHUTTLE_OVERFLOW_DROP_OLDEST);
  function bit valid();
  function bit try_recv(output shuttle_mailbox_item item);
  task automatic recv(output bit ok, output shuttle_mailbox_item item,
                      input longint timeout_fs = 0);

  function int size();
  function longint received();
  function longint overflowed();
  function bit closed();
  function void close();
endclass
```

:::

### 构造与容量

C++ 的 mailbox 只能由工厂函数创建，构造函数是私有的。`mailbox<T, C>` 用 `static_assert` 要求 `T` 可拷贝构造；只传字节时改用 `mailbox_bytes`。`C` 默认是 `void`，纯 C++ 投递不需要编解码器；只有帧以字节形式到达时才传编解码器（例如 `Codec<T>`），它不改变类型标签。订阅的标签来自 `type_tag_of<T>()`。工厂直接接收队列容量和溢出策略，然后注册一个 nonblocking 带类型订阅者，入口与 `subscribe<T, C>` 等价。它因此进入目标集合，也像其他订阅一样受通配模式约束。`mailbox_bytes` 注册 nonblocking 原始字节订阅者，过滤标签为空，匹配所有类型标签。两种工厂都通过订阅注册校验模式，`TopicPatternError` 向外传播。SV 的构造函数通过 `shuttle_subscribe_nb` 注册：`shuttle_mailbox #(T, C, TAG)` 按 `TAG` 过滤（默认是 `$typename(T)`），并用 `shuttle_packer #(T, C)` 解码；`shuttle_mailbox_bytes` 用 `"*"` 收下所有 tag。模式或类型失败会让 SV mailbox 不可用，DPI 会记录原因。

`capacity == 0` 表示无界。`capacity > 0` 时按策略处理：

| 策略 | 行为 |
|---|---|
| `drop_oldest` / `SHUTTLE_OVERFLOW_DROP_OLDEST`（默认） | 入队前弹出队首，并增加 `overflowed()`。 |
| `drop_newest` / `SHUTTLE_OVERFLOW_DROP_NEWEST` | 丢弃新来的项，增加 `overflowed()`，队列不变。 |
| `reject`（仅 C++） | 在投递回调里抛 `MailboxOverflowError`。 |

溢出策略没有阻塞型：投递回调可能在 `publish_now` 里运行在发布方栈上，在那里阻塞会让发布方死锁。`reject` 在 SV 侧没有对应项，因为 SV 没有异常可以用来拒绝。C++ 使用 `reject` 时，异常成为该订阅者的 `Failure`，并计入 `dropped` 的 `failed` 分量；`publish_now` 下异常还会到达发布方。`received()` 统计推入队列的帧数，包含之后被 `drop_oldest` 驱逐的项，它不等于 `size() + overflowed()`。关闭后的 mailbox 忽略新推入，`received` / `overflowed` 都不增加。

### 顺序

队列顺序等于回调调用顺序。`publish_serial` 下是加入顺序；`publish_ordered` 下是这个订阅者链上的顺序（发布顺序）；`publish_now` 下是 nonblocking 入口之间的注册顺序；`publish_unordered` 不保证顺序。跨发布方式不承诺顺序。

### 接收

C++ 的 `recv()` 阻塞到队列非空，然后移出队首项。mailbox 已关闭且队列为空时，它抛 `MailboxClosed("shuttle: receiving from a closed mailbox (queue drained)")`。等待属于同步组合等待；停在阻塞点上时，等待任务被取消就会抛 `CancelledError`，没有所有者的等待不会收到取消。`close()` 之后，`recv()` / `recv(timeout)` / `try_recv()` 仍可排空已入队的项。

C++ 的 `recv(timeout)` 最多等待 `timeout`。截止前队列里已有项就返回该项；先检查队列再判断截止，已经投递的帧不会因为超时丢失。截止时队列为空返回 `std::nullopt`；mailbox 已关闭且排空则抛 `MailboxClosed`，与 `recv()` 相同。`timeout <= 0` 是立即查询。

C++ 的 `try_recv()` 不阻塞，对已关闭的 mailbox 也不抛异常：队列为空返回 `std::nullopt`，否则返回队首项。句柄无效时抛 `std::logic_error("shuttle: empty Mailbox handle")`。轮询循环可以在 `close()` 之后继续调用它，把剩余项排空。

SV 的 `try_recv(item)` 成功时返回 `1` 并弹出最早一项；队列为空时返回 `0`，且 `item = null`。它不阻塞，对已关闭的 mailbox 也能用来排空剩下的项。SV 的 `recv(ok, item, timeout_fs)` 阻塞，直到有项可取、截止时间到，或者 mailbox 关闭且排空。成功时 `ok = 1`，`item` 是最早一项；超时或关闭排空时 `ok = 0`、`item = null`。`timeout_fs = 0` 一直等。队列先于截止时间检查，已经投递的帧不会变成超时。

### 关闭、查询与生命周期

`close()` 幂等。它退订底层订阅，不再有新帧以它为目标；已经进入快照但尚未开始的投递在投递时以 `retired` 结束。它同时唤醒所有阻塞的 `recv`；队列中已有的项仍可读取直到排空。关闭后 `closed()` 为 true。`valid()` 只报告句柄是否非空，或 SV 构造是否成功注册，不报告 mailbox 是否打开：`close()` 之后它仍为 true。对空句柄调用 `close()` 是 C++ 的空操作；SV 对已关闭的 mailbox 再调 `close()` 也不做任何事。

C++ 的 `pattern()` 返回订阅模式（空句柄返回空串）；`subscription()` 返回底层 `Subscription` 句柄。底层句柄的 `received()` / `dropped()` / `revoked()` 在投递层计数，补充队列层的 `received()` / `overflowed()`。`received()` / `overflowed()` 是队列计数器，`size()` 是当前队列长度，`closed()` 是关闭标志。`Mailbox` 副本共享队列和订阅；所有副本销毁后由最后一个 `Subscription` 析构函数退订。SV 没有 `pattern()` 和 `subscription()` 访问器；它的队列层计数器与订阅的投递层 `dropped` 计数器分开统计。

### Mailbox 项

C++ 的 `Mailbox<T>` 返回 `MailboxItem<T>`，其中保存值和帧的 `Meta`。SV 的 `shuttle_mailbox_item #(T)` 保存类型为 `T` 的 `value` 和帧的 `shuttle_meta`，对应 `shuttle::MailboxItem<T>`。带类型的 mailbox 在 nonblocking 投递回调里用所选编解码器解码，然后才入队：C++ 走编解码器令牌的 `decode`，SV 用 `shuttle_packer #(T, C)::unpack(payload)`。所以 `try_recv` / `recv` 直接交出解码后的值；反射类载荷交出的就是对象句柄。`shuttle_mailbox_bytes` 使用默认的 `shuttle_mailbox_item`（`T = shuttle_bytes_t`），其 `value` 是原始编码载荷字节。

### 自等待

在填满 mailbox 所必需的回调里接收同一个 mailbox，从构造上就会死锁。等待处的诊断只覆盖帧等待，所以不要在自己的帧投递回调里等待由自己这个帧喂入的 mailbox。nonblocking 回调向 mailbox 发布是安全的，因为推入不会阻塞。

## 失败

C++ 用异常报告错误；SV 没有异常，所以注册错误经订阅路径记日志，`drop_*` 下的队列溢出计入 `overflowed()`，关闭后的空 `recv` 由 `ok == 0` 报告。对 null SV mailbox 句柄调用 `recv` 是空对象解引用；构造后先检查 `valid()`。`try_recv` / `recv` 把项移出队列；`close()` 不会清空它们。

| 操作 | 条件 | C++ | SystemVerilog |
|---|---|---|---|
| `mailbox<T>` / `mailbox_bytes` / mailbox 构造 | 模式畸形 | `TopicPatternError` | 句柄不可用，DPI 记录原因 |
| `mailbox<T>` / 带类型 mailbox | topic 已绑定另一个类型标签 | `TypeMismatchError` | 句柄不可用，DPI 记录原因 |
| `mailbox<T>` | `T` 不可拷贝构造 | 编译期 `static_assert` | — |
| `recv()` / `recv(timeout)` / `try_recv()` | 句柄无效 | `std::logic_error` | 对 null 句柄调用 `recv` 是空对象解引用 |
| `recv()` | 已关闭且队列排空 | `MailboxClosed` | `ok == 0`，`item = null` |
| `recv(timeout)` / `recv(ok, item, timeout_fs)` | 截止时间先到 | `std::nullopt` | `ok == 0`，`item = null` |
| `try_recv()` / `try_recv(item)` | 队列为空 | `std::nullopt` | 返回 `0`，`item = null` |
| 有界 mailbox 使用 `reject` 时队列满 | 投递 | 投递回调内抛 `MailboxOverflowError`，转成 `Failure` / `failed` | — |
| 把不可编码的带类型帧投给 `mailbox_bytes` | 没有编解码器 | `PublishError` 记录为 `Failure` / `failed` | `PublishError` 记录为 `Failure` / `failed` |

## 示例

::: code-group

```cpp [C++]
auto mb = shuttle::mailbox<Resp>("dev.resp", 16, shuttle::OverflowPolicy::drop_oldest);
if (!mb.valid()) { /* factory would have thrown; defensive */ }

auto item = mb.recv();                 // blocks; throws MailboxClosed if closed+drained
auto maybe = mb.recv(1_ms);            // nullopt on timeout
auto now = mb.try_recv();              // nonblocking, nullopt if empty
mb.size();
mb.received();
mb.overflowed();
mb.subscription();                     // delivery-level counters
mb.close();                            // idempotent; queued items remain readable
```

```systemverilog [SystemVerilog]
shuttle_mailbox #(Resp) mb;  // C 默认等于 Resp；TAG 默认是 $typename(Resp)
shuttle_mailbox_item #(Resp) item;
bit ok;

mb = new ("dev.resp", 16, SHUTTLE_OVERFLOW_DROP_OLDEST);
if (!mb.valid()) $fatal(1, "mailbox construction failed");

mb.try_recv(item);                     // 0 and item=null if empty
mb.recv(ok, item, weave_ms(1));        // ok=0 on timeout or closed+drained
mb.recv(ok, item);                     // timeout_fs=0 waits forever
mb.size();
mb.received();
mb.overflowed();
mb.close();                            // idempotent; queued items remain readable
```

:::
