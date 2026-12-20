# Mailbox {#mailbox}

**头文件：** `<shuttle/mailbox.hpp>`

`Mailbox<T>` 是带队列的订阅者：它把“每帧都跑回调”换成“等下一帧”。它注册一个 nonblocking 入口，入口只负责把帧推进队列；因此目标集合、retained 重放和计数器都与其他订阅者一样，队列本身独立于 broker 状态。

## 速览

- `OverflowPolicy`：有界队列已满又收到帧时怎么处理。
- `Mailbox<T>` / `MailboxItem<T>`：带队列的订阅句柄，以及它返回的 `{value, meta}` 项。
- `mailbox<T>` / `mailbox_bytes`：注册并返回 mailbox。
- `recv()` / `recv(timeout)` / `try_recv()`：取下一项，可以等待，也可以不等待。

## Mailbox

```cpp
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

template <typename T>
Mailbox<T> mailbox(std::string pattern, std::size_t capacity = 0,
                   OverflowPolicy overflow = OverflowPolicy::drop_oldest);
inline Mailbox<std::vector<std::byte>> mailbox_bytes(
    std::string pattern, std::size_t capacity = 0,
    OverflowPolicy overflow = OverflowPolicy::drop_oldest);
```

### 构造

`mailbox<T>` 是唯一创建入口，构造函数私有。它 `static_assert` 要求 `T` 可拷贝构造（只传字节时改用 `mailbox_bytes`），容量和溢出策略由参数直接给出，然后注册一个 nonblocking 带类型订阅者，与 `subscribe<T>` 等价；因此它进入目标集合，也像其他订阅一样接收 retained 重放。`mailbox_bytes` 注册 nonblocking 原始字节订阅者（过滤标签为空，匹配所有类型标签）。两者的模式都经订阅注册校验，`TopicPatternError` 向外传播。

### 顺序

队列顺序等于回调调用顺序。`publish_serial` 下是加入顺序；`publish_ordered` 下是这个订阅者链上的顺序（发布顺序）；`publish_now` 下是 nonblocking 入口之间的注册顺序；`publish_unordered` 不保证顺序。跨发布方式不承诺顺序。

### 容量与溢出

`capacity == 0` 表示无界。`capacity > 0` 时：`drop_oldest` 在入队前弹出队首，并增加 `overflowed()`；`drop_newest` 丢弃新来的项，增加 `overflowed()`，队列不变；`reject` 在投递回调里抛 `MailboxOverflowError`，它成为该订阅者的 `Failure` 并计入 `dropped` 的 `failed` 分量（`publish_now` 下异常还会到达发布方）。溢出策略没有阻塞型：投递回调可能在 `publish_now` 里运行在发布方栈上，在那里阻塞会让发布方死锁。`received()` 统计推入队列的帧数，包含之后被 `drop_oldest` 驱逐的项；它不等于 `size() + overflowed()`。关闭后的 mailbox 忽略新推入，`received` / `overflowed` 都不增加。

### 接收

`recv()` 阻塞到队列非空，然后移出队首项。mailbox 已关闭且队列为空时，抛 `MailboxClosed("shuttle: receiving from a closed mailbox (queue drained)")`。它停在 weave 内阻塞点上，等待任务被取消时可能抛 `CancelledError`。`close()` 之后，`recv()` / `recv(timeout)` / `try_recv()` 仍可排空已入队的项。

`recv(timeout)` 最多等待 `timeout`。截止前队列里已有项就返回该项（先检查队列再判断截止，已经投递的帧不会因为超时丢失）；截止时队列为空返回 `std::nullopt`；mailbox 已关闭且排空则抛 `MailboxClosed`，与 `recv()` 相同。`timeout <= 0` 是立即查询。

`try_recv()` 不阻塞，对已关闭的 mailbox 也不抛异常：队列为空返回 `std::nullopt`，否则返回队首项。句柄无效时抛 `std::logic_error("shuttle: empty Mailbox handle")`。轮询循环可以在 `close()` 之后继续调用它，把剩余项排空。

### 关闭、查询与生命周期

`close()` 幂等。它退订底层订阅（不再有新帧以它为目标；已经进入快照但尚未开始的投递在投递时以 `retired` 结束），并唤醒所有阻塞的 `recv`；队列中已有项仍可读取直到排空。关闭后 `closed()` 为 true。`valid()` 只报告句柄是否非空，不报告 mailbox 是否打开：`close()` 之后它仍为 true。对空句柄调用 `close()` 是空操作。

`pattern()` 返回订阅模式（空句柄返回空串）；`subscription()` 返回底层 `Subscription` 句柄，它的 `received()` / `dropped()` / `revoked()` 在投递层计数，补充队列层的 `received()` / `overflowed()`。`received()` / `overflowed()` 是队列计数器，`size()` 是当前队列长度，`closed()` 是关闭标志。`Mailbox` 副本共享队列和订阅；所有副本销毁后由最后一个 `Subscription` 析构函数退订。

### 自等待

在填满 mailbox 所必需的回调里接收同一个 mailbox，从构造上就会死锁；等待处的诊断只覆盖帧等待，所以不要在自己的帧投递回调里等待由自己这个帧喂入的 mailbox。nonblocking 回调向 mailbox 发布是安全的，因为推入不会阻塞。

## 示例

```cpp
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

## 失败

| 操作 | 条件 | 结果 |
|---|---|---|
| `mailbox<T>` / `mailbox_bytes` | 模式畸形 | `TopicPatternError` |
| `mailbox<T>` | topic 已绑定另一个类型标签 | `TypeMismatchError` |
| `mailbox<T>` | `T` 不可拷贝构造 | 编译期 `static_assert` |
| `recv()` / `recv(timeout)` / `try_recv()` | 句柄无效 | `std::logic_error` |
| `recv()` | 已关闭且队列排空 | `MailboxClosed` |
| `recv(timeout)` | 截止时间先到 | `std::nullopt` |
| `try_recv()` | 队列为空 | `std::nullopt` |
| 有界 mailbox 使用 `reject` 时队列满 | 投递 | 投递回调内抛 `MailboxOverflowError`，转成 `Failure` / `failed` |
| 把不可编码的带类型帧投给 `mailbox_bytes` | 没有编解码器 | `PublishError` 记录为 `Failure` / `failed` |
