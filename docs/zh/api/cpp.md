# C++ API

C++ 公开接口都在 `include/shuttle/` 下。包含 `<shuttle/shuttle.hpp>` 可以拿到全部声明，也可以单独包含某个头文件。头文件层次为 `types` → `exception` → `meta` → `codec` → `trigger` → `gate` → `publication` → `subscription` → `publisher` → `mailbox` → `requester` → `broker`，依赖只向下。

本页给出每个 C++ 公开符号的签名、调度与取消契约、失败模式和计数器。SystemVerilog 对应页面见 [SV API](sv.md)。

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

## 编解码 {#codec}

**头文件：** `<shuttle/codec.hpp>`

每一帧只要跨语言边界、要投递给字节订阅者，或者要存进 mailbox，就必须可编码。这套编解码是 C++ 与 SV `sv/shuttle/codec.svh` 之间的逐字节契约。

### 速览

| 符号 | 挂起 | 可取消 | 失败 |
|---|---|---|---|
| `Writer` | 否 | — | `encode` 触发长度上限时抛 `PublishError` |
| `Reader` | 否 | — | 越界或畸形读取时抛 `DecodeError` |
| `Codec<T>` | 否 | — | 解码时抛 `DecodeError`；编译期看 `has_codec_v` |
| `encode<T>(v)` | 否 | — | `PublishError`（长度上限） |
| `decode<T>(bytes)` | 否 | — | `DecodeError`（截断 / 尾部多余 / 畸形） |
| `type_tag_of<T>()` | 否 | — | 不抛异常 |
| `SHUTTLE_REFLECT` / `SHUTTLE_REFLECT_DERIVED` | 否 | — | 编译期检查字段上限和字段类型 |

### 字节布局

字段按声明顺序编码，不带名称、标签或填充：

| 类型 | 编码 |
|---|---|
| `bool` | 一个字节，`0` 或 `1` |
| `u8` / `u16` / `u32` / `u64` | 对应宽度的大端无符号整数 |
| `i8` / `i16` / `i32` / `i64` | 对应宽度的大端二进制补码整数 |
| `float` / `double` | IEEE-754 位模式，大端 |
| `std::string` | 大端 `u32` 字节数，后跟字节内容 |
| `std::vector<T>` | 大端 `u32` 元素个数，后跟各元素的编码 |
| `std::array<T, N>` | 内联 `N` 个元素，不带长度前缀 |
| 枚举 | 按 `std::underlying_type_t<T>` 编码 |
| 嵌套的反射结构体 | 递归展开字段，不带长度前缀 |

`SHUTTLE_REFLECT` 最多支持 64 个字段。`SHUTTLE_REFLECT_DERIVED` 先经 `Codec<Base>::encode` 写基类子对象，再写派生类字段；只支持单一公开继承。继承链按 `Base` → `Derived` → `Leaf` 组合。没有自有字段的透传类型或者多继承类型，请手写 `Codec` 特化。

### 签名

```cpp
class Writer {
 public:
  void u8(std::uint8_t v);
  void u16(std::uint16_t v);
  void u32(std::uint32_t v);
  void u64(std::uint64_t v);
  void raw(const std::byte* p, std::size_t n);
  void reserve(std::size_t n);
  [[nodiscard]] std::size_t size() const noexcept;
  [[nodiscard]] const std::vector<std::byte>& buf() const noexcept;
  [[nodiscard]] std::vector<std::byte> take();
};

class Reader {
 public:
  explicit Reader(const std::vector<std::byte>& bytes);
  Reader(const std::byte* p, std::size_t n);
  [[nodiscard]] std::uint8_t u8();
  [[nodiscard]] std::uint16_t u16();
  [[nodiscard]] std::uint32_t u32();
  [[nodiscard]] std::uint64_t u64();
  void raw(std::byte* dst, std::size_t n);
  [[nodiscard]] bool eof() const noexcept;
  [[nodiscard]] std::size_t remaining() const noexcept;
};

template <typename T, typename Enable = void>
struct Codec {
  static constexpr bool available = false;
};

template <typename T>
inline constexpr bool has_codec_v = Codec<T>::available;

template <typename T>
std::vector<std::byte> encode(const T& v);

template <typename T>
T decode(const std::vector<std::byte>& bytes);

template <typename T>
std::string type_tag_of();

#define SHUTTLE_REFLECT(Type, ...)
#define SHUTTLE_REFLECT_DERIVED(Type, BaseType, ...)
```

### 契约

- **`Writer`** 按大端追加。`raw(p, n)` 从 `p` 拷贝 `n` 个字节，`p` 必须指向至少 `n` 字节的有效数组。`reserve` 只是容量提示。`take()` 把已累积的缓冲移出，之后 writer 可以复用。
- **`Reader`** 持有指向调用方存储的非拥有指针；调用方必须让这段存储在每次读取期间保持有效。每次多字节读取先检查剩余长度再移动游标；长度不足时抛 `DecodeError("shuttle: decode out of bounds (byte stream too short)")`，游标不前进。`raw(dst, n)` 把字节拷贝到 `dst`。`remaining() == 0` 时 `eof()` 为真。
- **`Codec<T>`** 是定制点。特化要提供 `available = true`、`encode(Writer&, const T&)` 和 `decode(Reader&)`。`has_codec_v<T>` 是编译期检查，`encode` / `decode` 对它做 `static_assert`。内置特化覆盖 `bool`、整数、浮点、字符串、枚举、`std::vector`、`std::array` 和已注册结构体。
- **`encode<T>(v)`** 返回新的 `std::vector<std::byte>`。字符串超过 `UINT32_MAX` 字节或者 vector 元素数超过 `UINT32_MAX` 时，抛 `PublishError`，消息分别是 `shuttle: string length exceeds uint32 length limit` 和 `shuttle: vector element count exceeds uint32 length limit`。内存分配失败照常抛 `std::bad_alloc`。
- **`decode<T>(bytes)`** 先默认构造 `T`，再从偏移 0 的游标解码，最后要求游标停在末尾；有多余字节就抛 `DecodeError("shuttle: trailing extra bytes after decode")`。截断读取、vector 计数超过剩余字节、没有合法表示的枚举值、畸形的嵌套消息都会抛 `DecodeError`。`std::string` 的声明长度超过 `remaining()` 时抛 `DecodeError("shuttle: string length exceeds remaining bytes")`。
- **`type_tag_of<T>()`** 在特化定义了 `tag()` 时返回它，否则返回 `typeid(T).name()`。只有 `SHUTTLE_REFLECT` / `SHUTTLE_REFLECT_DERIVED` 给出的标签可以移植：它是结构体名的字符串形式，SV 的 `type_tag` 必须和它一致才能跨语言投递。没有反射的类型仍可凭 `typeid` 拼写在纯 C++ topic 上工作，但这个拼写依赖编译器，不能用于跨语言边界。
- **`SHUTTLE_REFLECT(Type, fields...)`** 写在 `Type` 完整定义之后的全局作用域。它生成 `Codec<Type>` 特化：`available = true`、`tag = #Type`、按声明顺序编码、`decode` 返回默认构造的 `Type`。最多 64 个字段，每个字段类型自身必须有编解码器（内置或反射）。
- **`SHUTTLE_REFLECT_DERIVED(Type, BaseType, fields...)`** 同样写在两个定义之后的全局作用域，基类必须是单一公开基类。它先编码 `Codec<BaseType>::encode`，再编码列出的字段；解码先经 `static_cast<BaseType&>(obj)` 还原基类，再读自有字段。宏列表至少包含一个自有字段，空列表不是合法调用。
- 字段的字节布局由它的编解码器决定，与 C++ 声明拼写无关。对缺少编解码器的字段使用 `SHUTTLE_REFLECT`，编译期就会失败。

### 示例

```cpp
struct UartTx {
  std::uint32_t addr;
  std::uint32_t data;
};
SHUTTLE_REFLECT(UartTx, addr, data)

struct ExtendedTx : UartTx {
  std::string tag;
};
SHUTTLE_REFLECT_DERIVED(ExtendedTx, UartTx, tag)

// Type tag is "ExtendedTx"; default-constructible as required by decode.
std::vector<std::byte> wire = shuttle::encode(ExtendedTx{{0x1000, 0xdeadbeef}, "boot"});
ExtendedTx back = shuttle::decode<ExtendedTx>(wire);
```

### 失败

| 操作 | 条件 | 结果 |
|---|---|---|
| `Reader::*`、`decode<T>` | 读过末尾 / 嵌套值截断 | `DecodeError` |
| `decode<T>` | 解码结束后仍有字节 | `DecodeError("shuttle: trailing extra bytes after decode")` |
| `encode<T>` | 字符串超过 `UINT32_MAX` 字节，或 vector 超过 `UINT32_MAX` 个元素 | `PublishError` |
| `decode<T>` | 类型没有编解码器 | 编译期 `static_assert` |
| `SHUTTLE_REFLECT` | 字段超过 64 个、字段缺少编解码器 | 编译期 |
| `SHUTTLE_REFLECT_DERIVED` | 没有自有字段、基类非公开或是多继承、基类缺少编解码器 | 编译期 |

## 延迟触发 {#triggers}

**头文件：** `<shuttle/trigger.hpp>`

`Trigger` 用来推迟后台发布的开始时刻（`publish_serial` / `publish_ordered` / `publish_unordered`）。快照仍在发布调用时取得，消息副本和目标集合此时就固定下来；触发器只决定后台回调进程什么时候启动。`serial` 或 `ordered` 的触发器在等待期间不占链，条件满足后帧才加入。`unordered` 不加入任何链，触发器只控制它自己那批目标单元何时启动。

### 速览

| 符号 | 挂起 | 可取消 | 失败 |
|---|---|---|---|
| `Trigger()` | 否 | — | —（立即就绪） |
| `Trigger::wait()` | 是，等待条件 | 是，在分发任务的 weave 内阻塞点 | `weave::CancelledError`；条件自身的错误向外传播 |
| `Trigger::immediate()` | 否 | — | 不抛异常 |
| `after(weave::Event&)` | 否（等待发生在分发时） | 是 | — |
| `after(weave::Pulse&)` | 否（等待发生在分发时） | 是 | — |
| `after(weave::sv::Edge&)` | 否（等待发生在分发时） | 是 | — |
| `after(weave::duration)` | 否（延时发生在分发时） | 是 | — |
| `after(const weave::Task&)` | 否（等待发生在分发时） | 是 | —（任务的终态不向外传递） |
| `after_all(vector<Trigger>)` | 否 | — | 条件失败在等待时向外传播 |
| `after_any(vector<Trigger>)` | 否 | — | 构造时就调度竞争任务；两个及以上触发器需要任务上下文 |
| `after_all({...})` / `after_any({...})` | 同 vector 重载 | — | — |

```cpp
class Trigger {
 public:
  Trigger() = default;               // empty = immediate
  void wait() const;                 // internal: called by the broker's dispatch path
  [[nodiscard]] bool immediate() const;
};

Trigger after(weave::Event& ev);
Trigger after(weave::Pulse& p);
Trigger after(weave::sv::Edge& e);
Trigger after(weave::duration d);
Trigger after(const weave::Task& t);
Trigger after_all(std::vector<Trigger> trigs);
Trigger after_all(std::initializer_list<Trigger> trigs);
Trigger after_any(std::vector<Trigger> trigs);
Trigger after_any(std::initializer_list<Trigger> trigs);
```

### 契约

- **默认触发器为空**：`publish_serial(msg)`、`publish_ordered(msg)`、`publish_unordered(msg)` 不传触发器，或者传 `Trigger{}`，都立即开始。
- **先取快照，后等触发。** 带触发器发布时，消息和目标集合在发布调用里立即锁定。触发器只决定后台回调进程何时获得放行，不会改变目标集合或 payload。等待期间，帧不在串行链上，也不阻塞同一 topic 的后续帧。链上帧的顺序是加入顺序，不是发布时间顺序。
- **`after(Event&)`** 采用粘性等待：条件已经置位就立即放行；之后每次置位都会放行所有正在等待的帧。Event 通过共享句柄传递，触发器持有它，保证它不会提前销毁。
- **`after(Pulse&)`** 采用边沿语义：只放行 `fire()` 那一刻已经在等待的帧。分发等待还没开始时发生的 fire 会丢失，帧继续等下一次 fire。
- **`after(weave::sv::Edge&)`** 经 `Edge::wait()` 等待 weave 边，取消和等待图对 weave 可见。跨语言边触发器应当用这一种；边名称由 weave 解析，两种语言共享同一个边对象。
- **`after(duration)`** 用 weave 时间等待一段仿真时长；底层是 `weave::sleep` 叶子等待，帧被撤销时可以取消。等待从帧的投递进程启动时才开始，不在发布调用时开始。
- **`after(const Task&)`** 等待目标任务进入任一终态（完成、失败或取消）；目标任务的异常在这里吞掉，只表达“任务结束了”。
- **`after_all(trigs)`** 按顺序等待所有子触发器。空集合第一次等待就满足。第一个非取消失败从 `Trigger::wait()` 向外传播。
- **`after_any(trigs)`** 在第一个子触发器落定时满足。空集合返回立即触发器；单个触发器原样返回。有两个及以上子触发器时，构造时就为每个子触发器调度一个 weave 任务，并在第一个落定时取消其余等待；竞争任务自身被取消或失败都算落定。构造时就调度这些任务，所以要在任务上下文里调用，不能放在 nonblocking 回调里。胜出状态一旦建立就保持粘性。
- **`Trigger::wait()`** 调用保存的条件。它出现在公开类里，是因为 broker 的分发路径会调用；用户通常把触发器传给 `publish_*`，不要自己调用 `wait()`。没有 `fn_` 的任务调用它时立即返回。等待类型跟随条件：`after(Event/Pulse/Edge/duration)` 是叶子等待；`after_all` 与参与竞争的 `after_any` 是同步类组合等待；`after(const Task&)` 等待目标任务落地，是任务生命周期类组合等待，没有任务上下文时致命。
- `Trigger` 是包住 `std::function<void()>` 的值句柄：复制句柄会共享捕获的条件状态。多个帧可以共用一个触发器，每个分发任务各自等待同一个条件（`after(Event&)` / `after(Pulse&)` 共享捕获的句柄；`after_any` 的竞争状态也共享，胜出后对后续调用仍然满足）。

### 失败

| 操作 | 条件 | 结果 |
|---|---|---|
| `Trigger::wait()` | 等待期间所属分发任务被取消 | `weave::CancelledError` |
| `after_all(...)` | 某个子触发器以非取消错误失败 | 该异常从等待处向外传播 |
| `after(Task)` | 目标任务失败或被取消 | 吞掉；触发器仍然就绪 |
| `after(Pulse)` / `after_edge` | 等待开始前已经 fire | fire 丢失；继续等下一次 fire |

### 示例

```cpp
weave::Event ready;
weave::Pulse tick;
auto t1 = shuttle::after(ready);
auto t2 = shuttle::after(tick);
auto t3 = shuttle::after(10_us);
auto all = shuttle::after_all({t1, t2});
auto any = shuttle::after_any({t1, t3});   // racing tasks: call in a task context

pub.publish_serial(msg, all);   // starts when both are satisfied
pub.publish_ordered(msg, any); // starts when either is satisfied
pub.publish_unordered(msg, any); // each target unit starts when either is satisfied
```

## Gate {#gate}

**头文件：** `<shuttle/gate.hpp>`

`Gate` 把触发器和手动释放口合在一起：用 `gate.trigger()` 发布的帧，要么在条件满足时开始，要么在调用 `fire()` 时开始。

### 速览

| 符号 | 挂起 | 可取消 | 失败 |
|---|---|---|---|
| `Gate()` | 否 | — | —（立即释放，不锁存） |
| `Gate(Trigger)` | 否（非立即条件会调度竞争任务） | — | 非立即条件需要任务上下文 |
| `Gate::trigger()` | 否 | — | 不抛异常 |
| `Gate::fire()` | 否 | — | 重复释放或立即门返回 `false` |
| `Gate::fired()` | 否 | — | 不抛异常 |
| `Gate::immediate()` | 否 | — | 不抛异常 |

```cpp
class Gate {
 public:
  Gate() = default;
  explicit Gate(Trigger cond);

  [[nodiscard]] Trigger trigger() const;
  bool fire();
  [[nodiscard]] bool fired() const;
  [[nodiscard]] bool immediate() const;
};
```

### 契约

- **立即门。** `Gate()` 或 `Gate(Trigger{})` 的 `trigger()` 立即就绪；`fire()` 返回 `false`，`fired()` 为 `false`，`immediate()` 为 `true`。这里不锁存任何状态。
- **条件门。** `Gate(cond)` 的条件不是立即就绪时，构造时用 `after_any` 让 `cond` 和一个内部 `weave::Event` 锁存器竞争，所以同样需要任务上下文。`trigger()` 返回竞争触发器。`fire()` 置位锁存器、唤醒所有用这个门发布的帧；第一次返回 `true`，之后返回 `false`（幂等）。释放状态保持粘性：`fire()` 之后发布的帧立即开始，`fired()` 一直为 `true`。
- **广播。** 一次 `fire()` 放行所有正在等待的帧，也放行之后用同一个门发布的帧。门不保存 broker 状态，它只负责锁存器和条件的竞争。
- **条件生命周期。** 撤销用门发布的帧，不会停止这些帧参与竞争的条件（延时继续睡，边继续等）；条件由自己结束，或者由 `fire()` 赢下竞争后退休。撤销终结的是帧，不是条件。
- **副本共享状态。** 复制一份门会共享锁存器和释放状态；任一副本调用 `fire()`，两个副本都能看到 `fired()` 为真。
- `immediate()` 报告构造形态，不报告条件此刻是否已经满足：在未来延时上构造的门即使已经 fire，也仍然返回 `false`。
- `Gate` 从不阻塞；释放触发的等待发生在帧的投递进程里，与其他触发器一样。

### 失败

| 操作 | 条件 | 结果 |
|---|---|---|
| `Gate::fire()` | 门是立即门，或者已经释放过 | 返回 `false`；状态不变 |
| `Gate(Trigger)` | 条件之后失败 | 帧的触发器等待失败，该目标记为 `failed` |

### 示例

```cpp
shuttle::Gate gate(shuttle::after(10_us));   // "after 10us, or fire()"
auto h = pub.publish_serial(msg, gate.trigger());
gate.fire();                                 // release now; returns true once
gate.fire();                                 // false (idempotent)
pub.publish_serial(msg, gate.trigger());     // starts immediately: fire is sticky
```

## 发布句柄与批量操作 {#publication}

**头文件：** `<shuttle/publication.hpp>`

`Publication` 是一帧的完成句柄，每次 `publish_now`、`publish_serial`、`publish_ordered`、`publish_unordered` 都会返回一个。它携带该帧的目标数、各结局计数、失败记录和撤销入口。

### 速览

| 符号 | 挂起 | 可取消 | 失败 |
|---|---|---|---|
| `Publication()` | 否 | — | —（空句柄） |
| `Publication::valid()` | 否 | — | 不抛异常 |
| `Publication::wait()` | 是，直到完成 | 是 | 空句柄抛 `std::logic_error`；自等待走 `weave::fatal` |
| `Publication::wait(duration)` | 有截止时间 | 是 | 空句柄抛 `std::logic_error`；超时返回 `false` |
| `Publication::done()` | 否 | — | 不抛异常（空句柄返回 `false`） |
| `Publication::result()` | 是，直到完成 | 是 | 空句柄抛 `std::logic_error`；重抛第一条 `Failure`；自等待走 `weave::fatal` |
| `Publication::subscriber_count()` | 否 | — | 不抛异常（空句柄返回 0） |
| `Publication::finished()` / `skipped()` / `deferred()` / `retired()` / `revoked()` | 否 | — | 不抛异常（空句柄返回 0） |
| `Publication::revoke()` | 否 | — | —（幂等；终态或已经在撤销时返回 false） |
| `Publication::revoke_requested()` | 否 | — | 不抛异常（空句柄返回 `false`） |
| `Publication::failures()` | 否 | — | 不抛异常（返回已记录列表的副本） |
| `revoke_topic(pattern)` / `revoke_all()` | 否 | — | 模式畸形时抛 `TopicPatternError` |
| `wait_topic(pattern)` / `wait_all()` | 是，等调用时的快照 | 是 | `TopicPatternError`；自等待走 `weave::fatal` |
| `wait_topic(pattern, timeout)` / `wait_all(timeout)` | 有截止时间 | 是 | 同上；超时返回 `false` |
| `quiesce_topic(pattern)` / `quiesce_all()` | 是，循环取新快照 | 是 | `TopicPatternError`；自等待走 `weave::fatal` |
| `quiesce_topic(pattern, timeout)` / `quiesce_all(timeout)` | 有截止时间 | 是 | 同上；截止时仍忙返回 `false` |

```cpp
class Publication {
 public:
  struct Failure {
    std::string subscriber;       // "cpp sub N" / "sv sid N"
    std::exception_ptr error;     // first exception thrown by the failing target
  };

  Publication() = default;
  [[nodiscard]] bool valid() const;
  void wait();
  bool wait(weave::duration timeout);
  [[nodiscard]] bool done() const;
  void result();
  [[nodiscard]] std::size_t subscriber_count() const;
  [[nodiscard]] std::size_t finished() const;
  [[nodiscard]] std::size_t skipped() const;
  [[nodiscard]] std::size_t deferred() const;
  [[nodiscard]] std::size_t retired() const;
  [[nodiscard]] std::size_t revoked() const;

  bool revoke();
  [[nodiscard]] bool revoke_requested() const;
  [[nodiscard]] std::vector<Failure> failures() const;
};

std::size_t revoke_topic(std::string_view pattern);
std::size_t revoke_all();

std::size_t wait_topic(std::string_view pattern);
std::size_t wait_all();
bool wait_topic(std::string_view pattern, weave::duration timeout);
bool wait_all(weave::duration timeout);

void quiesce_topic(std::string_view pattern);
void quiesce_all();
bool quiesce_topic(std::string_view pattern, weave::duration timeout);
bool quiesce_all(weave::duration timeout);
```

### 结局与不变量

每个目标恰好有一个结局；除 `deferred` 外，其余都是终态：

| 结局 | 含义 |
|---|---|
| `delivered` | 回调在撤销成功之前已经完整运行结束。 |
| `failed` | 回调抛异常、帧无法解码或物化成 `T`、投递被取消，或者触发器失败。 |
| `retired` | 订阅者在取快照之后、回调开始之前退订；它计入 `dropped`，不计入 `delivered`，也不产生 `Failure`。 |
| `revoked` | 目标仍活跃时撤销成功：尚未开始，或者已经开始但尚未结束。 |
| `skipped` | `publish_now` 策略把 blocking 目标排除在外（`NowPolicy::skip`）。 |
| `deferred` | 过渡路由状态：`publish_now`（`NowPolicy::defer`）把目标交给后台串行链；它之后会进入某个终态。 |

不变量：`finished() <= subscriber_count()`，`done() == (finished() == subscriber_count())`，`subscriber_count() + skipped()` 等于快照时名字 ∩ 类型的完整目标集合。`subscriber_count()` 不含 `skipped()`，`finished()` 计入每个终态。`delivered = finished - retired - revoked - failed`。topic 和订阅者两级的计数器满足 `dropped = retired + skipped + failed + revoked`。

`failures()` 按完成顺序返回已记录的 `Failure`；每条记录带订阅者标签和异常。某个订阅者失败不会阻止其余订阅者继续尝试。`wait()` 返回只说明计数器已经稳定；下结论之前要检查 `failures()`（或直接调用 `result()`）。`result()` 先等待，再经 `std::rethrow_exception` 重抛第一条记录，没有记录就直接返回。抛出的异常保持原类型。

### 契约

- **句柄共享。** `Publication` 持有 `shared_ptr<Impl>`；副本指向同一帧，通过副本调用 `revoke()` 会影响其他副本。默认构造的句柄或已被移走的句柄无效：`valid()` 为 false，查询返回 0/false/空，`wait`/`result` 抛 `std::logic_error("shuttle: empty Publication handle")`。
- **`wait()` 与 `wait(timeout)`。** 两者都先看 `done()`：已完成帧立即返回（带时限的形式返回 `true`）。否则 `wait()` 阻塞到所有目标进入终态；`wait(timeout)` 最多等 `timeout`，截止时仍有活动目标就返回 `false`。等待是同步类组合等待；停在阻塞点上时，它就是任务当前所在的 weave 内阻塞点，等待任务被取消时会抛 `CancelledError`。没有任务上下文时它是无主等待，没有东西能取消它。帧已经完成时，`timeout <= 0` 不进入阻塞点；帧未完成时，非正截止时间立即超时。
- **自等待致命。** 等待一个只能靠等待任务自己完成的帧（该帧的 `publish_now` 同步段、排在等待任务所在链后面的帧，或者等待投递任务自己的帧），会在第一个阻塞点之前诊断，并通过 `weave::fatal` 结束本次运行。
- **撤销。** `revoke()` 不阻塞，且幂等。只有本次调用新接受撤销时才返回 `true`；帧已经进入终态或已经在撤销，返回 `false`。撤销一旦接受，作用于所有活动目标：未开始的目标直接丢弃；运行中的目标先收到清理钩子（如有），再到下一个 weave 内阻塞点取消。处于 weave 外阻塞（SV 的普通 `#delay`、外部调用）时取消保持生效，等回调到达下一个 weave 内阻塞点才落地；如果回调不再进入阻塞点而是直接返回，目标按 `revoked` 结算。`weave::shield` 保护段落永远不会被取消：回调在等它的代理时在代理处被打断，段落自己在下面跑完；回调之后不再进入阻塞点也一样按 `revoked` 结算。撤销优先于完成；撤销接受前已经完成的目标保持 `delivered`。`revoke_requested()` 在撤销第一次被接受时锁存为 true，完成后仍然保持。
- **清理钩子与撤销。** 清理钩子在撤销进程里同步运行，位置在 `Task::cancel` 之前；它不能阻塞，必须幂等，收到的参数是该帧的 payload 和 `Meta`。钩子抛异常时，异常记为该目标的 `Failure`，目标按 `failed` 结算。受 `shield` 保护的回调区段可能还在使用资源，钩子此时就会运行；钩子管理的状态和受保护区段的状态应当分开。
- **批量撤销**（`revoke_topic` / `revoke_all`）先取调用时的活动帧快照，再返回本次调用新推入撤销状态的帧数。模式先经过订阅模式校验；模式畸形时，在触碰任何帧之前抛 `TopicPatternError`。只影响调用时正在飞行的帧：之后的发布、retained 值、topic 序号和 topic 生命周期都不变。这两个函数都不等待被取消的投递展开。
- **批量等待**（`wait_topic` / `wait_all`）只等待调用时的活动帧快照；调用停在阻塞点期间发布的帧不在其中。`wait_topic` 返回快照大小（没有匹配时为 0）；带时限的形式在快照完成时返回 `true`，截止先到就返回 `false`。被撤销的帧仍会完成，也会满足等待。失败不会汇总：需要错误时，请保留句柄并读取 `failures()`。在投递回调里调用 `wait_all` 一定致命，因为快照总包含正在投递的帧；`wait_topic` 只在模式覆盖当前具体 topic 时致命。在回调里等待无关 topic 合法。
- **静默**（`quiesce_topic` / `quiesce_all`）不是快照等待。每轮重新取快照并等待它；调用方停在阻塞点期间新发布的帧会被下一轮看到。某一轮看到匹配集合为空就返回，从检查到返回之间没有阻塞点。无时限形式返回 `void`，在持续发布的系统里可能永远等待；带时限形式在截止时仍有匹配帧活动就返回 `false`（即使最后一帧在同一时刻完成，空集复查仍会让它返回静默）。静默不取消，也不撤销任何帧。自等待规则与批量等待相同：投递回调里调用 `quiesce_all`，或者 `quiesce_topic` 覆盖当前帧，都会在第一个阻塞点之前判定致命；无关模式合法。
- **失败组合。** `publish_now` 的同步段记录每个失败目标，继续尝试其余目标，并把 defer 分支交给后台链；全部完成后才向发布方重抛第一条异常。调用方拿不到句柄，但被 defer 的目标仍会完成。`publish_serial` / `publish_ordered` / `publish_unordered` 从不把订阅者失败抛给调用方；失败记入 `failures()`，并计入 `failed`。`result()` 只重抛第一条记录，其余仍在 `failures()` 和计数器里可见。

### 失败

| 操作 | 条件 | 结果 |
|---|---|---|
| `wait()`、`wait(d)`、`result()` | 空句柄 | `std::logic_error` |
| `wait()`、`wait(d)`、`result()`、批量等待、静默 | 等待任务停在阻塞点期间被取消 | `weave::CancelledError` |
| `wait(d)`、`wait_topic(..., d)`、`wait_all(d)` | 截止时间先到 | `false` |
| `quiesce_topic(..., d)`、`quiesce_all(d)` | 截止时仍有匹配帧活动 | `false` |
| `result()` | 存在已记录的订阅者失败 | 重抛第一条原异常 |
| `wait` / `result` / 批量等待 / 静默 | 调用只能由调用者自己完成 | 第一个阻塞点之前 `weave::fatal` |
| `revoke_topic`、`wait_topic`、`quiesce_topic` | 模式畸形 | 触碰帧之前抛 `TopicPatternError` |
| `revoke()` | 帧已进入终态或正在撤销 | 返回 `false`（不算错误） |

### 示例

```cpp
auto h = pub.publish_serial(msg);         // or publish_now / publish_ordered / publish_unordered
if (!h.wait(1_ms)) { /* deadline */ }
if (!h.failures().empty()) {
  for (const auto& f : h.failures()) { /* f.subscriber, f.error */ }
}
if (h.revoke()) { /* this call newly accepted revocation */ }

// Snapshot waits
std::size_t n = shuttle::wait_topic("uart0.*"); // frames active at the call
if (!shuttle::wait_all(1_ms)) { /* still busy */ }

// Quiescence: loops over fresh snapshots
shuttle::quiesce_topic("uart0.*");
```

## 订阅 {#subscription}

**头文件：** `<shuttle/subscription.hpp>`

`Subscription` 是一次回调注册的句柄，注册由这些自由函数创建。一次注册对应一个订阅者，入口形态由注册调用固定。

### 速览

| 符号 | 挂起 | 可取消 | 失败 |
|---|---|---|---|
| `Subscription()` | 否 | — | —（空句柄） |
| `Subscription::~Subscription()` | 否 | — | —（最后一个句柄自动退订） |
| `Subscription::valid()` | 否 | — | 不抛异常 |
| `Subscription::unsubscribe()` | 否 | — | —（幂等；空句柄安全） |
| `Subscription::topic()` / `capability()` / `received()` / `dropped()` / `revoked()` | 否 | — | 要求句柄有效 |
| `subscribe<T>(topic, cb, opts)` | 否 | — | `TopicPatternError`；`TypeMismatchError`；`PublishError` 只发生在投递时 |
| `subscribe<T>(topic, nb(cb), opts)` | 否 | — | 同上（入口为 nonblocking） |
| `subscribe_bytes(topic, cb, opts)` | 否 | — | `TopicPatternError`；投递不可编码帧时 `PublishError` |
| `subscribe_with_cleanup<T>(topic, cb, on_cleanup, opts)` | 否 | — | `TopicPatternError`；`TypeMismatchError`；钩子失败在撤销时记录 |

```cpp
class Subscription {
 public:
  Subscription() = default;
  ~Subscription();
  [[nodiscard]] bool valid() const;
  void unsubscribe();

  [[nodiscard]] const std::string& topic() const;
  [[nodiscard]] Capability capability() const;
  [[nodiscard]] std::uint64_t received() const;
  [[nodiscard]] std::uint64_t dropped() const;
  [[nodiscard]] std::uint64_t revoked() const;
};

template <typename T, typename F>
Subscription subscribe(std::string topic, F&& cb, SubOptions opts = {});
template <typename T, typename F>
Subscription subscribe(std::string topic, NonBlocking<F> cb, SubOptions opts = {});
template <typename F>
Subscription subscribe_bytes(std::string topic, F&& cb, SubOptions opts = {});
template <typename F>
Subscription subscribe_bytes(std::string topic, NonBlocking<F> cb, SubOptions opts = {});
template <typename T, typename F, typename R>
Subscription subscribe_with_cleanup(std::string topic, F&& cb, R&& on_cleanup,
                                    SubOptions opts = {});
```

### 契约

- **句柄共享与生命周期。** `Subscription` 持有 `shared_ptr<Impl>`，副本共享一次注册，最后一个析构函数执行退订。`unsubscribe()` 幂等，显式结束注册；退订后 `valid()` 仍为 true，计数器与 `topic()` 仍可读；默认构造的句柄 `valid()` 为 false。除 `valid()` 外的成员都要求句柄有效，库不会替空 `Subscription` 兜底。
- **退订后不再投递。** `unsubscribe()` 立即生效：已经进入快照但回调尚未开始的帧，对这次订阅以 `retired` 结束（计入 `dropped`，不计入 `delivered`，不产生 `Failure`）。已经在运行的回调照常结束，除非帧另行被撤销。删除订阅不会把早先的帧从它们的快照里移除。
- **模式。** `subscribe*` 接受订阅模式：`*` 匹配恰好一段，`>` 只能作为末段并匹配一个或多个后续段。模式畸形（空串、空段、嵌入通配符、`>` 不在末段）时，在创建任何订阅者或类型绑定之前抛 `TopicPatternError`。`topic()` 原样返回模式。
- **类型绑定。** 对具体 topic 的带类型订阅同时声明该 topic 的类型绑定（与构造 `Publisher<T>` 相同），与现有绑定冲突就抛 `TypeMismatchError`。带类型的通配符订阅不做提前检查：类型过滤在每帧的目标集合快照里进行，类型不相交的帧不会选中它。原始字节订阅的过滤标签为空，匹配所有类型标签，不声明类型绑定。
- **带类型回调。** `subscribe<T>` 要求回调签名为 `cb(const T&, const Meta&)`；调用时传入帧内的 `const T&` 和 `Meta`，不复制 `T`。blocking 回调可以到达阻塞点，由后台投递任务调用；帧被撤销时，它会在 weave 内阻塞点收到取消。`nb(cb)` 重载保存同样的签名，但在 `publish_now` 的同步段里同步调用，回调不得进入阻塞点。
- **字节回调。** `subscribe_bytes` 接收 `cb(const std::vector<std::byte>&, const Meta&)`，传入帧的编码字节，绝不把它重新解释成 `T`。要把带类型的帧投递给字节订阅者，发布类型必须有编解码器。没有编解码器的类型仍可直接投递给 C++ 类型订阅者；一旦投递给字节订阅者或 SV 订阅者，就抛 `PublishError`（`frame ... was not materialized as a C++ object`）。`publish_now` 下该异常到达发布方；后台发布下它记为该目标的 `Failure`，并计入 `failed`。
- **清理钩子。** `subscribe_with_cleanup<T>` 注册 blocking 入口并附带钩子 `on_cleanup(const T&, const Meta&)`。钩子属于这次注册本身；撤销命中这个订阅者且目标仍活跃时，钩子运行一次。它运行在撤销进程里，位置在回调任务于下一个 weave 内阻塞点取消之前，收到的 payload 和元数据与回调一致。钩子不能阻塞，必须幂等，并释放回调获取的资源。只有 blocking 入口带钩子，没有 nonblocking 变体。钩子先于取消运行，可能和仍受 `shield` 保护的回调区段并发；这些资源应分开管理，或者把释放当作提示。钩子抛异常时，异常记为该目标的 `Failure`，目标按 `failed` 结算。
- **普通订阅上的 `SubOptions`。** broker 不为 `subscribe*` 存逐订阅者队列；`max_pending` 和 `overflow` 为了接口统一而接受，目前不产生效果。真正使用它们的是 `Mailbox` / `mailbox_bytes`。因此 `subscribe` 不诊断这些选项，构造 mailbox 时才诊断。
- **回调存储。** 回调经类型擦除存入类似 `std::function` 的存储，必须能按上述签名调用。捕获对象随注册一起拷贝或移动，存活到订阅销毁或退订。
- **计数器。** `received()` 是这个订阅者以 `delivered` 结束的帧数；`dropped()` 是这个订阅者的 `retired + skipped + failed + revoked`；`received() + dropped()` 统计名字 ∩ 类型目标集合包含该订阅者的每一帧。`revoked()` 是 `dropped()` 里的 `revoked` 分量。读取计数器快照是只读操作，不影响投递。

### 失败

| 操作 | 条件 | 结果 |
|---|---|---|
| `subscribe*` | 模式畸形（空串、空段、嵌入通配符、`>` 不在末段） | 创建状态之前抛 `TopicPatternError` |
| 对具体 topic 的 `subscribe<T>`、`subscribe_with_cleanup<T>` | topic 已绑定另一个类型标签 | `TypeMismatchError` |
| `subscribe<T>(topic, cb)` / `nb(cb)` | 回调签名不匹配 | 编译期 `static_assert` |
| `subscribe_bytes` | 回调签名不匹配 | 编译期 `static_assert` |
| 投递时的回调 | 回调抛异常；帧无法解码或物化；字节订阅者遇到不可编码类型 | 记录 `Failure`，计入 `failed`；`publish_now` 向发布方重抛第一条异常 |
| 撤销时的清理钩子 | 钩子抛异常 | 记录 `Failure`，目标按 `failed` 结算 |
| `unsubscribe()` | 目标正在或已经进入投递 | 该目标按 `retired` 结算，不产生 `Failure` |

### 示例

```cpp
auto s1 = shuttle::subscribe<UartTx>("uart0.tx",
    [](const UartTx& tx, const shuttle::Meta& m) { /* blocking entry */ });

auto s2 = shuttle::subscribe<UartTx>("uart0.*",
    shuttle::nb([](const UartTx& tx, const shuttle::Meta& m) { /* nonblocking entry */ }));

auto s3 = shuttle::subscribe_bytes("uart0.>",
    [](const std::vector<std::byte>& bytes, const shuttle::Meta& m) { /* raw */ });

auto s4 = shuttle::subscribe_with_cleanup<UartTx>("uart0.tx",
    [](const UartTx&, const shuttle::Meta&) { /* may suspend */ },
    [](const UartTx&, const shuttle::Meta&) { /* cleanup: must not block */ });
```

## 发布者 {#publisher}

**头文件：** `<shuttle/publisher.hpp>`

`Publisher<T>` 把一个具体 topic 绑定到消息类型 `T`，用来发布该类型的帧。它不保存 broker 状态，除 topic 名称外没有别的成员；类型绑定和计数器都在 broker 里。

### 速览

| 符号 | 挂起 | 可取消 | 失败 |
|---|---|---|---|
| `Publisher<T>(topic)` | 否 | — | `TopicPatternError`；`TypeMismatchError` |
| `publish_now(msg, policy)` | 否，同步段不进入阻塞点；blocking 目标按策略处理 | — | `CapabilityError`（`reject`）、`PublishError`（编码 / 深度）、重抛第一条回调异常 |
| `publish_serial(msg, trig)` | 否（立即返回） | — | 后台失败记在句柄上 |
| `publish_ordered(msg, trig)` | 否（立即返回） | — | 后台失败记在句柄上 |
| `publish_unordered(msg, trig)` | 否（立即返回） | — | 后台失败记在句柄上 |
| `set_retained(bool)` | 否 | — | topic 名称非法时抛 `TopicPatternError` |
| `retained()` | 否 | — | 不抛异常 |
| `topic()` | 否 | — | 不抛异常 |

```cpp
template <typename T>
class Publisher {
 public:
  explicit Publisher(std::string topic);

  Publication publish_now(T msg, NowPolicy policy = NowPolicy::defer) const;
  Publication publish_serial(T msg, Trigger trig = {}) const;
  Publication publish_ordered(T msg, Trigger trig = {}) const;
  Publication publish_unordered(T msg, Trigger trig = {}) const;

  void set_retained(bool r) const;
  [[nodiscard]] bool retained() const;
  [[nodiscard]] const std::string& topic() const noexcept;
};
```

### 契约

- **构造**经 broker 的类型声明校验 topic 必须为具体名称（非空、无通配符、无空段），并把它绑定到 `type_tag_of<T>()`。名称畸形抛 `TopicPatternError`；topic 已绑定其他标签抛 `TypeMismatchError`。每个 `Publisher` 副本都指向同一个 topic；同一 topic 上再构造一个 `Publisher<T>` 合法，会复用现有绑定。`Publisher` 是值对象，副本之间除了 topic 名称不共享别的东西；同一 topic 的所有发布者共享序号和链。
- **按值传入。** `publish_*` 的参数是 `T msg`，随后在帧里存一份 `const T`。右值（`publish_serial(Tx{...})`）先移入参数再移入帧；左值拷贝进帧。订阅者拿到帧内的 `const T&`，不拥有副本；需要在回调结束后继续使用就自行拷贝。
- **`publish_now(msg, policy)`** 在调用方栈上执行同步段。只有 nonblocking 入口的目标会在同步段被调用，顺序为注册顺序。blocking 入口的目标在循环前就被分离出来，按 `policy` 处理：`defer` 交给该 topic 的后台串行链，返回的句柄覆盖它们；`skip` 把它们从本次目标集合里移除并计入 `skipped()`；`reject` 在发布前抛 `CapabilityError`（类型绑定、序号和 retained 都不变）。调用返回时，nonblocking 部分已经完成。同步目标失败时，broker 记录每次失败，继续尝试剩余目标，并把 defer 分支交给后台链；之后才向发布方重抛第一条异常，此时不返回句柄。
- **`publish_serial(msg, trig)`** 把一帧排进该 topic 唯一的后台串行链，并立即返回句柄。每个 topic 一次只运行一个回调，顺序为加入顺序（触发器立即就绪时就是发布顺序）。blocking 和 nonblocking 入口都支持；blocking 回调在投递任务里运行，可以到达阻塞点。触发器只推迟帧加入链的时刻，等待中的帧不占住链。
- **`publish_ordered(msg, trig)`** 为每个目标订阅者启动一个后台投递任务，并立即返回。目标之间并发；同一个 `(topic, subscriber)` 对保持链顺序（触发器立即就绪时是发布顺序）。一个 blocking 订阅任务可以独立停在阻塞点上，不受其他订阅者影响。
- **`publish_unordered(msg, trig)`** 为每个目标启动一个各自独立的后台投递任务，并立即返回。它不加入任何链，也不记录自等待依赖：同一订阅者的单元可以重叠、以任意顺序完成；同一 topic 上，`unordered` 单元可能越过 `serial`/`ordered` 帧，也可能被它们越过。触发器只推迟这些单元自己的启动时刻。
- **顺序。** `serial` 在每个 topic 上按 FIFO 投递；`ordered` 在每组 `(topic, subscriber)` 上按 FIFO 投递；`unordered` 不承诺顺序。不同发布方式之间（`now` / `serial` / `ordered` / `unordered`）不承诺顺序：同一 topic 上，`ordered` 帧可能跑到 `serial` 帧前面，`unordered` 单元可能重叠或被这两类帧越过。`publish_now` 的订阅者回调按注册顺序调用；`serial` 按目标加入顺序调用；`ordered` 为每个订阅者单独起任务；`unordered` 的调用顺序未指定。
- **Retained。** `set_retained(true)` 打开该 topic 的锁存：打开后，每一帧发布时都保存为该 topic 的最新帧；新的匹配订阅者在注册时收到这一帧（C++ 和 nonblocking 入口在注册调用内完成重放；SV blocking 入口由后台仿真进程异步重放）。`set_retained(false)` 关闭锁存并丢弃缓存帧。重放遵守普通名字 ∩ 类型过滤；topic 序号和 `revoke_*` 不影响 retained 状态。`retained()` 报告锁存是否打开（未知 topic 返回 false）。
- **生命周期。** 发布后立刻销毁发布者对象没问题；帧保存自己的 `const T` payload，其余帧状态由 broker 持有。销毁发布者不会移除 topic 绑定、retained 帧或序号。
- **后台投递失败**（回调异常、解码失败、触发器失败）不会成为 `publish_serial` / `publish_ordered` / `publish_unordered` 的异常；它们记录在返回的 `Publication` 上，并计入 `failed`。`publish_now` 按前面的规则，在任何目标失败时于全部处理结束后向调用方重抛第一条同步异常。
- **不要在回调里发布到自己的 topic 再等待结果。** 用 `serial` 或 `ordered` 时，这种等待从构造上就会死锁；换一个 topic 或改用 mailbox，或者让等待调用处的自等待诊断结束运行。用 `unordered` 时，内层单元不加入任何链，可以在回调等待期间完成，因此不会触发这项诊断。

### 失败

| 操作 | 条件 | 结果 |
|---|---|---|
| `Publisher<T>(topic)` | topic 名称为空、畸形或含通配符 | `TopicPatternError` |
| `Publisher<T>(topic)` | topic 已绑定另一个类型标签 | `TypeMismatchError` |
| `publish_now` | 存在 blocking 目标且策略为 `NowPolicy::reject` | 发布前抛 `CapabilityError` |
| `publish_now` | 同步回调抛异常；嵌套 `publish_now` 超过 `kMaxNowDepth`（8） | 深度超限抛 `PublishError`；否则在全部目标处理完、defer 交出后重抛第一条订阅者异常 |
| `publish_now` / `publish_serial` / `publish_ordered` / `publish_unordered` | payload 无法编码给字节或 SV 订阅者 | `PublishError`（`now` 直接抛；后台投递记录为 `Failure`） |
| `set_retained` | topic 名称畸形或含通配符 | `TopicPatternError` |
| 任意发布 | 帧被撤销，或后台目标失败 | 只体现在 `Publication` 计数器；不向发布方抛异常 |

### 示例

```cpp
shuttle::Publisher<UartTx> pub("uart0.tx");
auto h0 = pub.publish_now(msg);                    // NowPolicy::defer default
auto h1 = pub.publish_now(msg, shuttle::NowPolicy::skip);
auto h2 = pub.publish_serial(msg);                 // immediate trigger
auto h3 = pub.publish_serial(msg, shuttle::after(ev));
auto h4 = pub.publish_ordered(msg, shuttle::after(10_us));
auto h5 = pub.publish_unordered(msg, shuttle::after(10_us));

pub.set_retained(true);
if (pub.retained()) { /* latch enabled */ }
```

## Mailbox {#mailbox}

**头文件：** `<shuttle/mailbox.hpp>`

`Mailbox<T>` 是带队列的订阅者：它把“每帧都跑回调”换成“等下一帧”。它注册一个 nonblocking 入口，入口只负责把帧推进队列；因此目标集合、retained 重放和计数器都与其他订阅者一样，队列本身独立于 broker 状态。

### 速览

| 符号 | 挂起 | 可取消 | 失败 |
|---|---|---|---|
| `MailboxItem<T>{value, meta}` | 否 | — | 可拷贝的值语义 |
| `Mailbox<T>()` | 否 | — | —（空句柄） |
| `mailbox<T>(pattern, opts)` | 否 | — | `TopicPatternError`；`TypeMismatchError`；有界加 `block` 时 `std::invalid_argument` |
| `mailbox_bytes(pattern, opts)` | 否 | — | `TopicPatternError`；有界加 `block` 时 `std::invalid_argument` |
| `Mailbox::valid()` | 否 | — | 不抛异常 |
| `Mailbox::recv()` | 是，直到有项或关闭且排空 | 是 | 空句柄抛 `std::logic_error`；关闭且排空抛 `MailboxClosed` |
| `Mailbox::recv(timeout)` | 有截止时间 | 是 | `std::logic_error`；`MailboxClosed`；超时返回 `std::nullopt` |
| `Mailbox::try_recv()` | 否 | — | 空句柄抛 `std::logic_error`；队列空返回 `std::nullopt` |
| `Mailbox::size()` / `closed()` / `received()` / `overflowed()` / `pattern()` / `subscription()` | 否 | — | 空句柄也安全，不抛异常（返回默认值或空值） |
| `Mailbox::close()` | 否 | — | —（幂等；空句柄安全） |

```cpp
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
Mailbox<T> mailbox(std::string pattern, SubOptions opts = {});
inline Mailbox<std::vector<std::byte>> mailbox_bytes(std::string pattern, SubOptions opts = {});
```

### 契约

- **构造。** `mailbox<T>` 是唯一创建入口，构造函数私有。它 `static_assert` 要求 `T` 可拷贝构造（只传字节时改用 `mailbox_bytes`），校验选项，然后注册一个 nonblocking 带类型订阅者，与 `subscribe<T>` 等价；因此它进入目标集合，也像其他订阅一样接收 retained 重放。`mailbox_bytes` 注册 nonblocking 原始字节订阅者（过滤标签为空，匹配所有类型标签）。两者的模式都经订阅注册校验，`TopicPatternError` 向外传播。有界 mailbox 选 `OverflowPolicy::block` 时，在任何注册之前抛 `std::invalid_argument`。
- **顺序。** 队列顺序等于回调调用顺序。`publish_serial` 下是加入顺序；`publish_ordered` 下是这个订阅者链上的顺序（发布顺序）；`publish_now` 下是 nonblocking 入口之间的注册顺序；`publish_unordered` 不保证顺序。跨发布方式不承诺顺序。
- **容量与溢出。** `max_pending == 0` 表示无界。`max_pending > 0` 时：`drop_oldest` 在入队前弹出队首，并增加 `overflowed()`；`drop_newest` 丢弃新来的项，增加 `overflowed()`，队列不变；`reject` 在投递回调里抛 `MailboxOverflowError`，它成为该订阅者的 `Failure` 并计入 `dropped` 的 `failed` 分量（`publish_now` 下异常还会到达发布方）。`block` 在构造时拒绝。`received()` 统计推入队列的帧数，包含之后被 `drop_oldest` 驱逐的项；它不等于 `size() + overflowed()`。关闭后的 mailbox 忽略新推入，`received` / `overflowed` 都不增加。
- **`recv()`** 阻塞到队列非空，然后移出队首项。mailbox 已关闭且队列为空时，抛 `MailboxClosed("shuttle: receiving from a closed mailbox (queue drained)")`。它停在 weave 内阻塞点上，等待任务被取消时可能抛 `CancelledError`。`close()` 之后，`recv()` / `recv(timeout)` / `try_recv()` 仍可排空已入队的项。
- **`recv(timeout)`** 最多等待 `timeout`。截止前队列里已有项就返回该项（先检查队列再判断截止，已经投递的帧不会因为超时丢失）；截止时队列为空返回 `std::nullopt`；mailbox 已关闭且排空则抛 `MailboxClosed`，与 `recv()` 相同。`timeout <= 0` 是立即查询。
- **`try_recv()`** 不阻塞，对已关闭的 mailbox 也不抛异常：队列为空返回 `std::nullopt`，否则返回队首项。句柄无效时抛 `std::logic_error("shuttle: empty Mailbox handle")`。轮询循环可以在 `close()` 之后继续调用它，把剩余项排空。
- **`close()`** 幂等。它退订底层订阅（不再有新帧以它为目标；已经进入快照但尚未开始的投递在投递时以 `retired` 结束），并唤醒所有阻塞的 `recv`；队列中已有项仍可读取直到排空。关闭后 `closed()` 为 true。`valid()` 只报告句柄是否非空，不报告 mailbox 是否打开：`close()` 之后它仍为 true。对空句柄调用 `close()` 是空操作。
- **诊断。** `pattern()` 返回订阅模式（空句柄返回空串）；`subscription()` 返回底层 `Subscription` 句柄，它的 `received()` / `dropped()` / `revoked()` 在投递层计数，补充队列层的 `received()` / `overflowed()`。`received()` / `overflowed()` 是队列计数器，`size()` 是当前队列长度，`closed()` 是关闭标志。`Mailbox` 副本共享队列和订阅；所有副本销毁后由最后一个 `Subscription` 析构函数退订。
- **自等待。** 在填满 mailbox 所必需的回调里接收同一个 mailbox，从构造上就会死锁；等待处的诊断只覆盖帧等待，所以不要在自己的帧投递回调里等待由自己这个帧喂入的 mailbox。nonblocking 回调向 mailbox 发布是安全的，因为推入不会阻塞。

### 失败

| 操作 | 条件 | 结果 |
|---|---|---|
| `mailbox<T>` / `mailbox_bytes` | 模式畸形 | `TopicPatternError` |
| `mailbox<T>` | topic 已绑定另一个类型标签 | `TypeMismatchError` |
| `mailbox<T>` / `mailbox_bytes` | `max_pending > 0` 且 `OverflowPolicy::block` | `std::invalid_argument` |
| `mailbox<T>` | `T` 不可拷贝构造 | 编译期 `static_assert` |
| `recv()` / `recv(timeout)` / `try_recv()` | 句柄无效 | `std::logic_error` |
| `recv()` | 已关闭且队列排空 | `MailboxClosed` |
| `recv(timeout)` | 截止时间先到 | `std::nullopt` |
| `try_recv()` | 队列为空 | `std::nullopt` |
| 有界 mailbox 使用 `reject` 时队列满 | 投递 | 投递回调内抛 `MailboxOverflowError`，转成 `Failure` / `failed` |
| 把不可编码的带类型帧投给 `mailbox_bytes` | 没有编解码器 | `PublishError` 记录为 `Failure` / `failed` |

### 示例

```cpp
auto mb = shuttle::mailbox<Resp>("dev.resp",
                                 {16, shuttle::OverflowPolicy::drop_oldest});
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

## 请求与应答 {#requester}

**头文件：** `<shuttle/requester.hpp>`

`Requester<TReq, TResp>` 是请求 / 应答的请求方；`Call<TResp>` 是一次未完成的请求；`serve` / `serve_with_cleanup` 是应答方。两者都建立在普通发布订阅原语和帧头 `corr_id` 之上：`Requester` 分配 id，订阅一个 nonblocking 应答入口，并按 id 路由回复；`serve` 订阅请求模式，再用 `publish_now` + `NowPolicy::skip` 发布处理函数的答案，同时回显 `corr_id`。

### 速览

| 符号 | 挂起 | 可取消 | 失败 |
|---|---|---|---|
| `Requester<TReq, TResp>(req_topic, resp_topic)` | 否 | — | `std::invalid_argument`（topic 为空或相同）；`TopicPatternError`；`TypeMismatchError` |
| `Requester::valid()` / `req_topic()` / `resp_topic()` / `next_corr_id()` / `inflight()` / `stale_responses()` | 否 | — | 有效句柄上不抛异常 |
| `Requester::send_serial(req, trig)` / `send_ordered(req, trig)` / `send_unordered(req, trig)` / `send_now(req, policy)` | 否（返回 `Call`；`send_now` 执行同步段） | — | 空句柄抛 `std::logic_error`；`send_now` 的发布错误向外传播；后台失败记在调用的 publication 上 |
| `Call<TResp>()` | 否 | — | 空句柄（查询安全） |
| `Call::valid()` / `corr_id()` / `publication()` / `queued()` / `cancelled()` | 否 | — | 不抛异常 |
| `Call::recv()` | 是，直到有回复或取消 | 是 | 空句柄返回 `nullopt`；等待任务被取消时抛 `weave::CancelledError` |
| `Call::recv(timeout)` | 有截止时间 | 是 | 超时或取消返回 `std::nullopt`；`weave::CancelledError` |
| `Call::wait_for(n, timeout)` / `wait_all(timeout)` | 有截止时间 | 是 | 超时或取消时返回较少的回复；`weave::CancelledError` |
| `Call::cancel()` | 否 | — | 幂等；空句柄安全 |
| `Call::revoke()` | 否 | — | 帧进入终态或正在撤销时返回 `false`；幂等 |
| `serve<TReq, TResp>(pattern, resp_topic, handler, opts)` | 否 | — | `std::invalid_argument`；`TopicPatternError`；`TypeMismatchError` |
| `serve<TReq, TResp>(..., nb(handler), opts)` | 否 | — | 同上（nonblocking 注册） |
| `serve_with_cleanup<TReq, TResp>(..., handler, on_cleanup, opts)` | 否 | — | 同上；钩子失败在撤销时记录 |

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

### 契约

#### Requester

- **构造。** 请求和应答 topic 都必填，且不能相同；否则在创建任何状态之前抛 `std::invalid_argument`（`shuttle: request/response needs two non-empty topic names`、`shuttle: request/response topics must differ`）。请求 topic 按具体 topic 校验，并经内部请求发布者绑定到 `TReq`；应答 topic 作为 `TResp` 的 nonblocking 带类型订阅注册（具体应答 topic 同时绑定到 `TResp`）。名称畸形抛 `TopicPatternError`，标签冲突抛 `TypeMismatchError`。构造没有“无效句柄”状态；成功构造后 `valid()` 为 true。
- **关联 id。** `corr_id` 由进程级 broker 计数器分配，跳过 0（`next_corr_id()` 报告下一个值）。C++ 与 SV 请求方共用这个序列，共享应答 topic 的两个活跃调用不会拿到同一个 id。id 写进请求帧的 `Meta::corr_id`，`serve` 再把它回显到应答帧。`send_*` 返回的 `Call` 的 `corr_id()` 就是分配到的 id。
- **发送。** `send_serial` / `send_ordered` / `send_unordered` 走对应的后台发布方式，立即返回；`send_now` 在调用方栈上按给定策略（默认 `defer`）执行 `publish_now`。四种方式都先把调用槽登记进表，再发布帧；因此 nonblocking 应答方在 `publish_now` 内立即回答时，调用槽已经存在，回复直接入队；`send_now` 返回时 `queued()` 已经是 1。返回的 `Call` 的 `publication()` 是请求帧句柄，可查完成、失败和 `subscriber_count()`。发布抛异常时（例如 `send_now` 遇到 `NowPolicy::reject` 或回调异常），异常向调用方传播，不会返回可用调用。
- **回复路由。** 应答订阅是 `TResp` 的 nonblocking 入口。回复帧解包为 `TResp`，按 `corr_id` 送进对应调用的队列。id 找不到活跃调用的帧（超时、被移除、已取消，或者取消后才发布）计入 `stale_responses()`，不会悄悄丢掉；接收路径也不因它们抛异常。类型不匹配的应答不会到达该请求方（不是目标）。`inflight()` 报告活跃调用槽数量（过期槽在发送时清理）。`stale_responses()` 统计每条找不到活跃且未取消调用的回复。
- **生命周期。** `Call` 通过请求方的表保持调用槽存活；只要请求方和表存在，应答订阅就保持注册。丢弃 `Call` 而不取消，调用槽会过期；槽清理后到达的回复计入 stale。不再等待某个调用时，显式调用 `cancel()` 或 `revoke()`。

#### Call

- **查询。** 默认构造的 `Call` `valid()` 为 false；此时 `corr_id()` 为 0，`publication()` 无效，`queued()` 为 0，`cancelled()` 为 true。无效调用上的 `recv()` / `wait_for()` / `wait_all()` 不阻塞，分别返回 `std::nullopt` / 空 vector。`queued()` 是当前未读回复数，`cancelled()` 是粘性取消标志。
- **`recv()`** 阻塞到有回复入队或者调用被取消，然后按 FIFO 返回最早一条。它不会把已经入队的回复变成超时或取消：队列和取消标志的检查先于进入阻塞点。等待任务被 weave 取消时抛 `CancelledError`；调用 `cancel()` 则让它返回 `std::nullopt`。
- **`recv(timeout)`** 先检查队列，再最多等 `timeout`；超时或调用已取消时返回 `std::nullopt`。`timeout <= 0` 是立即查询。
- **`wait_for(n, timeout)`** 在一个整次调用共享的截止时间内收集最多 `n` 条回复，截止时间不按每条回复重置。收满 `n` 条就返回；调用被取消或截止先到也提前返回，此时条数少于 `n`，并写一条 debug 日志。等待前先检查队列，已经送达的回复不会因截止而丢失。
- **`wait_all(timeout)`** 等价于 `wait_for(subscriber_count(), timeout)`：期望条数取请求帧的 `subscriber_count()`（没有 publication 句柄时为 0），发布时已经固定。它假定每个目标恰好回答一次；可能不回答的应答方要用 `recv` 或 `wait_for`。被撤销的帧仍保留固定快照计数；缺少的答案表现为超时，而不是无限等待。
- **`cancel()`** 不阻塞，且幂等。它置取消标志、清空队列中的回复、唤醒停在阻塞点上的 `recv` / 等待（它们返回空），并从请求方的表里移除调用槽；之后到达的回复计入 `stale_responses()`。它不撤销请求帧。
- **`revoke()`** 是 `publication().revoke()` 加 `cancel()`：它先尝试撤销请求帧（返回帧的 `revoke()` 结果：只有本次新接受撤销才为 `true`；帧已经进入终态、正在撤销或者没有 publication 时为 `false`），然后无论结果如何都取消调用。它不阻塞且幂等；先 `cancel()` 再 `revoke()` 仍会尝试撤销帧（C++ 不会因为调用的取消标志而短路；SV 会短路，见 [SV API](sv.md#request-and-response)）。被撤销的请求由 broker 结算，之后即使有回复也会被丢弃或计入 stale。
- **`publication()`** 返回请求帧的 `Publication`；可以用它查看 `failures()`、`subscriber_count()` 和 `revoke_requested()`。请求帧完成后 `done()` 为 true。

#### serve

- **Topic。** 请求 `req_pattern` 可以是订阅模式（允许通配符）；应答 `resp_topic` 是具体 topic。两者都不能为空，且字符串不能相同；否则在创建任何订阅或发布者之前抛 `std::invalid_argument`。应答 topic 等于请求模式会让串行链死锁，所以直接拒绝。
- **处理函数形态。** `serve<TReq, TResp>(req_pattern, resp_topic, handler)` 要求 `handler(const TReq&, const Meta&) -> TResp`，这是 blocking 处理函数，可以到达阻塞点。nonblocking 重载接受 `nb(handler)`，在发布方栈上同步调用，处理函数不得进入阻塞点。`serve_with_cleanup` 同时要求 `handler(const TReq&, const Meta&) -> TResp` 和 `on_cleanup(const TReq&, const Meta&) -> void`，它注册 blocking 入口加清理钩子，对应 `subscribe_with_cleanup`。
- **注册与回复。** 返回的 `Subscription` 是请求注册；应答发布者为 `TResp` 建在 `resp_topic` 上（校验具体名称并绑定 `TResp`，失败时抛 `TopicPatternError` / `TypeMismatchError`）。每个请求把解包后的 `TReq` 和元数据交给处理函数，再通过 `publish_now` + `NowPolicy::skip` 把返回的 `TResp` 发布到 `resp_topic`，同时带上请求的 `corr_id`；因此应答 topic 上的 blocking 订阅者绝不会成为回复目标（计入 `skipped()`）。撤销后的请求按撤销规则处理：broker 结算请求目标，撤销之后才计算出的回复不会作为回复投递（以请求帧的终态为准）。处理函数异常按普通投递失败规则处理：成为该请求目标的 `Failure`，不会抛给请求方。
- **清理钩子。** `serve_with_cleanup` 携带 `on_cleanup(const TReq&, const Meta&)`。撤销命中时，它在撤销进程里、处理任务于下一个 weave 内阻塞点取消之前运行，收到解码后的请求和元数据；它不能阻塞，必须幂等，并释放处理函数获取的资源。没有 nonblocking 清理变体。钩子抛异常时记为该目标的 `Failure`。
- **没有请求方状态。** `serve` 从不等待请求完成，也不管理 `Call` 对象；调用由请求方自己持有。应答帧自己的计数器属于内部状态（它的 `Publication` 不暴露）；应答投递失败记在这个内部帧上，请求目标除非处理函数抛异常，否则按正常规则结算。

### 失败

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

### 示例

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

## 内省 {#introspection}

**头文件：** `<shuttle/broker.hpp>`

这些只读查询不进入阻塞点，不修改状态，也不校验 topic 名称；畸形或未知名称只是查不到结果。

### 速览

| 符号 | 挂起 | 可取消 | 失败 |
|---|---|---|---|
| `broker::TopicInfo` | 否 | — | —（值结构体） |
| `broker::topics()` | 否 | — | 不抛异常 |
| `broker::topic_info(name)` | 否 | — | 不抛异常；未知 topic 返回 `std::nullopt` |

```cpp
namespace shuttle::broker {

struct TopicInfo {
  std::string topic_name;
  std::string type_tag;          // empty if no type binding has been formed yet
  bool retained = false;
  std::size_t subscriber_count = 0; // name-only match count, type not considered

  std::uint64_t published = 0;
  std::uint64_t delivered = 0;
  std::uint64_t dropped = 0;
  std::uint64_t retired = 0;
  std::uint64_t skipped = 0;
  std::uint64_t failed = 0;
  std::uint64_t revoked = 0;
  std::uint64_t deferred = 0;    // cumulative deliveries handed to the background chain
};

std::vector<TopicInfo> topics();
std::optional<TopicInfo> topic_info(std::string_view name);

}  // namespace shuttle::broker
```

### 契约

- **`topics()`** 列出至少发布过一帧的 topic；只声明过发布者或者只被订阅、尚未发布过的 topic 不在结果里。结果按 topic 名称排序。每项都是调用时的计数器快照；之后的发布不会更新已返回的副本。
- **`topic_info(name)`** 返回单个 topic 的同样快照；该 topic 从未发布时返回 `std::nullopt`。`topic_name` 是具体 topic；类型绑定尚未形成时 `type_tag` 为空（例如只有纯通配符订阅、没有发布过）。`retained` 反映锁存状态。
- **计数器。** `published` 是该 topic 已发布的帧数；`delivered` / `failed` / `retired` / `skipped` / `revoked` 按目标结局计数，一个帧有多个目标时每个目标各加一次。`dropped = retired + skipped + failed + revoked` 恒成立。`deferred` 是 `publish_now` 在 `defer` 下交给后台串行链的投递累计次数；它是路由计数，不是终态（同一投递之后还会在某个终态计数里再出现一次）。`subscriber_count` 是模式匹配该 topic 名称的订阅数，**不**按类型过滤；需要带类型的精确目标数时，读帧句柄的 `Publication::subscriber_count()`。
- 这些查询直接读取 broker 状态，在回调里和任意仿真进程里都安全。它们不影响日志，也不改变计数器。

### 示例

```cpp
for (const auto& info : shuttle::broker::topics()) {
  if (info.retained) { /* ... */ }
}
if (auto info = shuttle::broker::topic_info("uart0.tx"); info.has_value()) {
  // info->published, delivered, dropped, retired, skipped, failed, revoked,
  // deferred, subscriber_count, type_tag, retained
}
```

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

- [概念：终态与撤销](../concepts.md)：计数器和失败记录实现的规则。
- [SystemVerilog API](sv.md)：同一套接口，但不使用异常。
- [后端：诊断与错误通道](../backends.md)：DPI 错误报告和日志行为。
