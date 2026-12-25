# 延迟触发与 Gate {#triggers}

`Trigger` / `shuttle_trigger` 用来推迟后台发布的开始时刻，直到条件成立；C++ 的 `Gate` 让条件和手动 `fire()` 都能放行同一帧。两者都只影响已经取好快照的投递何时开始。C++ 和 SystemVerilog 表达同一个思路的方式不同：C++ 是在值句柄上提供自由函数，SystemVerilog 用一个类承载内置的仿真时间、边沿两种触发类型，另外提供可覆写的 SV 侧条件和接口边沿 watch 包装类。

## 速览

| 概念 | C++ | SystemVerilog |
|---|---|---|
| 延迟启动句柄 | `Trigger` | `shuttle_trigger` |
| 立即触发 | `Trigger{}` 或不传触发器 | `shuttle_trigger::none()` 或不传触发器 |
| 仿真时间触发 | `after(weave::duration)` | `after_delay(longint fs)` |
| 边沿触发 | `after(weave::Event&)`、`after(weave::Pulse&)`、`after(weave::sv::Edge&)` | `after_edge(weave_edge e)` |
| SV 侧条件 | — | 无参 `new()` 加 `fire()`，或子类覆写 `wait_ready()` |
| 组合与门控 | `after_all`、`after_any`、`Gate` | 子类或触发器复用；没有单独的 `Gate` 类 |
| 接口边沿 watch | — | `shuttle_edge_watch_class` 及 posedge / negedge 宏 |

## 共享调度规则 {#shared-scheduling}

触发器只推迟后台发布的开始时刻（`publish_serial` / `publish_ordered` / `publish_unordered`）。快照仍在发布调用时取得，消息副本和目标集合此时就固定下来；触发器只决定后台回调进程什么时候启动。带触发器发布时，消息和目标集合在发布调用里立即锁定；触发器不会改变目标集合或 payload。

`serial` 或 `ordered` 的触发器在等待期间不占链，条件满足后帧才加入。等待期间，帧不在串行链上，也不阻塞同一 topic 的后续帧。链上帧的顺序是加入顺序，不是发布时间顺序。`unordered` 不加入任何链，触发器只控制它自己那批目标单元何时启动。

一个触发器可以供多个帧共享；每个分发任务各自等待同一个条件。C++ 的 `Trigger` 是包住 `std::function<void()>` 的值句柄，复制句柄会共享捕获的条件状态（`after(Event&)` / `after(Pulse&)` 共享捕获的句柄）。组合触发器 `after_all` / `after_any` 只保存配方：每次 `wait()` 都新建一场竞争，后一次等待不会继承先前的胜出结果。SystemVerilog 的一个 `shuttle_trigger` 对象也可以供多个帧共享，`fire()` 会放行所有这些帧。

撤销用触发器发布的帧，终结的是帧，不是条件：延时继续睡，边沿继续等，直到条件自己结束，或者 `fire()` 赢下竞争后退休。

## C++ 触发器 {#cpp-triggers}

**头文件：** `<shuttle/trigger.hpp>`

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
Trigger after_all(std::vector<Trigger> trigs);
Trigger after_all(std::initializer_list<Trigger> trigs);
Trigger after_any(std::vector<Trigger> trigs);
Trigger after_any(std::initializer_list<Trigger> trigs);
```

默认触发器为空：`publish_serial(msg)`、`publish_ordered(msg)`、`publish_unordered(msg)` 不传触发器，或者传 `Trigger{}`，都立即开始。

### 条件形式

`after(weave::Event&)` 采用粘性等待：条件已经置位就立即放行；尚未置位时，帧阻塞到下一次 `set()`，该次 `set()` 唤醒所有正在等待的帧。Event 通过共享句柄传递，触发器持有它，保证它不会提前销毁。

`after(weave::Pulse&)` 采用边沿语义：只放行 `fire()` 那一刻已经在等待的帧。分发等待还没开始时发生的 fire 会丢失，帧继续等下一次 fire。

`after(weave::sv::Edge&)` 是跨语言边沿触发：名字由 weave 解析，C++ 与 SystemVerilog 共享同一个 `Edge` 对象，任一侧触发它都会放行另一侧正在等待的帧。边沿语义与 `after(weave::Pulse&)` 相同。

`after(weave::duration)` 用 weave 时间等待一段仿真时长，底层是 `weave::sleep`。等待从帧的投递进程启动时才开始，不在发布调用时开始。

### 组合触发器

`after_all(trigs)` 等所有子触发器都成功才放行。空集合立即满足；单个触发器原样返回。有两个及以上子触发器时，每次 `wait()` 并发地为每个子触发器启动一个竞争任务。只要有一支失败或被取消，其余竞争任务随即被取消，这次等待就抛出该异常。

`after_any(trigs)` 等第一个子触发器成功后才放行。某一支失败或被取消并不放行；只要还有分支可能成功，等待就继续，并保留最先出现的异常。所有分支都失败后，等待以失败结束，抛出最先记录的异常。空集合返回立即触发器；单个触发器原样返回。有两个及以上子触发器时，每次 `wait()` 为每个子触发器启动一个竞争任务，第一支成功后取消其余等待。再次使用这个触发器会重新跑一场。

### 等待与句柄语义

`Trigger::wait()` 调用保存的条件。它出现在公开类里，是因为 broker 的分发路径会调用；用户通常把触发器传给 `publish_*`，不要自己调用 `wait()`。没有 `fn_` 的任务调用它时立即返回。

两个及以上操作数的组合触发器在 `wait()` 里创建竞争任务，不在构造时创建。所以等待这类触发器时必须有任务上下文，broker 的分发任务会提供；在任务上下文之外构造它则没有问题。`after(Event/Pulse/Edge/duration)` 是叶子等待；有两个及以上操作数时，`after_all` / `after_any` 为每个操作数起竞争任务，是同步类组合等待。

## C++ Gate {#cpp-gate}

**头文件：** `<shuttle/gate.hpp>`

`Gate` 把触发器和手动释放口合在一起：用 `gate.trigger()` 发布的帧，要么在条件满足时开始，要么在调用 `fire()` 时开始。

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

`Gate()` 或 `Gate(Trigger{})` 是立即门：`trigger()` 立即就绪，`fire()` 返回 `false`，`fired()` 为 `false`，`immediate()` 为 `true`。这里不锁存任何状态。

`Gate(cond)` 的条件不是立即就绪时，`cond` 和一个内部 `weave::Event` 锁存器经 `after_any` 合成同一个触发器。构造只组装这份配方；真正的竞争在帧的投递任务开始等待时建立，所以构造门不需要任务上下文。`trigger()` 返回这份触发器。`fire()` 置位锁存器，放行所有用这个门发布的帧；第一次返回 `true`，之后返回 `false`（幂等）。释放状态保持粘性：`fire()` 之后发布的帧立即开始，`fired()` 一直为 `true`。

一次 `fire()` 放行所有正在等待的帧，也放行之后用同一个门发布的帧。门不保存 broker 状态，它只负责锁存器和条件的竞争。条件之后失败，既不放行门，也不会让帧失败；锁存器仍然可以 fire。复制一份门会共享锁存器和释放状态；任一副本调用 `fire()`，两个副本都能看到 `fired()` 为真。`immediate()` 报告构造形态，不报告条件此刻是否已经满足：在未来延时上构造的门即使已经 fire，也仍然返回 `false`。`Gate` 从不阻塞；释放触发的等待发生在帧的投递进程里，与其他触发器一样。

## SystemVerilog 触发器 {#sv-triggers}

**Package：** `shuttle_pkg`

```systemverilog
localparam int SHUTTLE_TRIG_NONE  = 0;  // immediate
localparam int SHUTTLE_TRIG_DELAY = 1;  // trig_arg = delay in femtoseconds
localparam int SHUTTLE_TRIG_EDGE  = 2;  // trig_name = weave_edge name; trig_arg = fires to wait
localparam int SHUTTLE_TRIG_SV    = 3;  // trig_arg = SV-side trigger registry id
```

```systemverilog
class shuttle_trigger;
  int     kind_ = SHUTTLE_TRIG_SV;
  longint arg_  = 0;
  string  edge_name_ = "";

  static function shuttle_trigger none();
  static function shuttle_trigger after_delay(longint fs);
  static function shuttle_trigger after_edge(weave_edge e);

  virtual task wait_ready();     // override point for an SV-side condition
  task wait_release();           // internal: called by the DPI export
  function void fire();
  function bit fired();
  function void drop();
  function int publish_id();

  static function shuttle_trigger from_id_(int id); // internal
endclass
```

### 内置触发器

`none()` 返回立即触发器，帧马上开始；发布时不传触发器也是同样效果。`after_delay(fs)` 要等 `fs` 飞秒仿真时间之后才启动帧。

`after_edge(e)` 在 `weave_edge` 触发时启动。只有名字跨边界，C++ 在 weave 的名字表里解析它。这是边沿语义，不是锁存：等待建立之前的 fire 会丢失，要等下一次 fire。单次触发时 C++ 把 `arg_ = 0` 夹到 1；需要计数条件时用 watch 包装类的 `after(n)`。`weave_edge` 为 null 或无效时记一条 error。

### SV 侧条件

无参 `new()` 构造 SV 侧条件（`kind_ = SHUTTLE_TRIG_SV`）。基类通过 `fire()` 手动释放；子类可以覆写 `wait_ready()`，直接写设计需要的等待，例如 `repeat (3) @(posedge vif.clk);` 或 `@(vif.valid);`。`wait_ready()` 就是完整的扩展点：它按需运行在这一帧自己的投递进程里，不会预先启动后台检查器，也不会为每条边加 DPI。`wait_release()` 让 `wait_ready()` 和手动释放竞争，并丢掉输的一方；它只为 DPI 导出而公开，用户代码不要调用。

`fire()` 置位粘性的 `fired_` 标志，唤醒当前和以后等待这个对象的所有帧。它幂等，走正常投递；它不是 `revoke()`，后者不投递，直接把帧结算掉。对内置触发器调用 `fire()` 会记一条 error，然后什么都不做。`fired()` 报告 `fire()` 是否已经锁存；一旦为真，晚到的等待会立即返回。`wait_release()` 让覆写等待和手动释放并行，所以 `fire()` 能及时放弃覆写中的等待，哪怕是原生 `@`。

`publish_id()` 在首次发布时分配并返回 SV 对象注册表 id。只有这个 id 跨 DPI 边界，对象和它的全部状态都留在 SV 侧。`drop()` 移除对象的注册表项。之后创建的帧会等一个失效 id，并报告触发器失败；已经在途的等待不受影响。丢弃是可选项，用来限制长运行期间的注册表大小。

内置触发器（`after_delay`、`after_edge`）由 C++/weave 求值。`new()` 及其子类属于 SV 侧条件，`fire()` 只对它们有效。watch 宏创建的对象也是 SV 侧条件。

### 接口边沿 watch 包装类

`@(posedge vif.clk)` 是过程代码，`always` 只能出现在模块或接口作用域里，所以包提供三个宏，生成持有接口句柄并提供 `after(n)` 触发器工厂的包装类：

```systemverilog
`shuttle_edge_watch_class(uart_clk_watch, uart_if, clk)       // any change (both edges)
`shuttle_posedge_watch_class(uart_pos_watch, uart_if, clk)    // posedge
`shuttle_negedge_watch_class(uart_neg_watch, uart_if, clk)   // negedge

// Generated wrapper:
//   class NAME;
//     function new(virtual IF vif);
//     function shuttle_trigger after(int n = 1);
//   endclass
//   class _NAME_trigger_ extends shuttle_trigger; // wait_ready(): repeat(n) @(...)

uart_pos_watch w = new(vif);             // once, where the agent is built
pub.publish_serial(tx, w.after());       // one posedge
pub.publish_serial(tx, w.after(3));      // three posedges
```

两个生成的类并排放在包或编译单元作用域里；触发器类先产出，因为包装类的 `after()` 要引用它。`after(n)` 返回新的 `shuttle_trigger` 子类，它的 `wait_ready()` 执行 `repeat(n) @(...)`；`n < 1` 夹到 1。计数是参数，不是类：一个包装类能服务所有计数，每个触发器都是独立条件，有自己的 `fire()` 和粘性标志。反复发布时把结果提出来（`shuttle_trigger t = w.after(3);`）；每次调用都会分配一个触发器和注册表 id。

极性由宏名决定，永远不做运行时参数。门控（`@(posedge vif.clk iff vif.ready)`）和多信号条件要自定义 `shuttle_trigger` 子类并覆写 `wait_ready()`。

原生 `@` 等待属于 weave 外阻塞：被撤销的帧会立即结算，绝不会再投递（分发在等待返回时会重新检查目标的终态），但这次投递的 SV 进程会一直停到边沿或 `fire()` 到来。这与 SV 回调里的裸 `#delay` 是同一个边界。使用 `after(weave::sv::Edge)` 的 C++ 等待方，或者基于 `weave_edge` 的 SV 条件，拥有的是可取消的 `Edge::wait()`。

VCS 2018.09 把 `edge` 当作保留字（Verilog-AMS）；内部使用 `edge_name_`，用户给信号命名时要避开这个词。这个版本的仿真器不支持类方法重载，所以 `after_edge` 和包装类的 `after(n)` 采用不同名字。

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
shuttle_trigger s  = new();              // SV-side manual trigger
shuttle_trigger w  = pos_w.after(3);     // three posedges of vif.clk

pub.publish_serial(tx, d);
pub.publish_ordered(tx, s);
pub.publish_unordered(tx, w);
s.fire();                                 // release now; sticky and idempotent
```

:::

## 失败

| 操作 | 条件 | 结果 |
|---|---|---|
| `Trigger::wait()` | 等待期间所属分发任务被取消 | `weave::CancelledError` |
| `after_all(...)` | 某个子触发器失败或被取消 | 其余竞争任务被取消，该异常从等待处向外传播 |
| `after_any(...)` | 某个子触发器失败或被取消，但仍有分支可能成功 | 保留异常，等待继续 |
| `after_any(...)` | 所有子触发器都失败 | 等待以失败结束，抛出最先记录的异常 |
| `after(Pulse)` / `after_edge` | 等待开始前已经 fire | fire 丢失；继续等下一次 fire |
| `after_edge` | `weave_edge` 为 null 或无效 | 记 error；帧不会等待它 |
| `Gate::fire()` | 门是立即门，或者已经释放过 | 返回 `false`；状态不变 |
| `Gate(Trigger)` | 条件之后失败 | 不放行门；锁存器仍可 fire，或者帧被撤销 |
| 对内置 SV 触发器调用 `fire()` | — | 记 error，触发器保持不变 |
| 帧使用的 SV 触发器对象已被 `drop()` | — | 等待失效 id，报告触发器失败 |
| 对 SV 侧触发器调用 `fire()` 或运行 `wait_ready()` | — | 正常投递，绝不撤销 |
