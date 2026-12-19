# 延迟触发 {#triggers}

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

| 成员 | 挂起 | 契约 |
|---|---|---|
| `shuttle_trigger::none()` | 否 | 立即触发器（`kind = SHUTTLE_TRIG_NONE`）；帧马上开始。 |
| `after_delay(fs)` | 否（分发时等待） | 经过 `fs` 飞秒仿真时间后开始。 |
| `after_pub(h)` | 否（分发时等待） | 发布 `h` 完成后开始（成功或失败都算完成）。`h` 必须有效；构造时捕获 `id()`。 |
| `after_edge(e)` | 否（分发时等边） | 名为 `weave_edge` 的边触发后开始。只有边名称跨边界，C++ 在 weave 的边表里解析它。这是边沿语义，不是锁存：等待建立之前的 fire 会丢失，要等下一次 fire。单次 fire 时 C++ 会把 `arg_ = 0` 夹到 1；需要计数条件时用 watch 包装类的 `after(n)`。边为 null 或无效时记 error。 |
| `new()`（无参） | 否 | **SV 侧条件**（默认 `kind_ = SHUTTLE_TRIG_SV`），基类实现是经 `fire()` 手动释放。子类可以覆写 `wait_ready()`。 |
| `wait_ready()` | 是（在帧的投递进程里） | SV 侧条件的完整扩展点：直接写设计需要的等待（`repeat (3) @(posedge vif.clk);`、`@(vif.valid);`）。它按需运行在这一帧自己的投递进程里；不会预先启动后台检查器，也不会为每条边加 DPI。 |
| `wait_release()` | 是 | 内部/为导出而公开：让 `wait_ready()` 和手动释放竞争，并丢掉输的一方。用户代码不要调用。 |
| `fire()` | 否 | SV 侧触发器的手动释放：置位粘性的 `fired_` 标志，唤醒当前和以后等待这个对象的所有帧。幂等。对内置触发器（delay/pub/edge）调用会记 error 并什么都不做。走正常投递，不撤销。 |
| `fired()` | 否 | `fire()` 是否已经锁存这个触发器；一旦为真，晚到的等待会立即返回。 |
| `drop()` | 否 | 移除这个对象的注册表项。之后创建的帧会等一个失效 id，并报告触发器失败；已经在途的等待不受影响。可选用，用来限制长运行期间的注册表大小。 |
| `publish_id()` | 否 | 内部/公开访问器：首次发布时分配并返回 SV 对象注册表 id。只有 id 跨 DPI 边界，对象及其全部状态都留在 SV 侧。 |

- **SV 侧条件与 `fire()`。** 默认构造的 `shuttle_trigger` 或者它的子类把等待放在 SV 侧；只有注册表 id 放在 `arg_` 里。`fire()` 表示“条件现在成立”，走正常投递；它不是 `revoke()`（后者不投递，直接把帧结算掉）。`wait_release()` 让覆写的等待和手动释放并行等待，所以 `fire()` 能及时放弃覆写中的等待（哪怕是原生 `@`）。
- **内置与 SV 侧。** `after_delay`、`after_pub` 和 `after_edge` 是由 C++/weave 求值的内置类型；`new()`/子类属于 SV 侧类型。`fire()` 只对 SV 侧类型有效。watch 宏创建的 `shuttle_trigger` 对象也是 SV 侧条件。
- **先取快照。** 与 C++ 相同，触发器只推迟帧的后台开始；payload 拷贝和目标集合在发布时就固定。等待中的触发器不占住 topic 串行链，帧释放后才加入链。一个触发器可以被多个帧共享，每个帧独立等待同一个对象/条件；`fire()` 放行所有帧。

## 接口边沿 watch 包装类

`@(posedge vif.clk)` 是过程代码，`always` 只能出现在模块或接口作用域里，因此包提供三个宏，生成持有接口句柄并提供 `after(n)` 触发器工厂的包装类：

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

- 两个生成的类并排放在包或编译单元作用域里；触发器类先产出，因为包装类的 `after()` 要引用它。
- `after(n)` 返回一个新的 `shuttle_trigger` 子类，它的 `wait_ready()` 执行 `repeat(n) @(...)`；`n < 1` 夹到 1。计数是参数，不是类：一个包装类能服务所有计数，每个触发器都是独立条件，有自己的 `fire()` 和粘性标志。反复发布时把结果提出来（`shuttle_trigger t = w.after(3);`）；每次调用都会分配一个触发器和注册表 id。
- 极性由宏名决定，永远不做运行时参数。门控（`@(posedge vif.clk iff vif.ready)`）和多信号条件要自定义 `shuttle_trigger` 子类并覆写 `wait_ready()`。
- **原生等待的撤销边界。** 原生 `@` 等待处于 weave 外阻塞：它不是阻塞点，取消也无处落地。被撤销的帧会立即结算，绝不会再投递（分发在等待返回时会重新检查目标的终态），但这次投递的 SV 进程会一直停到边沿（或 `fire()`）到来。这与 SV 回调里的裸 `#delay` 是同一个边界。使用 `after(weave::sv::Edge)` 的 C++ 等待方，或者基于 `weave_edge` 的 SV 条件，拥有的是可取消的 `Edge::wait()`。
- VCS 2018.09 把 `edge` 当作保留字（Verilog-AMS）；内部使用 `edge_name_`，用户给信号命名时要避开这个词。这个版本的仿真器不支持类方法重载，所以 `after_edge` 和包装类的 `after(n)` 采用不同名字。

## 触发器示例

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
