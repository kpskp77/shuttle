# 发布、投递与内省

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
