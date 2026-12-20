# 延迟触发 {#triggers}

## 速览

- `shuttle_trigger` — 延迟启动触发器：支持仿真时间、发布完成和边沿这三种内置类型，也支持
  SV 侧条件，用 `fire()` 或覆写的 `wait_ready()` 释放。
- `shuttle_edge_watch_class` / `shuttle_posedge_watch_class` / `shuttle_negedge_watch_class` —
  生成 watch 包装类的宏，包装类的 `after(n)` 创建接口边沿触发器。

## 触发器类型 {#trigger-kinds}

```systemverilog
localparam int SHUTTLE_TRIG_NONE  = 0;  // immediate
localparam int SHUTTLE_TRIG_DELAY = 1;  // trig_arg = delay in femtoseconds
localparam int SHUTTLE_TRIG_PUB   = 2;  // trig_arg = pub_id of another publication
localparam int SHUTTLE_TRIG_EDGE  = 3;  // trig_name = weave_edge name; trig_arg = fires to wait
localparam int SHUTTLE_TRIG_SV    = 4;  // trig_arg = SV-side trigger registry id
```

## 触发器类

```systemverilog
class shuttle_trigger;
  int     kind_ = SHUTTLE_TRIG_SV;
  longint arg_  = 0;
  string  edge_name_ = "";

  static function shuttle_trigger none();
  static function shuttle_trigger after_delay(longint fs);
  static function shuttle_trigger after_pub(shuttle_publication h);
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

`none()` 返回立即触发器，帧马上开始；发布时不传触发器也是同样效果。`after_delay(fs)` 要等
`fs` 飞秒仿真时间之后才启动帧。

`after_pub(h)` 在发布 `h` 完成时启动帧，成功和失败都算完成；`h` 必须有效，构造时捕获它的
`id()`。`after_edge(e)` 在名为 `weave_edge` 的边触发时启动。只有边名称跨边界，C++ 在 weave 的
边表里解析它。这是边沿语义，不是锁存：等待建立之前的 fire 会丢失，要等下一次 fire。单次触发
时 C++ 把 `arg_ = 0` 夹到 1；需要计数条件时用 watch 包装类的 `after(n)`。边为 null 或无效时
记一条 error。

### SV 侧条件

无参 `new()` 构造 SV 侧条件（`kind_ = SHUTTLE_TRIG_SV`）。基类通过 `fire()` 手动释放；子类可以
覆写 `wait_ready()`，直接写设计需要的等待，例如 `repeat (3) @(posedge vif.clk);` 或
`@(vif.valid);`。`wait_ready()` 就是完整的扩展点：它按需运行在这一帧自己的投递进程里，不会预先
启动后台检查器，也不会为每条边加 DPI。`wait_release()` 让 `wait_ready()` 和手动释放竞争，并丢掉
输的一方；它只为 DPI 导出而公开，用户代码不要调用。

`fire()` 置位粘性的 `fired_` 标志，唤醒当前和以后等待这个对象的所有帧。它幂等，走正常投递；
它不是 `revoke()`，后者不投递，直接把帧结算掉。对内置触发器调用 `fire()` 会记一条 error，然后
什么都不做。`fired()` 报告 `fire()` 是否已经锁存；一旦为真，晚到的等待会立即返回。
`wait_release()` 让覆写等待和手动释放并行，所以 `fire()` 能及时放弃覆写中的等待，哪怕是原生
`@`。

`publish_id()` 在首次发布时分配并返回 SV 对象注册表 id。只有这个 id 跨 DPI 边界，对象和它的全部
状态都留在 SV 侧。`drop()` 移除对象的注册表项。之后创建的帧会等一个失效 id，并报告触发器失败；
已经在途的等待不受影响。丢弃是可选项，用来限制长运行期间的注册表大小。

### 共享与调度

触发器只推迟帧的后台开始；payload 拷贝和目标集合在发布时就固定。等待中的触发器不占住 topic 的
串行链，帧释放后才加入链。一个触发器可以供多个帧共享，每个帧独立等待同一个对象或条件；
`fire()` 会放行所有帧。

内置触发器（`after_delay`、`after_pub`、`after_edge`）由 C++/weave 求值。`new()` 及其子类属于
SV 侧条件，`fire()` 只对它们有效。watch 宏创建的对象也是 SV 侧条件。

## 接口边沿 watch 包装类

`@(posedge vif.clk)` 是过程代码，`always` 只能出现在模块或接口作用域里，所以包提供三个宏，生成
持有接口句柄并提供 `after(n)` 触发器工厂的包装类：

```systemverilog
`shuttle_edge_watch_class(uart_clk_watch, uart_if, clk)       // any change (both edges)
`shuttle_posedge_watch_class(uart_pos_watch, uart_if, clk)    // posedge
`shuttle_negedge_watch_class(uart_neg_watch, uart_if, clk)    // negedge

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

两个生成的类并排放在包或编译单元作用域里；触发器类先产出，因为包装类的 `after()` 要引用它。
`after(n)` 返回新的 `shuttle_trigger` 子类，它的 `wait_ready()` 执行 `repeat(n) @(...)`；
`n < 1` 夹到 1。计数是参数，不是类：一个包装类能服务所有计数，每个触发器都是独立条件，有自己的
`fire()` 和粘性标志。反复发布时把结果提出来（`shuttle_trigger t = w.after(3);`）；每次调用都会
分配一个触发器和注册表 id。

极性由宏名决定，永远不做运行时参数。门控（`@(posedge vif.clk iff vif.ready)`）和多信号条件要
自定义 `shuttle_trigger` 子类并覆写 `wait_ready()`。

原生 `@` 等待属于 weave 外阻塞：被撤销的帧会立即结算，绝不会再投递（分发在等待返回时会重新
检查目标的终态），但这次投递的 SV 进程会一直停到边沿或 `fire()` 到来。这与 SV 回调里的裸
`#delay` 是同一个边界。使用 `after(weave::sv::Edge)` 的 C++ 等待方，或者基于 `weave_edge` 的
SV 条件，拥有的是可取消的 `Edge::wait()`。

VCS 2018.09 把 `edge` 当作保留字（Verilog-AMS）；内部使用 `edge_name_`，用户给信号命名时要
避开这个词。这个版本的仿真器不支持类方法重载，所以 `after_edge` 和包装类的 `after(n)` 采用
不同名字。

## 失败

| 操作 | 结果 |
|---|---|
| `after_edge` 收到 null 或无效边 | 记 error；帧不会等待某条边。 |
| 对内置触发器调用 `fire()` | 记 error，触发器保持不变。 |
| 帧使用的触发器对象已被 `drop()` | 等待失效 id，报告触发器失败。 |
| 对 SV 侧触发器调用 `fire()` 或运行 `wait_ready()` | 正常投递，绝不撤销。 |

## 示例

```systemverilog
shuttle_publisher #(Txn) pub = new("uart0.tx");
shuttle_trigger d  = shuttle_trigger::after_delay(weave_us(2));
shuttle_trigger p  = shuttle_trigger::after_pub(other);
shuttle_trigger e  = shuttle_trigger::after_edge(weave_edge("clk"));
shuttle_trigger s  = new();              // SV-side manual trigger
shuttle_trigger w  = pos_w.after(3);     // three posedges of vif.clk

pub.publish_serial(tx, d);
pub.publish_ordered(tx, s);
pub.publish_unordered(tx, w);
s.fire();                                 // release now; sticky and idempotent
```
