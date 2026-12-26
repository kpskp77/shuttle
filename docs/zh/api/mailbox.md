# Mailbox {#mailbox}

**C++ 头文件：** `<shuttle/mailbox.hpp>` ·
**SV package：** `shuttle_pkg`（`shuttle_mailbox`、`shuttle_mailbox_bytes`、`shuttle_mailbox_item`）

mailbox 是带队列的订阅者，用来把帧的到达和处理分开。命中的帧仍由普通订阅者接收：它的 nonblocking 入口只把每帧推进队列，目标集合、通配匹配和订阅计数都和其他订阅一样。区别在消费方式：普通订阅者在投递时逐帧运行处理回调，mailbox 则等调用方需要时再取帧。调用方用 `recv()` 取下一帧，用 `recv(timeout)` 指定截止时间等待，或用 `try_recv()` 轮询。mailbox 本身不会在后台等待，只有调用 `recv` 或 `recv(timeout)` 时才可能阻塞。适合用 mailbox 的场景包括：由消费方决定何时处理帧；帧到达得比处理快，需要带溢出策略的有界积压；或者想在 `close()` 之后继续排空已入队的帧。它不增加投递路径，也不增加 broker 状态；由于内部入口是 nonblocking 的，`publish_now` 还能在发布方栈上同步把帧填进队列。C++ 提供 `Mailbox<T>` 类，以及两个工厂函数 `mailbox<T, C>()` 和 `mailbox_bytes()`。SystemVerilog 提供 `shuttle_mailbox #(T, C)` 和 `shuttle_mailbox_bytes` 两个类，二者都是基于 `shuttle_subscribe_nb` 的纯 SV 队列，没有 DPI mailbox 入口。

## 速览

| 概念 | C++ | SystemVerilog |
|---|---|---|
| 带类型 mailbox | `Mailbox<T>` | `shuttle_mailbox #(T, C)` |
| 原始字节 mailbox | `mailbox_bytes` | `shuttle_mailbox_bytes` |
| mailbox item | `MailboxItem<T>` | `shuttle_mailbox_item #(T)` |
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

template <typename T, typename C = Codec<T>>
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

class shuttle_mailbox #(type T, type C = T);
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

C++ 的 mailbox 只能通过工厂函数创建，构造函数是私有的。`mailbox<T, C>` 用 `static_assert` 要求 `T` 可拷贝构造，只传字节时改用 `mailbox_bytes`。工厂接收队列容量和溢出策略两个参数，并注册一个 nonblocking 带类型订阅者，其入口与 `subscribe<T, C>` 相同，因此它也像普通订阅一样加入目标集合。`C` 默认是 `Codec<T>`：类型有可用编解码器时，mailbox 会自动解码以字节形式到达的帧；没有可用编解码器的类型仍能接收 C++ 带类型帧。要换一种字节布局，就把另一个编解码器写进 `C`；编解码器不会改变类型标签。订阅的类型标签是 `type_tag_of<T>()`。`mailbox_bytes` 注册 nonblocking 原始字节订阅者，过滤标签为空，匹配所有类型标签。两个 C++ 工厂都在订阅注册阶段校验入参 `pattern` 的合法性，`TopicPatternError` 照常向外传播。

SV 的构造函数通过 `shuttle_subscribe_nb` 注册：`shuttle_mailbox #(T, C)` 用 `shuttle_type_tag #(T)::get()` 作为过滤标签，并用 `shuttle_packer #(T, C)` 解码；`shuttle_mailbox_bytes` 用 `"*"` 匹配所有类型标签。模式或类型校验失败时，SV mailbox 变为不可用，具体原因由 DPI 记入日志。

`capacity == 0` 时队列无界。`capacity > 0` 时按策略处理：

| 策略 | 行为 |
|---|---|
| `drop_oldest` / `SHUTTLE_OVERFLOW_DROP_OLDEST`（默认） | 入队前弹出队首，并让 `overflowed()` 加一。 |
| `drop_newest` / `SHUTTLE_OVERFLOW_DROP_NEWEST` | 丢弃新到的 mailbox item，`overflowed()` 加一，队列不变。 |
| `reject`（仅 C++） | 在投递回调里抛出 `MailboxOverflowError`。 |

溢出策略没有阻塞版本：投递回调可能在 `publish_now` 里运行在发布方栈上，此时阻塞会让发布方死锁。`reject` 在 SV 侧没有对应实现，因为 SV 没有异常可抛。C++ 使用 `reject` 时，抛出的异常成为该订阅者的 `Failure`，并计入 `dropped` 的 `failed`；在 `publish_now` 下，异常还会继续传给发布方。`received()` 统计推入队列的帧数，包括之后被 `drop_oldest` 挤出的 mailbox item；它不等于 `size() + overflowed()`。mailbox 关闭后不再接收新推入，`received` 和 `overflowed` 都不再增加。

### 顺序

队列顺序与回调调用顺序一致。`publish_serial` 下是加入顺序；`publish_ordered` 下是该订阅者串行链上的顺序（即发布顺序）；`publish_now` 下是 nonblocking 入口的注册顺序；`publish_unordered` 不保证顺序。不同发布方式之间不承诺顺序。

### 接收

C++ 的 `recv()` 阻塞到队列非空，然后以移动语义返回队首 mailbox item。mailbox 已关闭且队列为空时，它抛出 `MailboxClosed("shuttle: receiving from a closed mailbox (queue drained)")`。这个等待属于同步组合等待；在阻塞点挂起后，如果拥有它的任务被取消，就会抛出 `CancelledError`。无主等待不会被取消。调用 `close()` 之后，`recv()` / `recv(timeout)` / `try_recv()` 仍可排空已入队的 mailbox item。

C++ 的 `recv(timeout)` 最多等 `timeout`。如果截止前队列里已有 mailbox item，就返回这一项；检查顺序是先看队列再看是否超时，所以已经投递的帧不会变成超时。截止时间到时队列为空，返回 `std::nullopt`；mailbox 已关闭且队列排空，则抛出 `MailboxClosed`，与 `recv()` 相同。`timeout <= 0` 表示立即查询。

C++ 的 `try_recv()` 不阻塞，对已关闭的 mailbox 也不抛异常：队列为空时返回 `std::nullopt`，否则返回队首 mailbox item。句柄无效时抛出 `std::logic_error("shuttle: empty Mailbox handle")`。轮询循环可以在 `close()` 之后继续调用它，排空剩余的 mailbox item。

SV 的 `try_recv(item)` 在队列非空时返回 `1` 并弹出最早入队的 mailbox item；队列为空时返回 `0`，同时把 `item` 设为 `null`。它不阻塞，mailbox 关闭后同样可以用它排空剩余的 mailbox item。SV 的 `recv(ok, item, timeout_fs)` 会阻塞，直到有 mailbox item 可取、等待超时，或者 mailbox 已关闭且队列排空。成功时 `ok = 1`，`item` 是最早入队的 mailbox item；超时或关闭排空时 `ok = 0`、`item = null`。`timeout_fs = 0` 表示一直等待。它也先检查队列再判断超时，已经投递的帧不会变成超时。

### 关闭、查询与生命周期

`close()` 是幂等的。它退订底层订阅，此后不再有新帧以该 mailbox 为目标；已经进入快照但尚未开始的投递，在投递时以 `retired` 结束。它还会唤醒所有阻塞中的 `recv`，队列里已有的 mailbox item 仍可继续读取，直到排空。关闭后 `closed()` 返回 true。`valid()` 只表示句柄非空；SV 上也表示构造时注册成功。它不表示 mailbox 是否打开：调用 `close()` 后仍为 true。在 C++ 中对无效句柄调用 `close()` 是空操作；在 SV 中对已经关闭的 mailbox 再次调用 `close()` 也同样什么都不做。

C++ 的 `pattern()` 返回订阅模式（无效句柄返回空串）；`subscription()` 返回底层 `Subscription` 句柄，其 `received()` / `dropped()` / `revoked()` 在投递层计数，补充队列层的 `received()` / `overflowed()`。`received()` / `overflowed()` 是队列计数器，`size()` 是当前队列长度，`closed()` 是关闭标志。`Mailbox` 的副本共享同一个队列和订阅；所有副本都销毁后，由最后一个 `Subscription` 析构函数完成退订。SV 不提供 `pattern()` 和 `subscription()` 访问器；它的队列层计数器与订阅的投递层 `dropped` 计数器彼此独立。

### Mailbox item

C++ 的 `Mailbox<T>` 返回 `MailboxItem<T>`，其中同时保存值和帧的 `Meta`。SV 的 `shuttle_mailbox_item #(T)` 保存类型为 `T` 的 `value` 和帧的 `shuttle_meta`，对应 C++ 的 `shuttle::MailboxItem<T>`。带类型的 mailbox 在 nonblocking 投递回调里先用所选编解码器解码每一帧，再放进队列：C++ 调用编解码器的 `decode`，SV 调用 `shuttle_packer #(T, C)::unpack(payload)`。因此 `try_recv` / `recv` 直接返回解码后的值；对于反射类，这个值就是对象句柄。`shuttle_mailbox_bytes` 使用默认的 `shuttle_mailbox_item`（`T = shuttle_bytes_t`），其 `value` 是原始编码载荷字节。

### 自等待

如果接收 mailbox 的回调本身负责填充这个 mailbox，按构造这就是死锁。等待处的自等待诊断只针对帧等待，所以不要在自己这一帧的投递回调里等待一个由该帧喂入的 mailbox。nonblocking 回调向 mailbox 发布是安全的，因为推入永远不会阻塞。

## 失败

C++ 用异常报告错误；SV 没有异常，因此注册错误经订阅路径记录日志，`drop_*` 下的溢出计入 `overflowed()`，关闭后队列为空时，`recv` 用 `ok == 0` 表示。用 `null` 的 SV mailbox 句柄调用 `recv` 会解引用空对象，所以构造后要先检查 `valid()`。`try_recv` / `recv` 会把 mailbox item 移出队列；`close()` 不会清空它们。

| 操作 | 条件 | C++ | SystemVerilog |
|---|---|---|---|
| `mailbox<T, C>` / `mailbox_bytes` / mailbox 构造 | 模式畸形 | `TopicPatternError` | 句柄不可用，DPI 记录原因 |
| `mailbox<T, C>` / 带类型 mailbox | topic 已绑定其他类型标签 | `TypeMismatchError` | 句柄不可用，DPI 记录原因 |
| `mailbox<T, C>` | `T` 不可拷贝构造 | 编译期 `static_assert` | — |
| `recv()` / `recv(timeout)` / `try_recv()` | 句柄无效 | `std::logic_error` | 对 `null` 句柄调用 `recv` 是空对象解引用 |
| `recv()` | 已关闭且队列排空 | `MailboxClosed` | `ok == 0`，`item = null` |
| `recv(timeout)` / `recv(ok, item, timeout_fs)` | 截止时间先到 | `std::nullopt` | `ok == 0`，`item = null` |
| `try_recv()` / `try_recv(item)` | 队列为空 | `std::nullopt` | 返回 `0`，`item = null` |
| 向有界 mailbox 投递，策略为 `reject` | 队列已满 | 在投递回调内抛出 `MailboxOverflowError`，记为 `Failure` / `failed` | — |
| 把不可编码的带类型帧投给 `mailbox_bytes` | 没有可用编解码器 | `PublishError` 记为 `Failure` / `failed` | `PublishError` 记为 `Failure` / `failed` |

## 示例

::: code-group

```cpp [C++]
auto mb = shuttle::mailbox<Resp>(
    "dev.resp", 16, shuttle::OverflowPolicy::drop_oldest);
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
shuttle_mailbox #(Resp) mb;  // C 默认等于 Resp；标签从 Resp 解析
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
