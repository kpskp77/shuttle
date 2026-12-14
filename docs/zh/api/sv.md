# SystemVerilog API

编译 `sv/shuttle_pkg.sv`（放在 `weave_pkg.sv` 和 `simlog_pkg.sv` 之后），然后 `import shuttle_pkg::*;`。这里的常量与 C++ 枚举一一对应（`SHUTTLE_NOW_DEFER`、`SHUTTLE_CAP_BLOCKING`、`SHUTTLE_TRIG_DELAY` 等）。

## 声明消息

```systemverilog
class UartTx;
  logic [31:0] addr;
  logic [31:0] data;
  `shuttle_reflect_begin(UartTx)
    `shuttle_field(addr, shuttle_u32)
    `shuttle_field(data, shuttle_u32)
  `shuttle_reflect_end
endclass
```

reflect 宏会生成 `type_tag`、`pack`、`unpack` 和 codec 接口，字节布局与 C++ 逐字节一致。可用的 codec 辅助类有 `shuttle_u8/u16/u32/u64`、`shuttle_i8/i16/i32/i64`、`shuttle_f32/f64`、`shuttle_bool`、`shuttle_string`；继承用 `` `shuttle_base(Base) ``。手写 codec 时也要遵守同一套约定：用 `{>>{...}}` 流式打包，字符串带 32 位长度前缀。

## 发布

```systemverilog
shuttle_publisher #(UartTx) pub = new("uart0.tx");

shuttle_publication h0 = pub.publish_now(tx);                    // SHUTTLE_NOW_DEFER
shuttle_publication h1 = pub.publish_now(tx, SHUTTLE_NOW_SKIP);
shuttle_publication h2 = pub.publish_serial(tx);                 // trig = null：立即开始
shuttle_publication h3 = pub.publish_serial(tx, shuttle_trigger::after_delay(10_000));
shuttle_publication h4 = pub.publish_concurrent(tx, shuttle_trigger::after_edge(clk_edge));

pub.set_retained(1);
pub.reply(resp, req_meta);        // 应答方简写：回显 req_meta.corr_id
```

`publish_*` 失败时返回 `null`，原因看 `shuttle_c_last_error_()`；`serial` 和 `concurrent` 还会打一条 error 日志。

## 订阅

```systemverilog
class Monitor implements shuttle_sink;                 // blocking 入口
  virtual task invoke(input byte payload[], input shuttle_meta meta);
    UartTx tx = UartTx::unpack(payload);
  endtask
endclass

class FastMon implements shuttle_sink_nb;              // nonblocking 入口
  virtual function void invoke_nb(input byte payload[], input shuttle_meta meta);
  endfunction
endclass

Monitor mon = new;
FastMon fast = new;
shuttle_subscription sub  = shuttle_subscribe("uart0.tx", mon, UartTx::type_tag);
shuttle_subscription subn = shuttle_subscribe_nb("uart0.*", fast, UartTx::type_tag);
sub.unsubscribe();                // 幂等
```

## 等待与触发器

```systemverilog
h2.wait_done();                   // 阻塞本进程；timeout_fs = 0 表示一直等
h2.wait_done(1_000_000);          // 单位是飞秒
h2.done(); h2.subscriber_count(); h2.finished();
h2.skipped(); h2.deferred(); h2.retired();
h2.first_error();                 // "" = 无失败（SV 没有异常）

shuttle_trigger::after_delay(fs);        // 仿真延迟
shuttle_trigger::after_pub(h);           // 另一个 Publication 完成
weave_edge clk_edge = new("clk");        // weave 边沿，按名字（VCS 2018.09 不接受行内 new()）
shuttle_trigger::after_edge(clk_edge);
w.after(3);                              // 接口边沿等三次（见下）

shuttle_wait_topic("uart0.*");           // 调用时在途的帧
shuttle_wait_all();                      // 所有在途帧
shuttle_wait_all(1_000_000);             // 超时单位飞秒；0 = 一直等

shuttle_quiesce_topic("uart0.*");        // 等到没有匹配的帧
shuttle_quiesce_all();                   // 等到没有在途帧
shuttle_quiesce_all(1_000_000);          // 超时单位飞秒；0 = 一直等
```

批量等待和 `shuttle_revoke_topic` / `shuttle_revoke_all` 一样，都先取一份在途快照；之后发布的帧不在其中。结果通过 trace 报告，不返回失败列表；带超时的调用到期时会记录 timeout。在投递回调里调用 `shuttle_wait_all()` 是致命的，理由和 C++ 一样：快照包含正在投递的帧。`shuttle_wait_topic()` 只在 pattern 命中该帧时才致命。quiesce 任务遵守同一条自等待规则，也会把等待期间新发布的帧算进来；带超时的 quiesce 到期同样记录 timeout。

接口信号的边沿只能写在信号所在的地方，而类或包里没有 `always`。所以宏围绕一条边沿表达式生成两个类：一个持有 vif 的接口包装对象，以及它产生的触发器：

```systemverilog
`shuttle_edge_watch_class(uart_clk_watch, uart_if, clk)              // 双沿
`shuttle_posedge_watch_class(uart_pos_watch, uart_if, clk)          // 包或文件作用域
`shuttle_negedge_watch_class(uart_neg_watch, uart_if, clk)

uart_pos_watch w = new(vif);             // vif：包装对象持有的 `virtual uart_if`
pub.publish_serial(tx, w.after());       // 等一个上升沿
pub.publish_serial(tx, w.after(3));      // 等三个上升沿
uart_pos_watch w2 = new(vif2);           // 第二个接口实例：自己的包装对象
```

边沿极性由宏名决定，不是运行时参数。次数通过 `after(n)` 传入，所以一个包装对象可以服务任意次数；每次调用都返回自己的触发器，带自己的粘滞标志和 `fire()`。某一帧的提前放行，不会影响其他帧的条件。同一条件要反复使用时，把结果提到局部变量（`shuttle_trigger t = w.after(3);`）；每次调用都会分配一个触发器和一个注册 id。

不用宏时，这两个类各只有几行：包装对象持有 `virtual uart_if vif`，`after(n)` 负责创建触发器；生成的类 `_<CLASS>_trigger_` 继承 `shuttle_trigger`，持有同一个 vif 和次数，自己注册，并用 `repeat (count_) @(posedge vif_.clk)` 重载 `wait_ready()`。除了这条表达式，它不提及具体接口的名字，所以包里写不出的只有这条边沿表达式本身。需要加门控（`@(posedge vif_.clk iff vif_.ready)`）或组合多个信号时，就写一个重载 `wait_ready()` 的 `shuttle_trigger` 子类，见下一节。

帧与帧之间同样什么都不跑：边沿由需要它的那一帧在自己的投递进程里按需求值。没有检查进程，没有逐边沿穿过边界的 DPI，没人等的时候也不会留下任何待命的东西。

与普通 `weave_edge` 有一处不同：原生 `@` 是 weave 看不见的等待。被撤销的帧会立刻结算、永不投递，但那个投递单元会停在边沿（或一次 `fire()`）上，直到它到来。若同一条信号也以 `weave_edge` 发布，`after_edge(e)` 用的是 `Edge::wait()`，撤销能在原地取消那次等待。

## 写在 SV 里的触发条件

框架没有内置的条件——一次握手、一台状态机、几个信号的组合——都可以写成 `shuttle_trigger` 子类：重载 `wait_ready()`，写出设计需要的等待，再用这个对象发布。构造出来的对象本身就是 SV 侧条件，不需要工厂来绑定它。

```systemverilog
class UartReadyTrigger extends shuttle_trigger;
  virtual uart_if vif;
  function new(virtual uart_if v);
    vif = v;
  endfunction
  virtual task wait_ready();               // 按需求值，跑在该帧自己的投递进程里
    @(posedge vif.clk iff vif.ready);
  endtask
endclass

UartReadyTrigger     t = new(vif);                   // 构造出来 kind 就是 SHUTTLE_TRIG_SV
shuttle_publication  h = pub.publish_serial(tx, t);  // 此刻快照，条件成立后投递
if (abort) t.fire();                                // 手动提前放行：立刻投递
t.fired();                                           // 提前放行，帧已投递
```

没有帧等待时什么都不跑，所以一条设计上的条件每帧只付一次 DPI 过界费，中间不再付费，也不会先起一个进程待命。id 在第一次发布时分配，子类不需要自己注册任何东西。共享属于对象：用同一个触发器发布的多帧各自进入自己的 `wait_ready()`，一次 `fire()` 全部放行（粘滞，所以之后新建的帧也不再等待）。裸的 `shuttle_trigger` 没有别的条件，只有那次放行：

```systemverilog
shuttle_trigger gate = new();   // 除了那次放行没有别的条件
shuttle_publication h1 = pub.publish_serial(a, gate);
shuttle_publication h2 = pub.publish_serial(b, gate);   // 两帧都延后，共用一个条件
gate.fire();                                            // 两帧都投递
```

`fire()` 的含义是**条件成立**，所以被放行的帧正常投递，之后新建的帧直接跳过等待。`h.revoke()` 是另一个动词：它让目标结算但不投递，也不碰共享同一触发器的其他帧。用裸 `@` 重载出的等待对 weave 不可见：被撤销的帧仍然立刻结算、永不投递，但那个回调进程会一直停到条件成立或 `fire()` 为止（这和回调里裸 `#delay` 已有的边界一样）。长时间运行后，可以用 `drop()` 删除对象在注册表里的条目；之后再拿它发布会失败，而不是进入等待。

## 撤销一帧

撤销通过框架自己掌握的等待点进入 SV 回调：对一帧还在途的发布调用 `wait_done()` 会立刻返回 `SHUTTLE_WAIT_CANCELLED`，同一回调里后面的每个 `wait_done()` 也都继续带着这次取消。卡在普通 `#delay` 或 SV event 的 `@` 上的回调没法打断，撤销只能等它返回，目标仍记 `revoked`（`shuttle_serve` 的适配器会丢掉撤销之后才计算出的回执，被撤销的请求永远不会被回答；结算规则见[概念](../concepts.md#撤销一帧的语义)）。

```systemverilog
class Mon implements shuttle_cleanup_sink;             // blocking 入口 + 清理钩子
  shuttle_publication gate;                           // 这个回调等的另一帧
  virtual task invoke(input byte payload[], input shuttle_meta meta);
    UartTx tx = UartTx::unpack(payload);
    gate.wait_done();                                 // 该帧被撤销时这次等待被取消
    // ...
  endtask
  virtual function void cleanup(input byte payload[], input shuttle_meta meta);
    // 在撤销方进程里跑、在取消之前跑：不许消耗时间，必须幂等
  endfunction
endclass

shuttle_subscription sub = shuttle_subscribe_with_cleanup("uart0.tx", mon, UartTx::type_tag);
h2.revoke();  h2.revoked();  h2.revoke_requested();
shuttle_revoke_topic("uart0.*");  shuttle_revoke_all();
```

从不等待任何东西的回调会照常跑完，帧确实到了；而在 `#delay` 里应答的服务仍会被记成 `revoked`，它算出的回执会被扣下。

## Mailbox

```systemverilog
shuttle_mailbox mb = new("dev.resp", Resp::type_tag, 16,
                         SHUTTLE_OVERFLOW_DROP_OLDEST);
bit ok; shuttle_mailbox_item item;
mb.recv(ok, item);                 // 阻塞；第三个实参是 timeout_fs（0 = 一直等）
mb.recv(ok, item, weave_us(1));    // 1 µs 的界，用 weave_us 拼
if (mb.try_recv(item)) use(item.value, item.meta);   // 非阻塞
mb.size(); mb.received(); mb.overflowed(); mb.closed(); mb.close();
```

每收到一帧，就交出一个 `shuttle_mailbox_item`：`value` 是编码后的载荷字节，`meta` 是这一帧的元数据。它对应 C++ 的 `MailboxItem<T>`：C++ 在 `value` 里放解码好的 `T`，SV 的字节 mailbox 只保留原始字节。要直接拿到类型化对象，用 `shuttle_ref_mailbox #(T)`：它的 `recv` / `try_recv` 交出 `shuttle_ref_mailbox_item #(T)`，`value` 就是解析后的句柄。

第二个实参同样必填：`"*"` 收所有类型，`Resp::type_tag` 只收 `Resp`，空 tag 直接报错。

## 请求 / 应答

```systemverilog
class Doubler implements shuttle_responder_nb #(Req, Resp);
  virtual function Resp respond_nb(input Req req, input shuttle_meta meta);
    return ...;
  endfunction
endclass

Doubler doubler = new;
shuttle_serve #(Req, Resp) svc = shuttle_serve #(Req, Resp)::nonblocking(
    "dev.req", "dev.resp", doubler);     // ::nonblocking 在调用方栈上跑 respond_nb

// blocking 形态从 task 里应答，因此可以先消耗仿真时间；回执仍是回调的返回值，只是从后台链上到达。
class SlowDoubler implements shuttle_responder #(Req, Resp);
  virtual task respond(input Req req, input shuttle_meta meta, output Resp resp);
    #(10ns);
    resp = ...;
  endtask
endclass

shuttle_serve #(Req, Resp) slow = shuttle_serve #(Req, Resp)::blocking(
    "dev.slow.req", "dev.slow.resp", new SlowDoubler);

// ::with_cleanup 的钩子在撤销时、释放 responder 之前执行；handler 实现
// shuttle_cleanup_responder（respond 加 cleanup），钩子拿到的就是 respond 收到的那份解码后的请求。
class GuardedDoubler implements shuttle_cleanup_responder #(Req, Resp);
  virtual task respond(input Req req, input shuttle_meta meta, output Resp resp);
    resp = ...;
  endtask
  virtual function void cleanup(input Req req, input shuttle_meta meta);
    // 释放 respond 占用的资源；在撤销方进程里、cancel 之前执行
  endfunction
endclass

shuttle_serve #(Req, Resp) guarded = shuttle_serve #(Req, Resp)::with_cleanup(
    "dev.guard.req", "dev.guard.resp", new GuardedDoubler);

shuttle_requester #(Req, Resp) client = new("dev.req", "dev.resp");
shuttle_call #(Resp) call = client.send_serial(req);   // 也有 send_now / send_concurrent
Resp out[$];
call.wait_all(out, weave_us(1));         // 还有 wait_for(n, out, timeout_fs)、recv(...)
call.cancel();                           // 不再接收回执
call.revoke();                           // 一并撤销请求帧
call.corr_id(); call.publication(); call.cancelled();
client.inflight(); client.stale_responses(); client.last_error();
```

## 对象引用

codec 子集是**跨语言**的约束：SV 和 C++ 的类型系统不同，跨边界的消息只能带两边都能编码的字段。这是必须接受的限制，换一种设计也绕不开。语言内部本来不该有这层限制，可一个带队列、嵌套句柄或 interface 的 SV 类确实没法编码成值消息。**对象引用**补上这个缺口：对象留在 SV 侧，帧里只带一个 4 字节的内部 id（tag 默认 `$typename(T)`）。于是这个 topic 和普通 topic 一样工作：名字与类型匹配、retained 重放、trigger、顺序语义全都不变。跨语言的另一端也可以把它当不透明数据转发，只有持有对象的一侧才解析 id。

对应的封装有 `shuttle_ref_publisher #(T)`、`shuttle_ref_subscription #(T)`（提供 `::blocking` / `::with_cleanup` / `::nonblocking` 工厂，配 `shuttle_ref_sink` / `shuttle_ref_cleanup_sink` / `shuttle_ref_sink_nb`）和 `shuttle_ref_mailbox #(T)`（`recv` / `try_recv` 交出 `shuttle_ref_mailbox_item #(T)`）。它们的 `type_tag` 都可以省略，默认取 `$typename(T)`。值消息里要捎带引用，用 `typedef shuttle_ref_codec #(T) alias;` 加 `` `shuttle_field(f, alias) ``。生命周期只有 `free(obj)` 和 `clear()` 两个动词；id 单调递增，绝不复用。

## 该选哪个原语

| 你想要 | 用 |
|---|---|
| 立即投递，跑在调用者栈上，绝不挂起 | `publish_now` + nonblocking 订阅者 |
| 混合订阅者的有序投递 | `publish_serial` |
| 并行投递，慢订阅者不拖累别人 | `publish_concurrent` |
| 条件满足后再投递 | 任一后台方式 + `Trigger` |
| 在进程里等到 N 帧 | `Mailbox` |
| 带超时的问答 | `Requester` + `serve` |
| 迟到者也能拿到最新值 | retained topic |
| 旁观一个 topic，不关心类型 | `subscribe_bytes`，或 SV 的 `"*"`（订阅和邮箱都行） |
