# 触发器 {#triggers}

`Trigger` / `shuttle_trigger` 让后台发布等到条件成立后再开始投递；C++ 的 `Gate` 则允许条件或手动 `fire()` 中的任意一方放行同一帧。两者都不改变快照，只决定投递从什么时候开始。C++ 在值句柄上提供自由函数；SystemVerilog 用一个类承载内置的仿真时间和边沿触发器，也支持自定义 SV 触发器和 RTL 信号触发条件工厂。

## 速览

| 概念 | C++ | SystemVerilog |
|---|---|---|
| 延迟启动句柄 | `Trigger` | `shuttle_trigger` |
| 立即触发 | `Trigger{}` 或不传触发器 | `shuttle_trigger::none()` 或不传触发器 |
| 仿真时间触发 | `after(weave::duration)` | `after_delay(longint fs)` |
| 边沿触发 | `after(weave::Event&)`、`after(weave::Pulse&)`、`after(weave::sv::Edge&)` | `after_edge(weave_edge e)` |
| 自定义 SV 触发器 | — | 无参 `new()` 后调用 `fire()`；或由子类覆写 `wait_ready()` |
| 组合与门控 | `after_all`、`after_any`、`Gate` | 复用触发器或编写子类；没有单独的 `Gate` 类 |
| RTL 信号触发条件工厂 | — | `shuttle_edge_watch_class` 及 posedge / negedge 宏 |

## 共享调度规则 {#shared-scheduling}

触发器只推迟后台发布的启动（`publish_serial` / `publish_ordered` / `publish_unordered`）。消息副本和目标集合在发布调用时就固定下来，触发器不会改变它们，只决定后台回调进程何时开始。

`serial` 和 `ordered` 帧在等待触发器期间不占串行链；条件成立后，帧才加入链。等待中的帧不在链上，也不会挡住同一 topic 的后续帧。链内顺序取决于帧加入的先后，与发布时间无关。`unordered` 不加入任何链，触发器只决定该帧各目标单元何时启动。

一个触发器可以由多个帧共享，每个分发任务各自等待同一个条件。C++ 的 `Trigger` 是一个封装 `std::function<void()>` 的值句柄；复制句柄时，捕获的条件状态由副本共享（`after(Event&)` / `after(Pulse&)` 共享捕获的句柄）。`after_all` / `after_any` 这类组合触发器只记录如何组合，每次等待都会重新创建竞争，后一次等待不会沿用上一次的胜出结果。SystemVerilog 的同一个 `shuttle_trigger` 对象也能供多个帧共享，`fire()` 会放行所有这些帧；`clear()` 清除释放状态，已释放的自定义 SV 触发器恢复为未释放，之后发布的帧会重新等待。

撤销一个用触发器发布的帧，只会结算这一帧，条件本身不会停：延时会继续等到时间结束，边沿会继续等待，直到条件自行结束，或者 `fire()` 抢先完成等待。

## C++ 触发器 {#cpp-triggers}

**头文件：** `<shuttle/trigger.hpp>`

```cpp
class Trigger {
 public:
  Trigger() = default;               // empty = immediate
  [[nodiscard]] bool immediate() const;
};

Trigger after(weave::Event& ev);
Trigger after(weave::Pulse& p);
Trigger after(weave::sv::Edge& e);
Trigger after(weave::duration d);
Trigger after_all(std::vector<Trigger> trigs);
Trigger after_all(std::initializer_list<Trigger> trigs);
Trigger after_any(std::vector<Trigger> trigs);
Trigger after_any(std::initializer_list<Trigger> trigs);
```

默认触发器为空：`publish_serial(msg)`、`publish_ordered(msg)`、`publish_unordered(msg)` 不传触发器或传入 `Trigger{}` 时都立即开始。

### 条件形式

`after(weave::Event&)` 是粘性等待：条件已经置位就立即放行；尚未置位时，帧会阻塞到下一次 `set()`，由这次 `set()` 唤醒所有正在等待的帧。Event 以共享句柄传递，触发器持有这份句柄，所以它不会提前销毁。

`after(weave::Pulse&)` 采用边沿语义：只放行 `fire()` 那一刻已经在等待的帧。如果 `fire()` 发生在分发等待开始之前，这次触发会丢失，帧要继续等下一次 `fire()`。

`after(weave::sv::Edge&)` 是跨语言边沿触发：weave 按名字解析出同一个 `Edge` 对象，C++ 与 SystemVerilog 共享它；任一侧触发后，另一侧正在等待的帧也会放行。边沿语义与 `after(weave::Pulse&)` 相同。

`after(weave::duration)` 用 weave 时间等待一段仿真时长，底层调用 `weave::sleep`。等待从帧的投递进程启动时开始，不在发布调用时开始。

### 组合触发器

`after_all(trigs)` 要等所有子触发器都成功才放行。空集合立即满足；传入单个触发器时原样返回。有两个及以上子触发器时，每次等待都会为每个子触发器各启动一个竞争任务，并发执行。只要有任意一个失败或被取消，其余任务就立刻取消，本次等待也以这个异常结束。

`after_any(trigs)` 在第一个子触发器成功时立即放行。某个分支失败或被取消时，只要还有其他分支可能成功，等待就继续，并保留最先出现的异常。所有分支都失败后，这次等待以失败结束，抛出最先记录的异常。空集合返回立即触发器；传入单个触发器时原样返回。有两个及以上子触发器时，每次等待都会为每个子触发器各启动一个竞争任务；第一个分支成功后，其余等待会被取消。再次使用同一个触发器时，会重新开始一轮竞争。

有两个及以上操作数的组合触发器在进入等待时才创建竞争任务，构造时不会创建。因此这类等待需要任务上下文，broker 的分发任务会提供；在任务上下文之外构造这种触发器没有问题。

### Gate {#cpp-gate}

**头文件：** `<shuttle/gate.hpp>`

`Gate` 把条件触发和手动释放合在一起：用 `gate.trigger()` 发布的帧，要么在条件满足时开始，要么在调用 `fire()` 时开始。

```cpp
class Gate {
 public:
  Gate() = default;
  explicit Gate(Trigger cond);

  [[nodiscard]] Trigger trigger() const;
  bool fire();
  bool clear();
  [[nodiscard]] bool fired() const;
  [[nodiscard]] bool immediate() const;
};
```

`Gate()` 或 `Gate(Trigger{})` 是立即门：`trigger()` 立即就绪，`fire()` 返回 `false`，`fired()` 为 `false`，`immediate()` 为 `true`。它不锁存任何状态。

当 `cond` 不是立即触发器时，`Gate(cond)` 会把它和一个内部 `weave::Event` 锁存器用 `after_any` 组合成一个触发器。构造时只建立这层组合；真正的竞争要到帧的投递任务开始等待时才创建，所以构造门不需要任务上下文。`trigger()` 返回这个触发器。`fire()` 置位锁存器，放行所有用这个门发布的帧；第一次调用返回 `true`，之后都返回 `false`（幂等）。释放状态是粘性的：`fire()` 之后发布的帧立即开始，`fired()` 也一直为 `true`。

一次 `fire()` 会放行当时所有正在等待的帧，也会放行之后用同一个门发布的帧。门本身不保存 broker 状态，只负责锁存器和条件之间的竞争。如果条件之后失败，门不会放行，帧也不会因此失败；锁存器仍然可以 `fire()`。

复制门会共享锁存器和释放状态；任一副本调用 `fire()`，两个副本的 `fired()` 都会返回真。`clear()` 让门重新进入未释放状态：它清除锁存器和释放标志，第一次调用返回 `true`，之后都返回 `false`（幂等）；立即门没有可清除的状态。已经被先前 `fire()` 放行的帧不受影响，之后用这个门发布的帧会重新等待条件或下一次 `fire()`。副本共享同一个锁存器，所以任一副本调用 `clear()` 都会清除所有副本的状态。

不要在 `fire()` 之后立刻调用 `clear()`：如果此前发布的帧还没进入等待，这次释放就会丢失。释放靠锁存状态保留，并不是一次脉冲；清掉标志后，这次释放也就不存在了。`immediate()` 只说明这个门是否按立即门构造，不表示条件此刻是否已经满足；用未来延时构造的门即使已经 `fire()`，也仍返回 `false`。`Gate` 本身从不阻塞；和普通触发器一样，等待发生在帧的投递进程里。

## SystemVerilog 触发器 {#sv-triggers}

**Package：** `shuttle_pkg`

```systemverilog
localparam int SHUTTLE_TRIG_NONE  = 0;  // immediate
localparam int SHUTTLE_TRIG_DELAY = 1;  // after_delay
localparam int SHUTTLE_TRIG_EDGE  = 2;  // after_edge
localparam int SHUTTLE_TRIG_SV    = 3;  // custom SV trigger
```

```systemverilog
class shuttle_trigger;
  static function shuttle_trigger none();
  static function shuttle_trigger after_delay(longint fs);
  static function shuttle_trigger after_edge(weave_edge e);

  virtual task wait_ready();     // override point for a custom SV trigger
  function void fire();
  function bit fired();
  function bit clear();
  function void drop();
endclass
```

### 内置触发器

`none()` 返回立即触发器，帧马上开始；发布时不传触发器效果相同。`after_delay(fs)` 等仿真时间走过 `fs` 飞秒后再启动帧。

`after_edge(e)` 在 `weave_edge` 触发时启动。只有边沿名字跨边界，C++ 在 weave 的名字表里解析它。它采用边沿语义，不锁存：等待建立之前的 `fire()` 会丢失，要等下一次 `fire()`。`after_edge` 只等一次触发；需要计数条件时，用 RTL 信号触发条件工厂的 `after(n)`。`weave_edge` 为 null 或无效时会记一条 error 日志。

### 自定义 SV 触发器

无参 `new()` 创建的触发器，由 SV 代码自行决定何时就绪，不依赖 C++/weave 的内置类型。基类提供 `fire()` 手动释放；子类可以覆写 `wait_ready()`，用它实现设计需要的等待，例如 `repeat (3) @(posedge vif.clk);` 或 `@(vif.valid);`。`wait_ready()` 就是完整的扩展点：它只在帧自己的投递进程里按需运行，不会提前启动后台检查器，也不会为每次边沿触发增加 DPI 调用。手动释放与覆写的等待同时进行，先完成的一方会结束另一方的等待。

`fire()` 置位粘性释放标志，唤醒当前正在等待这个对象的所有帧；之后才来等待的帧也会直接通过。`fire()` 幂等，并且照常投递帧；它不会撤销帧，需要撤销时用 `revoke()`，后者不投递，直接把帧结算掉。对内置触发器调用 `fire()` 只会记一条 error 日志，然后什么都不做。`fired()` 返回释放标志是否已经置位；一旦为真，后来才进入的等待会立即返回。因此，即使覆写的等待停在原生 `@` 上，`fire()` 也能及时结束它。`clear()` 清除同一个粘性标志，让触发器重新进入未释放状态：第一次清除已释放的触发器返回 `1`，之后再清除都返回 `0`；内置触发器没有释放锁存器，调用 `clear()` 同样返回 `0`。已经由 `fire()` 放行的帧不受影响；之后发布的帧需要重新等待 `wait_ready()` 或下一次 `fire()`。注意：如果此前发布的帧还没进入等待，`fire()` 后立刻 `clear()` 会丢掉这次释放。释放保存在锁存状态里，不是一次脉冲，清掉标志后它就不存在了。

`drop()` 移除对象的注册项。之后创建的帧会报告触发器失败；已经在途的等待不受影响。调用 `drop()` 是可选的，用于限制长时间运行时的注册表大小。

内置触发器（`after_delay`、`after_edge`）由 C++/weave 负责判断是否就绪。`new()` 及其子类都是自定义 SV 触发器，`fire()` 只对它们有效。RTL 信号触发条件工厂宏生成的触发器也属于自定义 SV 触发器。

### RTL 信号触发条件工厂

`@(posedge vif.clk)` 是过程代码，`always` 只能出现在模块或接口作用域里，所以包提供三个宏，用来生成专用于 RTL 信号触发条件的工厂类。生成的类保存虚拟接口句柄，并用 `after(n)` 创建该信号对应的触发器。工厂类本身不是触发器；发布时传入的是 `after(n)` 返回的 `shuttle_trigger`。

```systemverilog
`shuttle_edge_watch_class(uart_clk_watch, uart_if, clk)       // any change (both edges)
`shuttle_posedge_watch_class(uart_pos_watch, uart_if, clk)    // posedge
`shuttle_negedge_watch_class(uart_neg_watch, uart_if, clk)   // negedge

// Generated factory:
//   class NAME;
//     function new(virtual IF vif);
//     function shuttle_trigger after(int n = 1);
//   endclass
//   class _NAME_trigger_ extends shuttle_trigger; // wait_ready(): repeat(n) @(...)

uart_pos_watch w = new(vif);             // once, where the agent is built
pub.publish_serial(tx, w.after());       // one posedge
pub.publish_serial(tx, w.after(3));      // three posedges
```

这两个生成的类都定义在包或编译单元作用域里；触发器类先声明，因为工厂类的 `after()` 要引用它。`after(n)` 每次返回一个新的 `shuttle_trigger` 子类实例，它的 `wait_ready()` 执行 `repeat(n) @(...)`；`n` 小于 1 时按 1 处理。计数由参数传入，不需要为每种计数各生成一个类：一个工厂类可以创建任意计数的触发器。每个触发器都是独立条件，有自己的 `fire()` 和粘性标志。同一计数如果反复用于发布，可以先保存好触发器（`shuttle_trigger t = w.after(3);`），因为每次调用 `after(n)` 都会分配一个新触发器。

使用哪个边沿由宏名决定，不能作为运行时参数传入。带门控的等待（例如 `@(posedge vif.clk iff vif.ready)`）和多信号条件，需要自定义 `shuttle_trigger` 子类并覆写 `wait_ready()`。

生成的触发器在 `wait_ready()` 里用原生 `@` 等待，属于 weave 外阻塞：weave 看不到这次等待，也无法取消停在这里的投递任务，只能等边沿到来或 `fire()` 放行。内置的 C++ 边沿路径（`after(weave::sv::Edge&)` / `shuttle_trigger::after_edge(weave_edge)`）改在帧的投递任务里经 `Edge::wait()` 等待，这是 weave 内阻塞；投递任务提供的任务上下文让这次等待可以响应取消。自定义 SV 条件里的 `weave_edge::wait_edge()` 也没有取消通道；需要能自行结束的等待时，用有界的 `wait_edge_for()`。

VCS 2018.09 把 `edge` 当作保留字（Verilog-AMS），给信号命名时要避开这个词。这个版本的仿真器不支持类方法重载，所以 `after_edge` 和工厂类的 `after(n)` 使用不同名字。

## 示例

::: code-group

```cpp [C++]
weave::Event ready;
weave::Pulse tick;
auto t1 = shuttle::after(ready);
auto t2 = shuttle::after(tick);
auto t3 = shuttle::after(10_us);
auto all = shuttle::after_all({t1, t2});
auto any = shuttle::after_any({t1, t3});   // racer tasks start when a frame waits

pub.publish_serial(msg, all);     // starts when both are satisfied
pub.publish_ordered(msg, any);    // starts when either is satisfied
pub.publish_unordered(msg, any);  // each target unit starts when either is satisfied

shuttle::Gate gate(shuttle::after(10_us));   // "after 10us, or fire()"
auto h = pub.publish_serial(msg, gate.trigger());
gate.fire();                                 // release now; returns true once
gate.fire();                                 // false (idempotent)
pub.publish_serial(msg, gate.trigger());     // starts immediately: fire is sticky
```

```systemverilog [SystemVerilog]
shuttle_publisher #(Txn) pub = new("uart0.tx");
shuttle_trigger d  = shuttle_trigger::after_delay(weave_us(2));
shuttle_trigger e  = shuttle_trigger::after_edge(weave_edge("clk"));
shuttle_trigger s  = new();              // custom SV trigger
shuttle_trigger w  = pos_w.after(3);     // three posedges of vif.clk

pub.publish_serial(tx, d);
pub.publish_ordered(tx, s);
pub.publish_unordered(tx, w);
s.fire();                                 // release now; sticky and idempotent
s.clear();                                // re-arm: later frames wait again
```

:::

## 失败

| 操作 | 条件 | 结果 |
|---|---|---|
| 等待触发器 | 等待期间，所在投递任务被取消 | `weave::CancelledError` |
| `after_all(...)` | 某个子触发器失败或被取消 | 其余竞争任务随即取消，该异常从等待处抛出 |
| `after_any(...)` | 某个子触发器失败或被取消，但仍有分支可能成功 | 先保留异常，等待继续 |
| `after_any(...)` | 所有子触发器都失败 | 等待以失败结束，抛出最先记录的异常 |
| `after(Pulse)` / `after_edge` | `fire()` 发生在等待开始之前 | 这次 `fire()` 丢失，继续等下一次 |
| `after_edge` | `weave_edge` 为 null 或无效 | 记一条 error 日志；帧不会等待这个边沿 |
| `Gate::fire()` | 该门是立即门，或已经 `fire()` 过 | 返回 `false`；状态不变 |
| `Gate::clear()` | 该门是立即门，或尚未 `fire()` 过 | 返回 `false`；状态不变 |
| `Gate(Trigger)` | 条件之后失败 | 门不会放行；锁存器仍可 `fire()`，帧也可以照常撤销 |
| 对内置 SV 触发器调用 `fire()` | — | 记一条 error 日志，触发器保持不变 |
| 对自定义 SV 触发器调用 `clear()` | 此前已经 `clear()` 过 | 返回 `0`；状态不变 |
| 对内置 SV 触发器调用 `clear()` | — | 返回 `0`；状态不变 |
| 帧所用的 SV 触发器已被 `drop()` | — | 报告触发器失败 |
| 对自定义 SV 触发器调用 `fire()` 或运行 `wait_ready()` | — | 正常投递，不会撤销帧 |
