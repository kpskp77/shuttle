# 发布与订阅

发布相关的接口由三个句柄和一个只读查询命名空间组成：`Publisher<T>` 创建帧，`Publication`
追踪单帧到完成，`Subscription` 持有一个注册，`shuttle::broker` 提供每个 topic 的快照。

## 速览

- `Publication` — 单帧的完成句柄，带计数器、失败记录和撤销入口。
- `Subscription` — 一次回调注册的句柄。
- `Publisher<T>` — 把具体 topic 绑定到消息类型 `T`，并发布该类型的帧。
- `shuttle::broker::topics` / `topic_info` — topic 计数器和 retained 状态的只读快照。

## 发布句柄与批量操作 {#publication}

**头文件：** `<shuttle/publication.hpp>`

`Publication` 是一帧的完成句柄。每次 `publish_now`、`publish_serial`、`publish_ordered` 和
`publish_unordered` 都会返回一个。它携带该帧的目标数、各结局计数、失败记录和撤销入口。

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

一帧的每个目标恰好有一种结局，除 `deferred` 外都是终态：

| 结局 | 含义 |
|---|---|
| `delivered` | 回调在该目标的撤销被接受之前完整运行结束。 |
| `failed` | 回调抛异常、帧无法解码或物化、投递被取消，或者触发器失败。 |
| `retired` | 订阅者在取快照之后、回调开始之前退订；它计入 `dropped`，不计入 `delivered`，也不产生 `Failure`。 |
| `revoked` | 目标仍活跃时撤销被接受：尚未开始，或者已经开始但尚未结束。 |
| `skipped` | `publish_now` 的策略排除了 blocking 目标，对应 `NowPolicy::skip`。 |
| `deferred` | 过渡状态：`publish_now` 使用 `NowPolicy::defer`，把目标交给后台串行链；它稍后会变成某个终态。 |

不变量包括：`finished() <= subscriber_count()`；
`done() == (finished() == subscriber_count())`；`subscriber_count() + skipped()` 等于快照时
名字 ∩ 类型的完整目标集合。`subscriber_count()` 不含 `skipped()`，`finished()` 计入每个终态。
`delivered = finished - retired - revoked - failed`。topic 级和订阅者级的计数器都满足
`dropped = retired + skipped + failed + revoked`。

`failures()` 按完成顺序返回记录的 `Failure`，每条包含订阅者标签和异常。某个订阅者失败不会阻止
其他订阅者被尝试。`wait()` 返回只说明计数器已经稳定；判断成功前还要检查 `failures()`，或者用
`result()`。`result()` 先等待，再通过 `std::rethrow_exception` 重抛第一条异常；没有异常时直接返回。
重抛保留原异常类型。

### 句柄与等待

`Publication` 持有一个 `shared_ptr<Impl>`。副本共享同一帧，所以通过某个副本调用 `revoke()` 会
影响其他副本。默认构造或被移动走的句柄无效：`valid()` 为 false，查询返回 0、false 或空，`wait` /
`result` 抛出 `std::logic_error("shuttle: empty Publication handle")`。

`wait()` 和 `wait(timeout)` 都先看 `done()`。已经完成的帧立即返回，带时限的形式返回 `true`；
否则 `wait()` 阻塞到所有目标进入终态，`wait(timeout)` 最多阻塞 `timeout`，截止时仍有目标活跃就
返回 `false`。等待是同步组合等待；进入阻塞点时，它是 weave 内阻塞点，等待任务被取消就会抛
`CancelledError`。没有任务上下文时，等待没有所有者，不会收到取消。帧已经完成时，
`timeout <= 0` 不会进入阻塞点；帧未完成时，非正截止时间立即超时。

等待一个完成条件依赖等待者自身的帧，会在第一个阻塞点之前被判定，并通过 `weave::fatal` 结束运行。
这类情况包括：帧自身的 `publish_now` 同步段、排在等待帧所在串行链后面的帧，以及正在投递的任务
自己的帧。

### 撤销

`revoke()` 不阻塞，且幂等。只有本次调用新接受撤销时才返回 `true`；帧已经进入终态或已经在撤销时
返回 `false`。撤销一旦被接受，就作用于所有活动目标。尚未开始的目标被丢弃；运行中的目标先收到
清理钩子（如果注册了钩子），再到下一个 weave 内阻塞点被取消。目标处于 weave 外阻塞时，例如
SV 的普通 `#delay` 或外部调用，取消保持待触发状态，等回调到达下一个 weave 内阻塞点才生效；如果
回调不再进入阻塞点而直接返回，目标按 `revoked` 结算。`weave::shield` 区段永远不会被取消：回调
在等待代理时会在代理处被打断，区段本身继续运行直到结束。回调之后不再进入阻塞点，也仍按
`revoked` 结算。撤销优先于完成；撤销被接受前已经完成的目标保持 `delivered`。
`revoke_requested()` 在撤销第一次被接受时锁存为 true，完成后仍然保持。

清理钩子在撤销进程里同步运行，位置在 `Task::cancel` 之前。它不能阻塞，必须幂等，收到的参数是帧的
payload 和 `Meta`。钩子抛异常时，异常记为该目标的 `Failure`，目标按 `failed` 结算。受 `shield`
保护的区段可能还在使用资源，此时钩子就会运行；钩子管理的状态应和受保护区段的状态分开。

### 批量撤销

`revoke_topic` 和 `revoke_all` 先取调用时的活动帧快照，再返回本次调用新推入撤销状态的帧数。
模式会先经过订阅模式校验；模式畸形时，在触碰任何帧之前抛 `TopicPatternError`。批量撤销只影响调用
时在途的帧。之后的发布、retained 值、topic 序号和 topic 生命周期都不受影响。这两个函数都不等待
被取消的投递展开。

### 批量等待

`wait_topic` 和 `wait_all` 只等待调用时的活动帧快照；取快照之后才发布的帧不在其中。`wait_topic`
返回快照大小，没有匹配时为 0。带时限的形式在快照完成时返回 `true`，截止先到则返回 `false`。被
撤销的帧仍会完成，也会满足等待。失败不会汇总：需要错误时，保留句柄并读取 `failures()`。在投递
回调里调用 `wait_all` 一定致命，因为快照总包含正在投递的帧；`wait_topic` 只在模式覆盖当前具体
topic 时致命。在回调里等待无关 topic 合法。

### 静默

`quiesce_topic` 和 `quiesce_all` 不是快照等待。每轮重新取快照并等待它；调用方停在阻塞点期间新
发布的帧会被下一轮看到。某一轮看到匹配集合为空就返回，从检查到返回之间没有阻塞点。无时限形式
返回 `void`，在持续发布的系统里可能永远等待。带时限形式在截止时仍有匹配帧活动就返回 `false`；
如果最后一帧恰好在截止时完成，空集复查会让调用返回静默。静默不取消，也不撤销任何帧。自等待规则
与批量等待相同：在投递回调里调用 `quiesce_all`，或者 `quiesce_topic` 覆盖当前帧，都会在第一个
阻塞点之前判定致命；无关模式合法。

### 失败组合

`publish_now` 的同步段会记录每个失败的目标，继续尝试剩余目标，并先把 defer 分支交给后台链，
然后才向发布方重抛第一条异常。调用方拿不到返回句柄，但被 defer 的目标仍会完成。
`publish_serial`、`publish_ordered` 和 `publish_unordered` 不会把订阅者失败抛给调用方；失败记录在
`failures()`，并计入 `failed`。`result()` 只重抛第一条记录，其余记录仍能在 `failures()` 和计数器里
看到。SV 侧的取消等待（`SHUTTLE_WAIT_CANCELLED`）属于撤销观察，不是 `Failure`。

## 帧元数据 {#metadata}

**头文件：** `<shuttle/meta.hpp>`

每一帧的投递都带一份 `Meta`，用来描述这一帧。它是可拷贝的小值类型，两个字符串视图指向
broker 自有存储。

```cpp
struct Meta {
  std::string_view topic_name;  // the concrete topic published to, never a pattern
  std::string_view type_tag;    // message type tag (SHUTTLE_REFLECT name / typeid name)
  std::uint64_t topic_seq = 0;  // per-topic sequence number, starts at 1
  std::uint32_t corr_id = 0;    // publisher-assigned correlation id, 0 = uncorrelated
  weave::time_point stamp{};    // weave::now() at publish
};
```

| 字段 | 含义 |
|---|---|
| `topic_name` | 发布时使用的具体 topic 名称；通配符订阅看到的也是真实名称，不是订阅模式。 |
| `type_tag` | 该帧发布方的类型标签，等于 topic 绑定的类型标签。 |
| `topic_seq` | 每个 topic 从 1 开始，每发布一帧加 1。所有发布方和两种语言共用一个序号；`(topic_name, topic_seq)` 标识一帧。 |
| `corr_id` | 普通 `publish_*` 为 `0`；`Requester`/`shuttle_requester` 分配它，C++ 的 `serve` 和 SV 的 `shuttle_publisher::reply` 回显它。它位于帧头，不在 payload 里。 |
| `stamp` | 发布时的 `weave::now()`。跨语言时以飞秒计表示同一时刻；`shuttle_meta::stamp` 就是这个 `longint` 值。 |

两个视图指向 broker 的 topic 表和类型绑定，它们在进程生命周期内保持稳定。`Meta` 不拥有
这两段字符串；回调若需要长期保存，必须自行拷贝。`include/shuttle/meta.hpp` 属于 ABI 的一部分；
升级 `libshuttle.so` 后仍要用新头文件重新编译用户翻译单元。读取字段不进入阻塞点，也不会抛
异常。

## 订阅 {#subscription}

**头文件：** `<shuttle/subscription.hpp>`

`Subscription` 是一次回调注册的句柄，由自由函数创建。一次注册对应一个订阅者，也固定一个回调
入口。

```cpp
class Subscription {
 public:
  Subscription() = default;
  ~Subscription();
  [[nodiscard]] bool valid() const;
  void unsubscribe();

  [[nodiscard]] const std::string& topic() const;
  [[nodiscard]] std::uint64_t received() const;
  [[nodiscard]] std::uint64_t dropped() const;
  [[nodiscard]] std::uint64_t revoked() const;
};

template <typename T, typename F>
Subscription subscribe(std::string topic, F&& cb);
template <typename T, typename F>
Subscription subscribe(std::string topic, NonBlocking<F> cb);
template <typename F>
Subscription subscribe_bytes(std::string topic, F&& cb);
template <typename F>
Subscription subscribe_bytes(std::string topic, NonBlocking<F> cb);
template <typename T, typename F, typename R>
Subscription subscribe_with_cleanup(std::string topic, F&& cb, R&& on_cleanup);
```

### 句柄与生命周期

`Subscription` 持有一个 `shared_ptr<Impl>`。副本共享同一次注册，最后一个析构函数负责退订。
`unsubscribe()` 幂等，并显式结束注册；退订后 `valid()` 仍为 true，计数器和 `topic()` 仍可读取。
默认构造的句柄 `valid()` 为 false。除 `valid()` 外，所有成员函数都要求句柄有效；库不会替空的
`Subscription` 兜底。

`unsubscribe()` 立即生效。已经进入快照、但回调尚未开始的帧，对这次订阅按 `retired` 结算：它计入
`dropped`，不计入 `delivered`，也不产生 `Failure`。已经在运行的回调照常结束，除非帧另外被撤销。
删除订阅不会把更早的帧从快照里移除。

### 模式与类型绑定

`subscribe*` 接受订阅模式：`*` 恰好匹配一个段，`>` 是末尾段，匹配一个或多个后续段。模式畸形时，
包括空字符串、空段、内嵌通配符、`>` 不在末尾，注册会在创建任何订阅者或类型绑定之前抛出
`TopicPatternError`。`topic()` 原样返回模式字符串。

对具体 topic 的带类型订阅还会声明该 topic 的类型绑定，行为与构造 `Publisher<T>` 相同；和已有
绑定冲突时抛 `TypeMismatchError`。通配符带类型订阅不会提前校验：类型过滤发生在取目标集合快照时，
类型不相交的帧不会以它为目标。原始字节订阅的过滤标签为空，匹配所有类型标签，也从不声明类型
绑定。

### 带类型回调与字节回调

`subscribe<T>` 要求回调签名为 `cb(const T&, const Meta&)`；调用时传入帧内的 `const T&` 和 `Meta`，
不复制 `T`。blocking 回调可以消耗时间，由后台投递任务调用；帧被撤销时，它会在 weave 内阻塞点收到
取消。`nb(cb)` 重载保存同样的签名，但在 `publish_now` 的同步段里同步调用；这个回调不得进入阻塞点。

`nb(f)` / `NonBlocking<F>` 让重载决议把回调认作 nonblocking：`NonBlocking<F>` 重载比无约束的
`F&&` 更特化，入口由实参类型携带。

```cpp
template <typename F>
struct NonBlocking { F fn; };
template <typename F>
NonBlocking<std::decay_t<F>> nb(F&& f);
```

“不阻塞”的承诺既不在编译期检查，也不在运行期检查。nonblocking 回调在 `publish_now` 内遇到
阻塞点时，发布方自己的进程就会挂起，这违反了契约。

`subscribe_bytes` 接受 `cb(const std::vector<std::byte>&, const Meta&)`，传入帧的编码字节，绝不会
按 `T` 重新解释。`ByteCallback` 是原始字节回调的存储形态：
`void(const std::vector<std::byte>&, const Meta&)`。

```cpp
using ByteCallback = std::function<void(const std::vector<std::byte>&, const Meta&)>;
```

把带类型帧投递给字节订阅者时，发布类型必须有编解码器。没有编解码器的类型仍可
直接投递给带类型的 C++ 订阅者，但投递给字节订阅者或 SV 订阅者会抛 `PublishError`，错误文本为
`frame ... was not materialized as a C++ object`。在 `publish_now` 中，这个异常会到达发布方；
在后台发布中，它记录为对应目标的 `Failure`，并计入 `failed`。

### 清理钩子

`subscribe_with_cleanup<T>` 注册 blocking 入口并附带钩子 `on_cleanup(const T&, const Meta&)`。
钩子属于这次注册本身；帧以该订阅者为目标、且目标仍活跃时被撤销，钩子运行一次。它在撤销进程里
运行，位置早于回调任务在下一个 weave 内阻塞点被取消的时刻，收到的 payload 和元数据与回调一致。
钩子不能阻塞，必须幂等，并释放回调获取的资源。只有 blocking 入口支持钩子，没有 nonblocking
变体。钩子先于取消运行，可能和仍受 `shield` 保护的回调区段并发；这些资源应分开管理，或者把释放
当作提示。钩子抛异常时，异常记为该目标的 `Failure`，目标按 `failed` 结算。

### 存储

回调以类似 `std::function` 的方式做类型擦除，调用时必须符合声明的签名。捕获对象被复制或移动进
注册，存活到订阅销毁或退订。

### 计数器

`received()` 是这个订阅者以 `delivered` 结束的帧数；`dropped()` 是这个订阅者的
`retired + skipped + failed + revoked`；`received() + dropped()` 统计名字 ∩ 类型目标集合包含该
订阅者的每一帧。`revoked()` 是 `dropped()` 里的 `revoked` 分量。读取计数器快照是只读操作，不影响
投递。

## 发布者 {#publisher}

**头文件：** `<shuttle/publisher.hpp>`

`Publisher<T>` 把具体 topic 绑定到消息类型 `T`，并发布该类型的帧。它除了 topic 名称之外不持有
broker 状态；类型绑定和计数器都放在 broker 里。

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

### 构造、值与生命周期

构造通过 broker 的类型声明校验具体 topic 名称：名称非空、不含通配符、没有空段；然后把 topic
绑定到 `type_tag_of<T>()`。名称畸形抛 `TopicPatternError`；topic 已经绑定到其他标签时抛
`TypeMismatchError`。`Publisher` 的每个副本都指向同一个 topic；对同一个 topic 再构造一个
`Publisher<T>` 也合法，因为它复用已有绑定。`Publisher` 是值类型，副本之间只共享 topic 名称；
同一 topic 的所有发布者共享序号和串行链。

`publish_*` 按值接收 `T msg`，再把一份 `const T` 副本存进帧。右值（如
`publish_serial(Tx{...})`）先移动到参数，再移动到帧里；左值被复制。订阅者收到帧内的 `const T&`，
不拥有副本；回调结束后仍需使用时，订阅者要自己复制。

发布后可以立刻销毁发布者对象。帧保存自己的 `const T` payload，其余帧状态由 broker 持有。销毁
发布者不会移除 topic 绑定、retained 帧或序号。

### publish_now

`publish_now(msg, policy)` 在调用方栈上执行同步段。只有 nonblocking 入口的目标会在同步段被调用，
顺序为注册顺序。blocking 入口的目标在循环前被分离出来，按 `policy` 处理：

```cpp
enum class NowPolicy { reject = 0, skip = 1, defer = 2 };
```

- `reject`：在发布前抛出 `CapabilityError`；类型绑定、topic 序号和 retained 状态都不改动。
- `skip`：把这类目标从本次目标集合里拿掉；它们不计入 `subscriber_count()`，只计入 `skipped()` 和
  `dropped()` 的 `skipped` 分量。帧仍会投递给其余目标。
- `defer`（默认）：把这类目标交给该 topic 的后台串行链（与 `publish_serial` 共用）；返回的
  `Publication` 覆盖它们的完成，同一 topic 的后台顺序仍然是发布调用顺序。

策略只看入口；同一 topic 上是否还有 nonblocking 订阅者不影响判断。调用返回时，nonblocking 部分
已经完成。同步目标失败时，broker 记录每次失败，继续尝试剩余目标，
并把 defer 分支交给后台链；之后才向发布方重抛第一条异常，此时不返回句柄。

### 后台方式与顺序

`publish_serial(msg, trig)` 把后台帧排进该 topic 唯一的串行链，并立即返回句柄。每个 topic 上的
回调一次只运行一个，顺序为加入串行链的顺序；立即触发器下就是发布顺序。blocking 和 nonblocking
入口都支持；blocking 回调在投递任务里运行，可以挂起。触发器推迟帧加入串行链的时刻；等待期间，
帧不占用串行链。

`publish_ordered(msg, trig)` 为每个目标订阅者启动一个后台投递任务，并立即返回。不同目标的回调
可以彼此并发；同一个 `(topic, subscriber)` 上的顺序是串行链顺序，立即触发器下就是发布顺序。
blocking 订阅者任务可以独立于其他订阅者挂起。

`publish_unordered(msg, trig)` 为每个目标启动一个独立后台投递任务，并立即返回。它不加入任何
串行链，也不记录自等待依赖：同一订阅者的投递单元可以重叠、以任意顺序结束；`unordered` 单元也
可以越过 `serial` / `ordered` 帧，或者被它们越过。触发器只推迟这些单元自己的启动时刻。

`set_retained(true)` 打开该 topic 的锁存。打开后，每一帧发布时都保存为该 topic 的最新帧；新的
匹配订阅者在注册时收到这一帧。C++ 和 nonblocking 入口在注册调用内完成重放；SV blocking 入口由
后台仿真进程异步重放。`set_retained(false)` 关闭锁存并丢弃缓存帧。重放遵守普通名字 ∩ 类型过滤；
topic 序号和 `revoke_*` 不影响 retained 状态。`retained()` 报告锁存是否打开；未知 topic 返回
false。

### 失败与自发布

后台投递失败包括回调异常、解码失败和触发器失败，它们不会作为 `publish_serial`、
`publish_ordered` 或 `publish_unordered` 的异常抛出；失败记录在返回的 `Publication` 的 `Failures`
里，并计入 `failed`。`publish_now` 在完成所有目标后，向调用方重抛第一条同步异常，见上文。

在 `serial` 或 `ordered` 下，回调向自己的 topic 发布并等待新帧，按构造方式必然死锁。可以改用
另一个 topic 或 mailbox，也可以让等待点的自等待诊断结束运行。在 `unordered` 下，内层单元不加入
串行链，回调等待期间它就可能完成，所以自等待诊断不会触发。

## 内省 {#introspection}

**头文件：** `<shuttle/broker.hpp>`

只读 broker 查询。它们从不挂起，从不修改状态，也不校验 topic 名称：畸形或未知名称只会得到空
结果。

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

`topics()` 列出至少发布过一帧的 topic；只由发布者声明、或只被订阅过但从未发布过的 topic 不在
其中。条目按 topic 名称排序。每个条目是调用时该 topic 计数器的快照；之后的发布不会更新已有
副本。

`topic_info(name)` 返回单个 topic 的同种快照；topic 从未发布过时返回 `std::nullopt`。
`topic_name` 是具体 topic；`type_tag` 在类型绑定形成前为空，例如只有通配符订阅者而没有发布时。
`retained` 反映锁存状态。

`published` 统计该 topic 上发布的帧数；`delivered`、`failed`、`retired`、`skipped` 和
`revoked` 统计目标结局，所以多目标帧会按目标各加一次。计数器满足
`dropped = retired + skipped + failed + revoked`。`deferred` 是累计交给后台串行链的目标投递数，
由 `publish_now` 在 `defer` 下产生；它是路由计数，不是终态，同一次投递稍后还会计入某个终态。
`subscriber_count` 是模式匹配该 topic 名称的订阅数，不按类型过滤；需要带类型的目标数时，读取
帧上的 `Publication::subscriber_count()`。

这些查询直接读取 broker 状态，在回调里和任何仿真进程中都可以安全调用。它们不影响追踪，也不
修改计数器。

## 失败

| 操作 | 条件 | 结果 |
|---|---|---|
| `wait()`、`wait(d)`、`result()` | 句柄无效 | `std::logic_error` |
| `wait()`、`wait(d)`、`result()`、批量等待、静默 | 等待任务停在阻塞点期间被取消 | `weave::CancelledError` |
| `wait(d)`、`wait_topic(..., d)`、`wait_all(d)` | 截止时间先到 | `false` |
| `quiesce_topic(..., d)`、`quiesce_all(d)` | 截止时仍有匹配帧活跃 | `false` |
| `result()` | 存在第一条订阅者失败记录 | 重抛原异常 |
| `wait`、`result`、批量等待、静默 | 调用只能由调用者自己完成 | 第一个阻塞点之前 `weave::fatal` |
| `revoke_topic`、`wait_topic`、`quiesce_topic` | 模式畸形 | 触碰帧之前抛 `TopicPatternError` |
| `revoke()` | 帧处于终态或已经在撤销 | 返回 `false`，不算错误 |
| `subscribe*` | 模式畸形：空、空段、内嵌通配符、`>` 不在末尾 | 创建状态前抛 `TopicPatternError` |
| 具体 topic 上的 `subscribe<T>`、`subscribe_with_cleanup<T>` | topic 已经绑定到其他类型标签 | `TypeMismatchError` |
| `subscribe<T>(topic, cb)` / `nb(cb)` | 回调签名不匹配 | 编译期 `static_assert` |
| `subscribe_bytes` | 回调签名不匹配 | 编译期 `static_assert` |
| 投递时的回调 | 回调抛异常、帧无法解码或物化、字节订阅者遇到不可编码类型 | 记录 `Failure` 并计入 `failed`；`publish_now` 向发布方重抛第一条异常 |
| 撤销时的清理钩子 | 钩子抛异常 | 记录 `Failure`，目标按 `failed` 结算 |
| `unsubscribe()` | 目标正在运行或已经进入投递 | 该目标按 `retired` 结算，不产生 `Failure` |
| `Publisher<T>(topic)` | topic 名称为空、畸形或含通配符 | `TopicPatternError` |
| `Publisher<T>(topic)` | topic 已经绑定到其他类型标签 | `TypeMismatchError` |
| `publish_now` | 存在 blocking 目标且策略为 `NowPolicy::reject` | 发布前抛 `CapabilityError` |
| `publish_now` | 同步回调抛异常；嵌套 `publish_now` 超过 `kMaxNowDepth`（8） | 深度超限抛 `PublishError`；否则完成所有目标和 defer 交接后重抛第一条订阅者异常 |
| `publish_now` / 后台发布 | 字节订阅者或 SV 订阅者无法编码 payload | `now` 直接抛 `PublishError`；后台发布记录为 `Failure` |
| `set_retained` | topic 名称畸形或含通配符 | `TopicPatternError` |

## 示例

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

shuttle::Publisher<UartTx> pub("uart0.tx");
auto h0 = pub.publish_now(msg);                    // NowPolicy::defer default
auto h1 = pub.publish_now(msg, shuttle::NowPolicy::skip);
auto h2 = pub.publish_serial(msg);                 // immediate trigger
auto h3 = pub.publish_serial(msg, shuttle::after(ev));
auto h4 = pub.publish_ordered(msg, shuttle::after(10_us));
auto h5 = pub.publish_unordered(msg, shuttle::after(10_us));

pub.set_retained(true);
if (pub.retained()) { /* latch enabled */ }

if (!h0.wait(1_ms)) { /* deadline */ }
if (!h0.failures().empty()) {
  for (const auto& f : h0.failures()) { /* f.subscriber, f.error */ }
}
if (h0.revoke()) { /* this call newly accepted revocation */ }

// Snapshot waits and quiescence
std::size_t n = shuttle::wait_topic("uart0.*"); // frames active at the call
if (!shuttle::wait_all(1_ms)) { /* still busy */ }
shuttle::quiesce_topic("uart0.*");

for (const auto& info : shuttle::broker::topics()) {
  if (info.retained) { /* ... */ }
}
if (auto info = shuttle::broker::topic_info("uart0.tx"); info.has_value()) {
  // counters and topic metadata
}
```
