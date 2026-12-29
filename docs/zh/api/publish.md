# 发布与订阅

发布接口包含三个句柄和一个只读查询命名空间：发布者负责创建帧，发布句柄跟踪一帧直到完成，订阅句柄代表一次注册，C++ 的 `shuttle::broker` 提供每个 topic 的快照。两种语言的规则相同，只有声明形式不同。一次注册对应一个订阅者和一个入口，入口由注册调用决定：`subscribe(fn)` 与 `subscribe(nb(fn))`，`shuttle_subscriber #(T)::sub` 与 `sub_nb`（原始字节用 `shuttle_subscribe_bytes` 与 `shuttle_subscribe_bytes_nb`），`serve` 与 `nb(handler)`。不要根据类实现了哪些接口或回调体里写了什么来判断入口。

## 速览

| 概念 | C++ | SystemVerilog |
|---|---|---|
| 单帧完成句柄 | `Publication` | `shuttle_publication` |
| 注册句柄 | `Subscription` | `shuttle_subscription` |
| 带类型的发布者 | `Publisher<T, C>` | `shuttle_publisher #(T, C)` |
| 帧元数据 | `Meta` | `shuttle_meta` |
| 订阅（blocking / nonblocking / 清理钩子） | `subscribe`、`subscribe_bytes`（各含 blocking / nonblocking / 清理钩子重载） | `shuttle_subscriber #(T)::sub` / `sub_nb` / `sub_with_cleanup`；原始字节 `shuttle_subscribe_bytes` / `_nb` / `_with_cleanup` |
| 撤销与等待 | `revoke_topic`、`revoke_all`、`wait_topic`、`wait_all`、`quiesce_topic`、`quiesce_all` | `shuttle_revoke_*`、`shuttle_wait_*`、`shuttle_quiesce_*` |
| 内省 | `shuttle::broker::topics`、`topic_info` | — |

## 订阅

### 注册、句柄与生命周期

::: code-group

```cpp [C++]
class Subscription {
 public:
  Subscription() = default;
  ~Subscription();
  [[nodiscard]] bool valid() const;
  void unsubscribe();

  [[nodiscard]] std::uint64_t received() const;
  [[nodiscard]] std::uint64_t dropped() const;
  [[nodiscard]] std::uint64_t revoked() const;
};

template <typename T, typename C = Codec<T>, typename F>
Subscription subscribe(std::string pattern, F&& cb);
template <typename T, typename C = Codec<T>, typename F>
Subscription subscribe(std::string pattern, NonBlocking<F> cb);
template <typename T, typename C = Codec<T>, typename F, typename R>
Subscription subscribe(std::string pattern, F&& cb, R&& on_cleanup);
template <typename T, typename C = Codec<T>, typename F, typename R>
Subscription subscribe(std::string pattern, NonBlocking<F> cb, R&& on_cleanup) = delete;
template <typename F>
Subscription subscribe_bytes(std::string pattern, F&& cb);
template <typename F>
Subscription subscribe_bytes(std::string pattern, NonBlocking<F> cb);
template <typename F, typename R>
Subscription subscribe_bytes(std::string pattern, F&& cb, R&& on_cleanup);
template <typename F, typename R>
Subscription subscribe_bytes(std::string pattern, NonBlocking<F> cb, R&& on_cleanup) = delete;
```

```systemverilog [SystemVerilog]
class shuttle_subscription;
  function void unsubscribe();
  function longint received();
  function longint dropped();
  function longint revoked();
endclass

class shuttle_subscriber #(type T = int);
  static function shuttle_subscription sub(string pattern, shuttle_sink cb);
  static function shuttle_subscription sub_nb(string pattern, shuttle_sink_nb cb);
  static function shuttle_subscription sub_with_cleanup(string pattern, shuttle_sink_with_cleanup cb);
endclass

function automatic shuttle_subscription shuttle_subscribe_bytes(
    string pattern, shuttle_sink cb);
function automatic shuttle_subscription shuttle_subscribe_bytes_nb(
    string pattern, shuttle_sink_nb cb);
function automatic shuttle_subscription shuttle_subscribe_bytes_with_cleanup(
    string pattern, shuttle_sink_with_cleanup cb);
```

:::

`Subscription` 持有一个 `shared_ptr<detail::Subscriber>`。各个副本共享同一次注册；最后一个副本析构时自动退订。`unsubscribe()` 显式结束注册，重复调用结果相同。退订后 `valid()` 仍为 true，计数器也仍可读取；默认构造的句柄 `valid()` 为 false。除 `valid()` 外，所有成员函数都要求句柄有效，库不检查句柄是否为空。

SV 句柄被垃圾回收时不会自动退订，必须显式调用 `unsubscribe()`。如果订阅由上层对象持有，该对象的 `close()` 可以代你退订；例如 `shuttle_mailbox::close()` 会退订内部的订阅。`shuttle_subscription` 没有 `valid()` 方法，只能用 `null` 判断句柄是否有效。三个计数器都从该句柄查询。退订后 broker 仍保留外部订阅者的状态，因此计数器依然可读，与 C++ 侧一致。

两种语言里的 `unsubscribe()` 都立即生效。如果帧已经进入快照、回调还没开始，那么这个订阅者按 `retired` 结算：它计入 `dropped`，不计入 `delivered`，也不产生 `Failure`。已经在运行的回调照常结束，除非帧另外被撤销。删除订阅不会把更早的帧从快照里移除。

pattern 的语法、通配匹配和类型绑定规则见[Topic 和类型标签](../concepts.md#topic-and-type-tag)。pattern 畸形时，注册在创建任何订阅者或类型绑定之前就会被拒绝。两种语言的带类型订阅都按值类型参数化：`subscribe<T, C>` 和 `shuttle_subscriber #(T)::sub` / `sub_nb` / `sub_with_cleanup` 都从 `T` 解析类型标签。原始字节入口 `subscribe_bytes` 和 `shuttle_subscribe_bytes*` 不做类型过滤。用户侧入口不接受空类型标签；DPI 边界会拒绝空标签。

### 回调与 payload

::: code-group

```cpp [C++]
// Typed callback: void cb(const T& msg, const Meta& meta);

template <typename F>
struct NonBlocking { F fn; };
template <typename F>
NonBlocking<std::decay_t<F>> nb(F&& f);

using ByteCallback = std::function<void(const std::vector<std::byte>&, const Meta&)>;
```

```systemverilog [SystemVerilog]
interface class shuttle_sink;
  pure virtual task shuttle_invoke(const ref byte payload[], input shuttle_meta meta);
endclass

interface class shuttle_sink_nb;
  pure virtual function void shuttle_invoke_nb(const ref byte payload[], input shuttle_meta meta);
endclass

interface class shuttle_sink_with_cleanup extends shuttle_sink;
  // 返回 0 表示成功，非 0 都是清理失败。
  pure virtual function int shuttle_cleanup(const ref byte payload[], input shuttle_meta meta);
endclass
```

:::

`subscribe<T, C>` 要求回调签名为 `cb(const T&, const Meta&)`，调用时传入帧内的 `const T&` 和 `const Meta&`。`C` 默认是 `Codec<T>`，只决定从字节流还原 `T` 时使用哪个编解码器。类型有可用编解码器时，SV 或原始字节发布的帧会自动按它解码；没有可用编解码器的类型仍能接收 C++ 带类型帧。要换一种编码方式，就把另一个编解码器写进 `C`。blocking 回调可以消耗仿真时间，由后台投递任务调用；帧被撤销时，它会在 weave 内阻塞点收到取消。nonblocking 回调不能消耗仿真时间，也不能进入阻塞点。它既可以由后台投递任务调用，也可以在发布方自己的调用栈上运行，但只限 `publish_now` 的同步段。`nb(cb)` 保留同样的回调签名，把注册入口定为 nonblocking；`nb(f)` / `NonBlocking<F>` 让重载决议选中该入口，因为 `NonBlocking<F>` 重载比无约束的 `F&&` 更特化。“不阻塞”的承诺既不在编译期检查，也不在运行期检查。nonblocking 回调在 `publish_now` 内进入阻塞点时，发布方自己的进程就会挂起，这违反了契约。

`subscribe_bytes` 接受 `cb(const std::vector<std::byte>&, const Meta&)`，传入帧的编码字节，不会按 `T` 重新解释这些字节。`ByteCallback` 是原始字节回调的存储形态。这个入口不做类型过滤，任意类型标签的帧都会到达；接收多种类型时，按 `meta.type_tag` 选择解码分支。字节订阅者看到的是帧的编码视图；要把带类型帧投递给字节订阅者或 SV 订阅者，发布类型必须有编解码器。类型没有编解码器时，带类型的 C++ 订阅者仍能直接收到；匹配到的字节订阅者或 SV 订阅者则会遇到 `PublishError`，文本为 `shuttle: type of topic ... is not encodable; cannot deliver to SV/byte subscribers`。该目标记为 `Failure` 并计入 `failed`，回调不执行。因此通配字节订阅要求匹配范围内每个带类型发布者的类型都有编解码器。

`publish_now` 的同步段只调用 nonblocking 入口。如果 nonblocking 字节订阅者在这里遇到不可编码的类型，先记录失败，同步段结束时再把异常重抛给发布方。blocking 目标不在同步段里：默认策略 `NowPolicy::defer` 把它们交给后台链，`publish_now` 本身不会因此抛出异常，失败会通过 `Publication::result()` 到达调用方。`publish_serial` / `publish_ordered` / `publish_unordered` 同样把失败记录在 `Publication` 上。`NowPolicy::skip` 先跳过 blocking 目标，不会尝试编码。

反方向也有对应的错误：带类型订阅者收到 `raw_ops` 帧时抛出 `PublishError`，文本为 `shuttle: frame of topic ... was not materialized as a C++ object (type unbound)`。

SV 不支持闭包，也不支持函数重载。订阅者因此写不出形参类型随消息类型变化的回调闭包，同一个 `shuttle_sink` 类也不能按 payload 类型重载 `shuttle_invoke`。回调只能实现固定签名的接口方法，payload 形参一律是去类型化的字节流：blocking 回调实现 `task shuttle_invoke(payload, meta)`，可以消耗仿真时间，由后台链调用；nonblocking 回调实现 `function void shuttle_invoke_nb(payload, meta)`，不能消耗时间，`publish_now` 同步段也会直接调用它。要在一个入口后面放两种行为，就建两个对象；同一个对象既要 blocking 又要 nonblocking，就实现两个接口并注册两次，得到两个句柄、两个入口。broker 交给 SV sink 的始终是原始 `payload` 字节和 `meta`，不会解码成对象。带类型订阅 `shuttle_subscriber #(T)` 只用 `T` 决定过滤条件，回调仍须自己解包。原始字节入口 `shuttle_subscribe_bytes*` 不做类型过滤，任意类型标签的帧都会到达；接收多种类型时，按 `meta.type_tag` 选择解码分支（见[类型标签](typetag.md)）。解包可以用 `shuttle_packer #(T)::unpack(payload)`；显式指定编解码器时写成 `shuttle_packer #(T, C)::unpack(payload)`。也可以直接处理字节。在分发函数内部，`shuttle_frame_bytes_(output byte b[])` 把当前帧的 payload 取成动态字节数组。它只在分发函数体执行期间有效，依据是同一时刻只有一个活动进程的约定，不能从其他 SV 进程里调用。

### 清理钩子 {#cleanup-hook}

`subscribe<T, C>(pattern, cb, on_cleanup)`、`subscribe_bytes(pattern, cb, on_cleanup)`、`shuttle_subscriber #(T)::sub_with_cleanup` 和 `shuttle_subscribe_bytes_with_cleanup` 注册 blocking 入口，并附带清理钩子。同时传入 `nb(cb)` 和 `on_cleanup` 时，会匹配到 `= delete` 的重载，调用被拒绝。钩子属于这次注册本身；**如果一帧以该订阅者为目标，并且该目标在撤销时仍然活跃，钩子就运行一次。**钩子在执行撤销的进程里同步运行；之后回调任务才会在下一个 weave 内阻塞点被取消。钩子收到的 payload 和元数据与回调一致：带类型钩子与回调一样收到 `(const T&, const Meta&)`；字节钩子收到 `(const std::vector<std::byte>&, const Meta&)`，字节串与回调看到的一致，带类型帧先编码，原始帧原样传入；SV 钩子收到原始 payload 字节和元数据，只在本次调用期间有效。钩子不能阻塞，必须幂等，并释放回调获取的资源。钩子只支持 blocking 入口，没有 nonblocking 变体。SV 钩子返回 `int`：0 表示成功，非 0 都是清理失败，为以后分配错误码预留空间。

钩子先于取消运行，所以执行时回调可能还在运行，也可能还持有自己的资源。取消只有在回调走到 weave 内阻塞点时才打断它；`weave::shield` 区段和 weave 外阻塞区段都不会因取消而中断，而是运行到结束。钩子管理的状态要和回调仍在使用的状态分开。钩子抛出异常（C++），或者 SV 钩子返回非 0，都记为该目标的 `Failure`，目标按 `failed` 结算。撤销不取决于目标有没有钩子：没有钩子的目标同样会被撤销，只是没有清理要运行；钩子只决定清理在哪里运行。nonblocking 目标没有 weave 内阻塞点，正在运行的回调不会被取消打断：启动前已被撤销的目标不会运行，活动期间被撤销的目标仍然结算为 `revoked`。

### 回调生命周期与捕获对象

注册持有回调及其捕获对象。C++ 对回调做类型擦除，保存为类似 `std::function` 的对象，该对象必须能按声明的签名调用。捕获对象随注册一起复制或移动，存活到订阅销毁或退订。

### 计数器

C++ 的 `Subscription` 和 SV 的 `shuttle_subscription` 都提供三个只读计数器：

- `received()`：该订阅者按 `delivered` 结算的帧数。
- `dropped()`：未按 `delivered` 结算的帧数，等于 `retired + skipped + failed + revoked`。
- `revoked()`：`dropped()` 中的 `revoked` 分量。

凡是目标集合包含该订阅者的帧，都计入 `received() + dropped()`；目标集合按名字和类型取交集。退订后计数器仍可读取，读取快照不影响投递。五种终态的定义见[概念页的 Publication 小节](../concepts.md#publication-every-frame-is-accounted)。

## 帧元数据 {#frame-metadata}

::: code-group

```cpp [C++]
struct Meta {
  std::string_view topic_name;  // the concrete topic published to, never a pattern
  std::string_view type_tag;    // message type tag (SHUTTLE_REFLECT name / typeid name)
  std::uint64_t topic_seq = 0;  // per-topic sequence number, starts at 1
  std::uint32_t corr_id = 0;    // publisher-assigned correlation id, 0 = uncorrelated
  weave::time_point stamp{};    // weave::now() at publish
};
```

```systemverilog [SystemVerilog]
class shuttle_meta;
  string       topic_name;
  string       type_tag;
  longint      topic_seq;
  longint      stamp;      // simulation time at publish, femtoseconds
  int unsigned corr_id;    // publisher-assigned correlation id, 0 = uncorrelated

  function new(string topic_name, string type_tag, longint topic_seq, longint stamp,
               int unsigned corr_id = 0);
endclass
```

:::

| 字段 | 含义 |
|---|---|
| `topic_name` | 发布时使用的具体 topic 名称；通配符订阅看到的也是真实名称，而不是 pattern。 |
| `type_tag` | 发布方为帧声明的类型标签，等于 topic 绑定的类型标签。 |
| `topic_seq` | 每个 topic 的序列号从 1 开始，每发布一帧加 1。所有发布方和两种语言共用同一个序列号；`(topic_name, topic_seq)` 标识一帧。 |
| `corr_id` | 普通 `publish_*` 为 `0`；`Requester`/`shuttle_requester` 分配它，C++ 的 `serve` 和 SV 的 `shuttle_publisher::reply` 回显它。 |
| `stamp` | 发布时的 `weave::now()`。帧里用飞秒表示同一时刻；`shuttle_meta::stamp` 就是这个 `longint` 值。 |

C++ 的 `Meta` 是可拷贝的小值类型。它的两个字符串视图指向 broker 的 topic 表和类型绑定存储，这两处存储在进程生命周期内保持稳定。`Meta` 不拥有这两段字符串；调用方需要独立持有字符串时，要自己拷贝。SV 订阅每次投递都会收到一份 `shuttle_meta` 对象副本。

## 发布

### 发布者与构造

::: code-group

```cpp [C++]
template <typename T, typename C = Codec<T>>
class Publisher {
 public:
  explicit Publisher(std::string topic);

  Publication publish_now(T msg, NowPolicy policy = NowPolicy::defer) const;
  Publication publish_serial(T msg, Trigger trig = {}) const;
  Publication publish_ordered(T msg, Trigger trig = {}) const;
  Publication publish_unordered(T msg, Trigger trig = {}) const;

  [[nodiscard]] const std::string& topic() const noexcept;
};
```

```systemverilog [SystemVerilog]
class shuttle_publisher #(type T = byte, type C = T);
  function new(string topic);

  function bit valid();
  function string last_error();

  function shuttle_publication publish_now(T msg, int policy = SHUTTLE_NOW_DEFER);
  function shuttle_publication publish_serial(T msg, shuttle_trigger trig = null);
  function shuttle_publication publish_ordered(T msg, shuttle_trigger trig = null);
  function shuttle_publication publish_unordered(T msg, shuttle_trigger trig = null);
  function shuttle_publication reply(T msg, shuttle_meta request);
endclass
```

:::

`Publisher<T, C>` 和 `shuttle_publisher #(T, C)` 把具体 topic 绑定到值类型 `T` 和编解码器类型 `C`，用来发布该类型的帧。C++ 的 `C` 默认是 `Codec<T>`。内置、反射或自定义的编解码器都能直接生效；类型有可用编解码器时，不用写第二个参数，帧就能发给 SV 或字节订阅者。没有可用编解码器的类型仍可在 C++ 内完成带类型投递。要换一种编码方式，就把另一个编解码器写进 `C`，例如 `Publisher<std::int32_t, Little32>`。SV 的 `C` 默认是 `T`：反射类自带编解码器，原生标量则显式写 `shuttle_publisher #(int, shuttle_codec_i32)`。类型标签属于值类型 `T`：C++ 用 `TypeTag<T>` 解析，SV 用 `shuttle_type_tag #(T)::get()` 解析。注册表给内置标量固定名字，反射类自动登记类型标签，未登记的类型按 `$typename(T)` 解析（见[类型标签](typetag.md)）。解析出的类型标签不会为空。发布者除了 topic 名称之外不持有 broker 状态；类型绑定和计数器都放在 broker 里。构造时通过 broker 校验具体 topic 名称：名称非空、不含通配符、没有空段。校验通过后，topic 绑定到类型标签。topic 已经绑定到其他类型标签时构造失败。SV 侧构造失败会留下无效句柄：`valid()` 返回假，`last_error()` 给出原因，发布方法返回 `null`。每个副本都指向同一个 topic。对同一个 topic 再构造一个发布者也合法：它复用已有绑定，同一 topic 的所有发布者共享序列号和串行链。

`publish_*` 按值接收 `T msg`，再在帧里保存一份 `const T`。右值先移入参数，再移入帧；左值则被复制。订阅者收到的是帧内的 `const T&`；如果回调结束后还要使用，订阅者要自己复制。发布后可以立刻销毁发布者对象。帧保存自己的 `const T` payload，其余帧状态由 broker 持有。销毁发布者不会移除 topic 绑定或序列号。

SV 侧由 `C` 提供两个静态函数：`encode(ref byte q[$], input T o)` 和 `decode(const ref byte b[], ref int pos, ref T o)`。[反射宏](reflection.md)把这两个函数生成在消息类上；原生类型则由内置标量编解码器提供。默认 `C = T` 时，反射类用自己的编解码器；写成 `shuttle_publisher #(int, shuttle_codec_i32)` 时，编解码器取自第二个参数。框架调用 `C::encode` 打包，因此句柄类为 `null` 时不会解引用 `this`。每次发布都会发送解析出的类型标签；空类型标签和 `"*"` 在 DPI 边界被拒绝，通配符只属于订阅。

### 发布方式与顺序

`publish_now(msg, policy)` 在调用方栈上执行同步段。同步段只调用目标中的 nonblocking 入口，顺序与注册顺序一致。blocking 入口的目标在循环开始前单独分开，按 `policy` 处理。策略只看入口类型，同一 topic 上是否还有 nonblocking 订阅者不影响判断。调用返回时，nonblocking 部分已经完成。

::: code-group

```cpp [C++]
enum class NowPolicy { reject = 0, skip = 1, defer = 2 };
```

```systemverilog [SystemVerilog]
localparam int SHUTTLE_NOW_REJECT = 0;  // fail: frame not published, error in last_error
localparam int SHUTTLE_NOW_SKIP   = 1;  // skip blocking targets; counted in skipped()
localparam int SHUTTLE_NOW_DEFER  = 2;  // default: hand to the topic's background serial chain
```

:::

- `reject` / `SHUTTLE_NOW_REJECT`：发布前失败，类型绑定和 topic 序列号都不改动。C++ 抛 `CapabilityError`；SV 返回 `null`，只写一行 debug 日志，因为 reject 是预期内的结果。
- `skip` / `SHUTTLE_NOW_SKIP`：把 blocking 目标从本次目标集合里移除。它们不计入 `subscriber_count()`，只计入 `skipped()` 和 `dropped()` 中的 `skipped` 分量。帧仍会投递给其余目标。
- `defer` / `SHUTTLE_NOW_DEFER`（默认）：把 blocking 目标交给该 topic 的后台串行链，这条链与 `publish_serial` 共用。返回的句柄覆盖这些目标的完成，同一 topic 的后台顺序仍是发布调用顺序。SV 句柄覆盖整帧，被推迟的目标也包含在内。

`publish_now` 的同步段会记录每个失败的目标，继续尝试其余目标，并先完成 defer 分支向后台链的交接，再向 C++ 发布方重抛第一条异常。调用方拿不到返回句柄，但被 defer 的目标仍会完成。SV 没有异常：同步段不运行 blocking 目标，后台目标的失败记录在返回的 `shuttle_publication` 上，通过 `first_error()` 和 `failed` 计数器读取，发布调用本身不返回失败。

`publish_serial(msg, trig)` 把后台帧排进该 topic 唯一的串行 FIFO 链，并立即返回句柄。每帧对应一个投递单元。该单元等链上的前一个单元完成后，按注册顺序依次调用本帧各目标的回调。因此串行链上的回调不会重叠，帧按加入串行链的顺序投递；立即触发器下，这个顺序就是发布顺序。blocking 和 nonblocking 入口都支持；blocking 回调在投递单元里运行，可以挂起。触发器推迟帧加入串行链的时刻，等待期间帧不占用串行链。

`publish_ordered(msg, trig)` 为每个目标订阅者各启动一个后台投递单元，并立即返回。不同订阅者的投递单元彼此独立，可以重叠运行；同一帧发往不同订阅者的回调之间没有顺序保证。同一 `(topic, subscriber)` 的投递单元排进该订阅者自己的串行链，所以该订阅者的各个 `ordered` 帧按链上顺序投递；立即触发器下，这个顺序就是发布顺序。blocking 回调所在的投递单元可以独立于其他订阅者挂起。

`publish_unordered(msg, trig)` 为每个目标订阅者各启动一个独立的后台投递单元，并立即返回。这些单元不加入链，也不记录自等待依赖：同一订阅者来自不同帧的投递单元可以重叠，完成顺序任意；同一帧发往不同订阅者的回调也没有顺序保证。`unordered` 投递单元可以越过同一 topic 上的 `serial` / `ordered` 帧，也可能被它们越过。触发器只推迟各个单元自己的启动时刻。

四种发布方式都不会挂起。唯一的例外是 nonblocking 订阅者违反契约，在 `publish_now` 的回调里进入阻塞点，使发布方进程挂起；这是用户错误，需要用户修正。带触发器的后台帧先等 `trig`，再启动投递单元；这个等待不在发布调用里发生。SV 在 DPI 调用没有返回正的 pub id 时返回 `null` 并记一条 error 日志，具体原因就在该日志里。后台投递失败包括回调异常、解码失败和触发器失败。C++ 发布调用不会因为这些问题抛异常，而是把失败记录在返回的 `Publication::Failure` 里，并计入 `failed`。失败按目标记录：一个订阅者失败后，其他目标仍会被尝试。

### 自发布

在 `serial` 或 `ordered` 下，回调向自己的 topic 发布并等待新帧，按设计必然死锁。可以改用另一个 topic 或 mailbox，也可以让等待点的自等待诊断结束运行。在 `unordered` 下，内层单元不加入串行链，回调等待期间它就能完成，所以自等待诊断不会触发。

### 应答（SystemVerilog）

`shuttle_publisher::reply(msg, request)` 在发布者的 topic 上发布 `request` 的应答。它走 `publish_now` 加 `SHUTTLE_NOW_SKIP`，并把 `request.corr_id` 写进应答帧的 `Meta::corr_id`。它只运行 nonblocking 入口，并且是同步执行，同步段结束后返回。这是 SV 侧唯一会设置关联 id 的发布路径；`publish_now`、`publish_serial`、`publish_ordered` 和 `publish_unordered` 都把关联 id 留为 0，普通发布者不必处理它。

请求帧已经被撤销时，`reply` 会扣下应答：不发布任何帧，写一条 debug 日志，返回 `null`。发布失败时写一条 error 日志并返回 `null`。应答 topic 上的 blocking 入口也不会成为应答目标，它们计入 `skipped()`。C++ 侧用 `serve` 应答，包括带清理钩子的重载；见[请求与应答](requester.md)。

## 发布句柄

每次 `publish_now`、`publish_serial`、`publish_ordered` 和 `publish_unordered` 都返回一个句柄，里面记录该帧的目标数、各类结局计数、失败记录，并提供撤销入口。

::: code-group

```cpp [C++]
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
```

```systemverilog [SystemVerilog]
class shuttle_publication;
  function int id();
  function bit valid();
  function bit done();
  task wait_done(longint timeout_fs = 0);
  function int subscriber_count();
  function int finished();
  function int skipped();
  function int deferred();
  function int retired();
  function int revoked();
  function bit revoke();
  function bit revoke_requested();
  function string first_error();
endclass
```

:::

### 结局与不变量

五种终态、`deferred`、各计数器的含义和计数不变式见[Publication：每一帧的投递结果都可查](../concepts.md#publication-every-frame-is-accounted)。类型不相交的订阅者不是目标，不计入任何计数器。

C++ 的 `failures()` 按完成顺序返回已记录的 `Failure`，每条包含订阅者标签和异常。`wait()` 返回只说明计数器已经稳定；要判断成功，还得检查 `failures()`，或者用 `result()`。`result()` 先等待，再用 `std::rethrow_exception` 重抛第一条异常；没有异常时直接返回，重抛保留原异常类型。SV 的 `first_error()` 返回第一条订阅者失败文本；没有失败或句柄无效时返回空串。失败不会跨句柄汇总：需要错误信息时，保留句柄并读取 `first_error()` / `failures()`。

### 句柄与等待

C++ 的 `Publication` 持有一个 `shared_ptr<detail::PubState>`。各个副本共享同一帧，所以用任一副本调用 `revoke()` 都会影响其他副本。默认构造的句柄和移动后留下的句柄无效：`valid()` 为 false，查询返回 0、false 或空，`wait` / `result` 抛出 `std::logic_error("shuttle: empty Publication handle")`。SV 的 `valid()` 对 `null` 或未发布句柄返回 false，完成后仍返回 true。`id()` 返回数字帧 id，无效句柄返回 `0`；句柄无效时，`subscriber_count()` 和 `finished()` 都返回 0。

C++ 的 `wait()` 和 `wait(timeout)` 都先检查 `done()`。帧已完成时立即返回，带时限的形式返回 `true`；否则 `wait()` 阻塞到所有目标进入终态，`wait(timeout)` 最多阻塞 `timeout`，截止时仍有目标活跃就返回 `false`。帧已完成时，`timeout <= 0` 不会进入阻塞点；帧未完成时，非正截止时间立即超时。

SV 的 `wait_done(timeout_fs)` 挂起，直到完成或截止；`0` 表示一直等。它不返回状态：超时或失败时写一条 `error` 级日志，带上 `first_error()`；没有订阅者文本时走 DPI 错误通道。正常完成或取消完成只写一条 `trace` 日志。内部收到的是 `SHUTTLE_WAIT_OK`（所有目标完成，可能带失败）、`SHUTTLE_WAIT_TIMEOUT`、`SHUTTLE_WAIT_FAILED`（订阅者失败或内部错误）或 `SHUTTLE_WAIT_CANCELLED`（等待停在阻塞点期间帧被撤销）。取消不是错误，也不是失败，broker 会把该目标结算为 revoked。需要分支时，在它返回后调用 `done()`，再检查 `first_error()` 或计数器。

两种语言里的等待都是同步组合等待。进入阻塞点后，它是 weave 内阻塞点；weave 取消等待任务时抛出 `weave::CancelledError`。没有任务上下文时，等待没有所有者，不会收到取消。如果等待的完成条件依赖等待者自己的帧，这个错误在第一个阻塞点之前就会判定，并用 `weave::fatal` 结束运行。这类情况包括：帧自身的 `publish_now` 同步段、排在等待帧所在串行链后面的帧，以及正在投递的任务自己的帧。

### 撤销

`revoke()` 不阻塞，而且幂等。帧仍在进行中时，第一次调用把它转入撤销状态并返回 `true` / `1`。此后不管用哪个句柄调用，只要帧已经进入终态或已经在撤销，都返回 `false` / `0`。SV 的无效句柄直接返回 `0`，不等待。撤销一旦被接受，所有尚未进入终态的目标都按 `revoked` 结算。尚未开始的目标立即丢弃；活动中的目标无论回调随后做什么，包括正常返回、结束 weave 外阻塞，或在 `weave::shield` 区段内运行，都不改变这个结果。只有清理钩子失败（C++ 抛异常或 SV 返回非 0）时，目标才改按 `failed` 结算。撤销被接受前已经结算的目标保持原状态，例如 `delivered`。阻塞位置只决定 weave 能否打断回调代码，不改变结算结果。

运行中的目标先运行清理钩子（如果注册了钩子），再取消它的投递单元；钩子的参数和约束见[清理钩子](#cleanup-hook)。取消在 weave 内阻塞点生效。weave 外阻塞，例如 SV 的普通 `#delay` 或外部调用，无法打断；取消保持待触发状态，等回调到达下一个 weave 内阻塞点或直接返回。`weave::shield` 区段永远不会被取消：正在等待 shield 代理的回调会在等待点被打断，区段本身继续运行直到结束。`revoke_requested()` 在撤销第一次被接受时锁存为 true，完成后仍保持。SV 回调被撤销后，它产生的应答不会发布：`shuttle_publisher::reply` 直接返回 `null`。

撤销本身不是投递失败：按 `revoked` 结算的目标不产生 `Failure`；清理钩子失败是例外，见[清理钩子](#cleanup-hook)。回调任务停在 weave 内等待上时，会在该处被取消。C++ 以 `weave::CancelledError` 退出等待；SV 桥接层收到取消后，把内部状态记为 `SHUTTLE_WAIT_CANCELLED`，再把取消重挂到调用任务上。公开的 SV 等待任务只写一条 `trace` 日志就返回，回调在下一个 weave 内阻塞点被中断。调用方从 `revoked()` / `revoke_requested()` 和计数器读取结果，不读取等待状态码。

## 批量撤销、快照等待与静止等待

本节三个 `*_topic` 入口（`revoke_topic`、`wait_topic`、`quiesce_topic`）接受与订阅相同的 NATS 风格 topic pattern：`*` 匹配一段，`>` 匹配结尾的余下各段；`*_all` 形式不带 pattern。通配语法和匹配规则见[Topic 和类型标签](../concepts.md#topic-and-type-tag)。pattern 畸形时，三个入口都在触碰任何帧之前拒绝：C++ 抛出 `TopicPatternError`；SV 把原因写入错误通道，`revoke_topic` 返回 0，`wait_topic` / `quiesce_topic` 写一条 error 日志后直接返回，不进入阻塞。

::: code-group

```cpp [C++]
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

```systemverilog [SystemVerilog]
function automatic int shuttle_revoke_topic(string pattern);
function automatic int shuttle_revoke_all();

task automatic shuttle_wait_topic(string pattern, longint timeout_fs = 0);
task automatic shuttle_wait_all(longint timeout_fs = 0);

task automatic shuttle_quiesce_topic(string pattern, longint timeout_fs = 0);
task automatic shuttle_quiesce_all(longint timeout_fs = 0);
```

:::

**撤销**：`revoke_topic` 和 `revoke_all` 先取调用时的活动帧快照，再返回本次调用新推入撤销状态的帧数。批量撤销只影响调用时在途的帧，之后的发布、topic 序列号和 topic 生命周期都不受影响。这两个函数都不等待取消后的投递结束；对同一批帧再调用一次，返回 0。

**快照等待**：`wait_topic` 和 `wait_all` 各自在调用时取一份快照：`wait_topic` 取匹配 pattern 的在途帧，`wait_all` 取全部在途帧。它们只等待这份快照里的帧，取快照之后才发布的帧不在其中。C++ 的 `wait_topic` 返回快照大小，没有匹配时为 0；带时限的形式在快照完成时返回 `true`，截止先到则返回 `false`。SV 的 `shuttle_wait_topic` 和 `shuttle_wait_all` 也只等待各自调用时取下的快照；`0` 表示一直等，超时或失败时写一条 error 日志。已撤销的帧仍会完成，也会满足等待。它不汇总失败：需要错误信息时，从保留的句柄读取 `failures()` / `first_error()`。在投递回调里调用 `wait_all` 必然致命，因为快照总包含正在投递的帧；`wait_topic` 只在 pattern 覆盖当前具体 topic 时致命。在回调里等待无关 topic 则合法。

**静止等待**：`quiesce_topic` 和 `quiesce_all` 不是快照等待。每一轮先重新取一份匹配活动帧的快照；快照为空就返回。否则这一轮等快照里的帧全部完成，随后立刻开始下一轮。第一轮在调用时开始；调用方停在阻塞点期间新发布的帧不在当前快照里，下一轮会看到它们。如果从调用到第一轮等待结束都没有新的匹配帧发布，第一轮等的就是调用时的在途快照，下一轮复查看到空集，等待条件与一次快照等待相同；`*_all` 形式下，任何新帧都算匹配帧。它和快照等待的差别只在停住期间有新帧发布时出现：下一轮会看到新帧并继续等下去。返回形式不因此改变：C++ 无时限 `wait_topic` 返回快照大小，`quiesce_topic` 返回 `void`。从检查空集到返回之间没有阻塞点。无时限形式在持续发布的系统里可能永远等待；SV 的带时限形式在截止后返回时写一条 error 日志。带时限形式在截止时仍有匹配帧活动就返回 `false`；如果最后一帧恰好在截止时完成，空集复查会让调用正常返回。静止等待不取消，也不撤销任何帧。自等待规则与批量等待相同：在投递回调里调用 `quiesce_all`，或者 `quiesce_topic` 覆盖当前帧，都会在第一个阻塞点之前判定致命；无关 pattern 合法。

## 内省（C++）

**头文件：** `<shuttle/broker.hpp>`

只读 broker 查询。它们从不挂起，从不修改状态，也不校验 topic 名称；畸形或未知的名称都只会得到空结果。

```cpp
namespace shuttle::broker {

struct TopicInfo {
  std::string name;
  std::string type_tag;          // bound type tag (every known topic has one)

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

`topics()` 列出至少发布过一帧的 topic。只在发布者中声明过，或只订阅过却从未发布过的 topic 不在其中。条目按 topic 名排序；每个条目是调用时该 topic 计数器的快照，之后的发布不会更新已有副本。

`topic_info(name)` 返回单个已知 topic 的计数器快照，结构相同；没有这个 topic 条目时返回 `std::nullopt`。topic 条目由类型绑定建立，例如构造发布者，或在具体 topic 上注册带类型订阅。条目不必发布过帧，未发布时各计数器为 0。`name` 是具体 topic；`type_tag` 是该 topic 绑定的类型标签，每个已知 topic 都有绑定。通配符订阅和字节订阅不建立 topic 条目。

`published` 统计该 topic 上发布的帧数。`delivered`、`failed`、`retired`、`skipped` 和 `revoked` 统计目标结局，所以一个多目标帧会按目标各加一次。计数器满足 `dropped = retired + skipped + failed + revoked`。`deferred` 是累计交给后台串行链的目标投递数，在 `publish_now` 的 `defer` 策略下产生。它是路由计数，不是终态；同一次投递稍后仍会归入某个终态。

这些查询直接读取 broker 状态，在回调里和任何仿真进程中都可以安全调用。它们不写 trace 日志，也不修改计数器。

## 异常

shuttle 定义的异常类都继承 `ShuttleError`，而 `ShuttleError` 继承 `std::runtime_error`，所在头文件是 `<shuttle/exception.hpp>`。每个异常类都提供非内联析构函数作为关键函数，因此 `libshuttle.so` 抛出的异常可以跨 DSO 边界在 `simv` 中捕获。

标准库异常也会出现：空句柄（`Publication::wait`/`result`、`Mailbox::recv`/`try_recv`）抛 `std::logic_error`，非法的 topic 组合（`Requester` 构造、`serve`）抛 `std::invalid_argument`。任务取消时，weave 在 weave 内阻塞点抛出 `CancelledError`；它不属于 `ShuttleError`。自等待和无法挂载的等待通过 `weave::fatal` 结束运行，没有对应的异常类。各主题页会在失败表里列出可能抛出的异常。

## 失败

C++ 用异常报告错误；SV 没有异常。SV 中返回句柄的构造函数或工厂失败时，会返回 `null`，或者返回 `valid()` 为 false 的对象。原因写在所属 simlog logger 的 error 级日志里；`shuttle_requester` 和 `shuttle_publisher` 还用 `last_error()` 暴露原因。等待结果通过 `ok == 0` 输出或 error 日志报告失败与超时。注册成功的生命周期日志只由 broker 的 `register_sub` 写一条，SV 包装层不再重复。

| 操作 | 条件 | C++ | SystemVerilog |
|---|---|---|---|
| 注册 | pattern 畸形：空、空段、内嵌通配符、`>` 不在末尾 | 创建状态前抛 `TopicPatternError` | 返回 `null` 并记 error |
| 注册 | 经 DPI 传入空的订阅类型标签 | — | 返回 `null` 并记 error；SV 公开入口不传独立标签，原始字节入口发送 `"*"` |
| 具体 topic 上的带类型订阅 | topic 已经绑定到其他类型标签 | `TypeMismatchError` | 返回 `null`，由 C++ 侧记 error |
| 回调注册 | 签名不匹配 | 编译期 `static_assert` | — |
| `wait`、`result` | C++ 句柄无效 | `std::logic_error` | — |
| `wait`、`result`、批量等待、静止等待 | 等待任务停在阻塞点期间被取消 | `weave::CancelledError` | 取消等待不是错误 |
| `wait(d)`、`wait_topic(..., d)`、`wait_all(d)` | 截止时间先到 | `false` | `wait_done` 与批量等待记 error |
| 带时限 `quiesce_*` | 截止时仍有匹配帧活动 | `false` | 记 error |
| `result()` | 存在订阅者失败记录 | 重抛原异常 | — |
| `wait`、`result`、批量等待、静止等待 | 等待的完成只能来自调用者自己 | 第一个阻塞点之前 `weave::fatal` | 第一个阻塞点之前 `weave::fatal` |
| `revoke_topic`、`wait_topic`、`quiesce_topic` | pattern 畸形 | 触碰帧之前抛 `TopicPatternError` | 撤销返回 0 并将原因写入错误通道；等待记 error |
| `revoke()` | 帧处于终态或已经在撤销 | 返回 `false` | 返回 `0` |
| 投递时的回调 | 回调抛异常、帧无法解码或物化、字节订阅者遇到不可编码类型 | 记录 `Failure` 并计入 `failed`；同步段内 nonblocking 目标抛出的异常，由 `publish_now` 在段末重抛 | 失败记录在 publication 上；SV 不抛异常 |
| 撤销时的清理钩子 | C++ 钩子抛异常；SV 钩子返回非 0 | 记录 `Failure`，目标按 `failed` 结算 | 记录 `Failure`，目标按 `failed` 结算 |
| `unsubscribe()` | 目标正在运行或已经进入投递 | 该目标按 `retired` 结算，不产生 `Failure` | 该目标按 `retired` 结算，不产生 `Failure` |
| `Publisher<T, C>(topic)` | topic 名称为空、畸形或含通配符 | `TopicPatternError` | `valid() == false`，记 error，原因见 `last_error()` |
| `Publisher<T, C>(topic)` | topic 已经绑定到其他类型标签 | `TypeMismatchError` | `valid() == false`，记 error，原因见 `last_error()` |
| `publish_now` | 存在 blocking 目标且策略为 `reject` / `SHUTTLE_NOW_REJECT` | 发布前抛 `CapabilityError` | 返回 `null`，写 debug 行 |
| `publish_now` | 同步回调抛异常；嵌套 `publish_now` 超过 `kMaxNowDepth`（8） | 深度超限抛 `PublishError`；其他情况先完成所有目标并交接 defer，再重抛第一条订阅者异常 | — |
| `publish_now` / 后台发布 | 字节订阅者或 SV 订阅者无法编码 payload | `publish_now` 中的 nonblocking 目标：同步段结束后重抛 `PublishError`；defer 目标、blocking 目标和后台发布：记录 `Failure`，由 `result()` 重抛 | 失败记录在 publication 上 |
| `publish_serial` / `publish_ordered` / `publish_unordered` | DPI 没有返回正的 pub id | — | 返回 `null` 并记 error |
| `reply` 遇到已撤销请求 | 请求帧已撤销 | — | 扣下应答，写一条 debug 日志并返回 `null` |
| `wait_done` | 超时或失败 | — | 记 `error`；正常或取消完成记 `trace` |

`error` 级日志用来标记调用方可能漏掉的失败：注册失败，`publish_serial` / `publish_ordered` / `publish_unordered` 失败，`wait_done` 超时或失败，批量等待或静止等待超时或失败，mailbox 解码或引用释放出错，以及对内置触发器调用 `fire()`。`debug` / `trace` 日志覆盖生命周期和热路径事件，用 `SIMLOG_LEVEL="shuttle*=debug"` 打开。诊断里的订阅者句柄，SV 写成 `sv sid N`，C++ 写成 `cpp sub N`。自等待在第一个阻塞点之前就会诊断，并用 `weave::fatal` 结束运行；没有 SV 状态能表示它。`shuttle_sink_nb::shuttle_invoke_nb` 在 `publish_now` 内遇到阻塞点时，发布方自己的进程会挂起，违反 nonblocking 入口的契约。

## 示例

::: code-group

```cpp [C++]
auto s1 = shuttle::subscribe<UartTx>("uart0.tx",
    [](const UartTx& tx, const shuttle::Meta& m) { /* blocking entry */ });

auto s2 = shuttle::subscribe<UartTx>("uart0.*",
    shuttle::nb([](const UartTx& tx, const shuttle::Meta& m) { /* nonblocking entry */ }));

auto s3 = shuttle::subscribe_bytes("uart0.>",
    [](const std::vector<std::byte>& bytes, const shuttle::Meta& m) { /* raw */ });

auto s4 = shuttle::subscribe<UartTx>("uart0.tx",
    [](const UartTx&, const shuttle::Meta&) { /* may suspend */ },
    [](const UartTx&, const shuttle::Meta&) { /* cleanup: must not block */ });

auto s5 = shuttle::subscribe_bytes("uart0.>",
    [](const std::vector<std::byte>&, const shuttle::Meta&) { /* may suspend */ },
    [](const std::vector<std::byte>&, const shuttle::Meta&) { /* cleanup: must not block */ });

shuttle::Publisher<UartTx> pub("uart0.tx");
auto h0 = pub.publish_now(msg);                    // NowPolicy::defer default
auto h1 = pub.publish_now(msg, shuttle::NowPolicy::skip);
auto h2 = pub.publish_serial(msg);                 // immediate trigger
auto h3 = pub.publish_serial(msg, shuttle::after(ev));
auto h4 = pub.publish_ordered(msg, shuttle::after(10_us));
auto h5 = pub.publish_unordered(msg, shuttle::after(10_us));

if (!h0.wait(1_ms)) { /* deadline */ }
if (!h0.failures().empty()) {
  for (const auto& f : h0.failures()) { /* f.subscriber, f.error */ }
}
if (h0.revoke()) { /* this call moved the frame into revoking */ }

// Snapshot waits and quiescence
std::size_t n = shuttle::wait_topic("uart0.*"); // frames active at the call
if (!shuttle::wait_all(1_ms)) { /* still busy */ }
shuttle::quiesce_topic("uart0.*");

for (const auto& info : shuttle::broker::topics()) {
  // inspect each topic snapshot
}
if (auto info = shuttle::broker::topic_info("uart0.tx"); info.has_value()) {
  // counters and topic metadata
}
```

```systemverilog [SystemVerilog]
class TxSink implements shuttle_sink;
  virtual task shuttle_invoke(const ref byte payload[], input shuttle_meta meta);
    UartTx tx = shuttle_packer #(UartTx)::unpack(payload);
    // may consume simulation time
  endtask
endclass

shuttle_subscription s1 = shuttle_subscriber #(UartTx)::sub("uart0.tx", new TxSink());
if (s1 == null) $fatal(1, "shuttle_subscriber sub failed");

shuttle_publisher #(UartTx) pub = new ("uart0.tx");
shuttle_publication h0 = pub.publish_now(tx);       // SHUTTLE_NOW_DEFER default
shuttle_publication h1 = pub.publish_now(tx, SHUTTLE_NOW_SKIP);
shuttle_publication h2 = pub.publish_serial(tx);    // immediate trigger
shuttle_publication h3 = pub.publish_serial(tx, shuttle_trigger::after_delay(weave_us(2)));

if (h0 != null) begin
  h0.wait_done(weave_ms(1));
  if (h0.first_error() != "") begin
    // inspect first_error()
  end
  void'(h0.revoke());
end
```

:::
