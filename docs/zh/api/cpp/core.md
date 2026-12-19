# 基础类型、元数据与异常

## 基础类型与策略 {#types}

**头文件：** `<shuttle/types.hpp>`

这一组小类型供其余接口共用：回调入口种类、`publish_now` 遇到 blocking 目标时的策略、mailbox 队列选项，以及原始字节回调类型。

### 速览

| 符号 | 挂起 | 可取消 | 失败 |
|---|---|---|---|
| `enum class Capability` | 否 | — | — |
| `enum class NowPolicy` | 否 | — | — |
| `nb(F&&)` / `NonBlocking<F>` | 否 | — | —（在 `publish_now` 内到达阻塞点属于契约违反） |
| `enum class OverflowPolicy` | 否 | — | — |
| `SubOptions` | 否 | — | —（非法组合在 `mailbox<T>` 构造时拒绝） |
| `ByteCallback` | 否 | — | — |

```cpp
enum class Capability { blocking, nonblocking };
enum class NowPolicy { reject = 0, skip = 1, defer = 2 };
enum class OverflowPolicy { block, drop_oldest, drop_newest, reject };

template <typename F>
struct NonBlocking { F fn; };
template <typename F>
NonBlocking<std::decay_t<F>> nb(F&& f);

struct SubOptions {
  std::size_t max_pending = 0;                    // 0 = unbounded
  OverflowPolicy overflow = OverflowPolicy::block; // only used when max_pending > 0
};

using ByteCallback = std::function<void(const std::vector<std::byte>&, const Meta&)>;
```

**`Capability`** 标明一次注册使用的入口。`blocking` 回调可以消耗仿真时间，只由后台投递任务调用（`publish_serial`、`publish_ordered`、`publish_unordered`，或 `publish_now` 的 defer 分支）。`nonblocking` 回调是普通函数，不得进入阻塞点；`publish_now` 的同步段直接调用它，`publish_serial` / `publish_ordered` / `publish_unordered` 也会调用。注册调用决定入口，`SubOptions` 不保存入口。

**`NowPolicy`** 描述 `publish_now` 如何处理入口为 `blocking` 的目标（这些目标无法在发布方栈上调用）：

- `reject`：在发布前抛 `CapabilityError`；类型绑定、topic 序号和 retained 状态都不改动。
- `skip`：把这类目标从本次目标集合里拿掉；它们不计入 `subscriber_count()`，只计入 `skipped()` 和 `dropped()` 的 `skipped` 分量。帧仍会投递给其余目标。
- `defer`（默认）：把这类目标交给该 topic 的后台串行链（与 `publish_serial` 共用）；返回的 `Publication` 覆盖它们的完成，同一 topic 的后台顺序仍然是发布调用顺序。

策略只看入口；同一 topic 上是否还有 nonblocking 订阅者不影响判断。

**`nb(f)` / `NonBlocking<F>`** 让重载决议把回调认作 nonblocking：`NonBlocking<F>` 重载比无约束的 `F&&` 更特化，入口由实参类型携带。“不阻塞”的承诺既不在编译期检查，也不在运行期检查。nonblocking 回调在 `publish_now` 内到达阻塞点，停住的是发布方自己的进程，属于契约违反。

**`OverflowPolicy`** 只用于 mailbox；普通订阅没有逐订阅者队列，`SubOptions` 的字段传进去也不会起作用。mailbox 无法表达 `block`：有界 mailbox 构造时直接拒绝这个选项。`drop_oldest` 驱逐队首并计数；`drop_newest` 丢弃新来的项并计数；`reject` 在投递回调里抛 `MailboxOverflowError`，这个异常记为该订阅者的 `Failure`，并计入 `dropped` 的 `failed` 分量（对 `publish_now` 而言，异常还会到达发布方）。

**`SubOptions`** 传给 `subscribe*` 时总是接受，只有 `mailbox` / `mailbox_bytes` 会使用 `max_pending` 和 `overflow`。`max_pending == 0` 表示无界。有界 mailbox 不能选 `OverflowPolicy::block`。

**`ByteCallback`** 是原始字节回调的存储形态：`void(const std::vector<std::byte>&, const Meta&)`。

### 失败

| 操作 | 条件 | 结果 |
|---|---|---|
| `subscribe<T>(topic, cb)` 及同类重载 | 回调签名不匹配 | 编译期 `static_assert` |
| `subscribe<T>(topic, nb(cb))` / `shuttle_sink_nb` | 回调在 `publish_now` 内到达阻塞点 | 契约违反：发布方进程停住 |
| `mailbox<T>(pattern, opts)` / `mailbox_bytes(pattern, opts)` | 有界 mailbox 选择 `OverflowPolicy::block` | `std::invalid_argument`（`shuttle: a bounded mailbox needs OverflowPolicy::drop_oldest, drop_newest or reject — the delivery callback must not block (OverflowPolicy::block)`） |
| `publish_now` 遇到 blocking 目标且策略为 `NowPolicy::reject` | 发布 | `CapabilityError`（`shuttle: publish_now met N subscriber(s) with a blocking entry ...`） |

## 元数据 {#metadata}

**头文件：** `<shuttle/meta.hpp>`

每一帧的投递都带一份 `Meta`，用来描述这一帧。它是可拷贝的小值类型，两个字符串视图指向 broker 自有存储。

```cpp
struct Meta {
  std::string_view topic_name;  // the concrete topic published to, never a pattern
  std::string_view type_tag;    // message type tag (SHUTTLE_REFLECT name / typeid name)
  std::uint64_t topic_seq = 0;  // per-topic sequence number, starts at 1
  std::uint32_t corr_id = 0;    // publisher-assigned correlation id, 0 = uncorrelated
  weave::time_point stamp{};    // weave::now() at publish
};
```

| 字段 | 契约 |
|---|---|
| `topic_name` | 发布时使用的具体 topic 名称；通配符订阅看到的也是真实名称，不是订阅模式。 |
| `type_tag` | 该帧发布方的类型标签，等于 topic 绑定的类型标签。 |
| `topic_seq` | 每个 topic 从 1 开始，每发布一帧加 1。所有发布方和两种语言共用一个序号；`(topic_name, topic_seq)` 标识一帧。 |
| `corr_id` | 普通 `publish_*` 为 `0`；`Requester`/`shuttle_requester` 分配它，C++ 的 `serve` 和 SV 的 `shuttle_publisher::reply` 回显它。它位于帧头，不在 payload 里。 |
| `stamp` | 发布时的 `weave::now()`。跨语言时以飞秒计表示同一时刻；`shuttle_meta::stamp` 就是这个 `longint` 值。 |

**生命周期与 ABI：** 两个视图指向 broker 的 topic 表和类型绑定，它们在进程生命周期内保持稳定。`Meta` 不拥有这两段字符串；回调若需要长期保存，必须自行拷贝。`include/shuttle/meta.hpp` 属于 ABI 的一部分；升级 `libshuttle.so` 后仍要用新头文件重新编译用户翻译单元。

**失败：** 无。读取字段不进入阻塞点，也不会抛异常。

## 异常 {#exceptions}

**头文件：** `<shuttle/exception.hpp>`

shuttle 定义的异常类都继承 `ShuttleError`，`ShuttleError` 继承 `std::runtime_error`。每个类都有一个非内联的析构函数 / 关键函数，保证 `libshuttle.so` 抛出的异常在 `simv` 里可以跨 DSO 边界捕获。

```cpp
class ShuttleError : public std::runtime_error { ... };
class PublishError : public ShuttleError { ... };
class CapabilityError : public ShuttleError { ... };
class TypeMismatchError : public ShuttleError { ... };
class TopicPatternError : public ShuttleError { ... };
class DecodeError : public ShuttleError { ... };
class MailboxClosed : public ShuttleError { ... };
class MailboxOverflowError : public ShuttleError { ... };
```

### 汇总

| 异常 | 抛出条件 | 常见入口 |
|---|---|---|
| `ShuttleError` | 基类；捕获任一 shuttle 定义的失败时用它 | — |
| `PublishError` | 编码失败或超过长度 / 数量上限；没有物化出 `T` 的帧到达 C++ 类型或字节订阅者；`publish_now` 嵌套超过 `kMaxNowDepth`（8） | `publish_now` 直接抛；`publish_serial` / `publish_ordered` / `publish_unordered` 记录为 `Failure`；字节 / SV 投递记录为 `Failure` |
| `CapabilityError` | `publish_now` 在 `NowPolicy::reject` 下遇到 blocking 入口目标 | `publish_now` 在发布前抛；帧不会创建 |
| `TypeMismatchError` | 声明的 topic 类型标签与现有绑定不同 | `Publisher` / `Requester` 构造、`subscribe<T>`、`mailbox<T>`、`serve` |
| `TopicPatternError` | 名称或模式畸形：空串、空段、具体名称含通配符、模式段内嵌通配符、`>` 不在末段 | 订阅、发布者、请求方、serve、retained、批量接口在创建状态前校验 |
| `DecodeError` | `Reader` 读取或 `decode<T>` 越过输入末尾、字符串 / vector 长度超过剩余字节、末尾有多余字节、嵌套值畸形 | `decode<T>`、来自 SV 或原始字节的带类型投递 |
| `MailboxClosed` | 阻塞的 `Mailbox::recv` 发现 mailbox 已关闭且队列排空 | `Mailbox::recv()` / `recv(timeout)` |
| `MailboxOverflowError` | 有界 mailbox 使用 `OverflowPolicy::reject` 且队列满 | 投递回调 → `Failure` / `failed`（同步 `publish_now` 下会向外传播） |

标准库异常也会出现：`std::logic_error` 对应空句柄（`Publication::wait`/`result`、`Mailbox::recv`/`try_recv`），`std::invalid_argument` 对应非法的 topic 组合（`Requester` 构造、`serve`）或者有界 mailbox 加 `block` 选项。weave 的 `CancelledError` 在任务被取消时于 weave 内阻塞点抛出，它不是 `ShuttleError`。自等待和无法挂载的等待通过 `weave::fatal` 结束运行，没有对应的异常类。

### 失败记录

`Publication::failures()` 返回的记录形式如下：

```cpp
struct Failure {
  std::string subscriber;    // "cpp sub N" or "sv sid N"
  std::exception_ptr error;  // original exception thrown by the target
};
```

`result()` 重抛第一条记录，其余仍留在 `failures()` 里。SV 回调失败会以跨 DPI 边界抛出的异常到达，并记录进同一列表；SV 侧的取消等待（`SHUTTLE_WAIT_CANCELLED`）属于撤销观察，不是 `Failure`。

### 相关页面

- [概念：终态与撤销](../../concepts.md)：计数器和失败记录实现的规则。
- [SystemVerilog API](../sv.md)：同一套接口，但不使用异常。
- [后端：诊断与错误通道](../../backends.md)：DPI 错误报告和日志行为。
