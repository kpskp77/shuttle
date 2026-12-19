# 常见任务

这里按场景给出完整做法。示例保留初始化、清理和失败路径，可以直接放进组件或 testbench。完整签名见 [C++](api/cpp.md) 和 [SystemVerilog](api/sv.md) 参考页，投递规则见[概念](concepts.md)。

## 跨语言边界

C++ test driver 向 SV monitor 发一笔事务。两边字段顺序相同，类型标签也相同。

C++ 侧：

```cpp
#include <cstdint>
#include <shuttle/shuttle.hpp>
#include <weave/weave.hpp>

struct UartTx {
  std::uint32_t addr;
  std::uint32_t data;
};
SHUTTLE_REFLECT(UartTx, addr, data)

void drive_uart() {
  shuttle::Publisher<UartTx> pub("uart0.tx");
  auto h = pub.publish_serial(UartTx{0x10, 0xA5});
  h.result();  // 等所有匹配的订阅者结束，包括 SV monitor
}
```

SV 侧：

```systemverilog
package uart_msgs;
  import shuttle_pkg::*;

  class UartTx;
    int unsigned addr;
    int unsigned data;
    `shuttle_reflect_begin(UartTx)
      `shuttle_field(addr, shuttle_u32)
      `shuttle_field(data, shuttle_u32)
    `shuttle_reflect_end
  endclass
endpackage

module uart_monitor;
  timeunit 1ns; timeprecision 1ps;
  import shuttle_pkg::*;
  import uart_msgs::*;

  class UartMon implements shuttle_sink;
    int unsigned count = 0;
    UartTx last;

    virtual task invoke(input byte payload[], input shuttle_meta meta);
      last = UartTx::unpack(payload);
      count++;
      $display("uart0.tx seq=%0d addr=0x%08h data=0x%08h",
               meta.topic_seq, last.addr, last.data);
    endtask
  endclass

  task automatic run();
    UartMon mon = new();
    shuttle_subscription sub =
        shuttle_subscribe("uart0.tx", mon, UartTx::type_tag);
    if (sub == null) $fatal(1, "%s", shuttle_c_last_error_());

    wait (mon.count == 1);
    sub.unsubscribe();
  endtask
endmodule
```

依次编译 `weave_pkg.sv`、`simlog_pkg.sv`、`sv/shuttle/shuttle_pkg.sv`，再编译消息 package 和 monitor module。先启动 monitor，再让 C++ driver 发布；如果先发布，monitor 不在这一帧的订阅者快照里。字段顺序必须一致，类型标签都用 `UartTx`。`shuttle_u32` 是 32 位线上值的 SV 字段 codec。

## 从 SV testbench 驱动 C++ scoreboard

SV 激励进程向 C++ 检查器发一组帧。publisher 每帧都等完成再继续，循环结束时 scoreboard 已经收到整组数据。

SV 侧沿用上一节的 `UartTx`：

```systemverilog
task automatic send_burst(shuttle_publisher #(UartTx) pub);
  UartTx tx = new();
  for (int unsigned i = 0; i < 4; i++) begin
    tx.addr = i;
    tx.data = i + 1;
    shuttle_publication h = pub.publish_serial(tx);
    h.wait_done();
  end
endtask

task automatic run_stimulus();
  shuttle_publisher #(UartTx) pub = new("soc.tx");
  send_burst(pub);
endtask
```

C++ 侧：

```cpp
std::size_t received = 0;
std::size_t errors = 0;
auto scoreboard = shuttle::subscribe<UartTx>(
    "soc.tx", [&](const UartTx& tx, const shuttle::Meta&) {
      ++received;
      if (tx.data != tx.addr + 1)
        ++errors;
    });

// 在这里运行 SV 激励，然后检查整组结果。
shuttle::quiesce_topic("soc.tx", 1_ms);
if (received != 4 || errors != 0)
  throw std::runtime_error("scoreboard mismatch");
scoreboard.unsubscribe();
```

`publish_serial` 让同一 publisher 的帧在 topic 上按 FIFO 投递。如果慢日志订阅者和快检查器互不依赖，改用 `publish_ordered` 发布，每个订阅者各有一条链，日志就不会拖住检查器。只有在顺序和重叠都无所谓时，才用 `publish_unordered`。

## 用有界 mailbox 接住突发

设备一次发出的帧可能多于消费者一轮排空的数量。有界 mailbox 只保留最近 8 帧，并记录溢出的数量，队列不会无限增长。

C++ 侧：

```cpp
struct Sample {
  std::uint32_t ch;
  std::uint32_t data;
};
SHUTTLE_REFLECT(Sample, ch, data)

void receive_burst() {
  auto box = shuttle::mailbox<Sample>(
      "adc.rx", shuttle::SubOptions{8, shuttle::OverflowPolicy::drop_newest});
  shuttle::Publisher<Sample> pub("adc.rx");

  for (std::uint32_t i = 0; i < 20; ++i)
    pub.publish_now(Sample{0, i}, shuttle::NowPolicy::skip);

  std::uint32_t drained = 0;
  while (auto item = box.try_recv()) {
    if (item->value.data != drained)
      throw std::runtime_error("unexpected mailbox order");
    ++drained;
  }
  if (drained != 8 || box.received() != 8 || box.overflowed() != 12)
    throw std::runtime_error("mailbox accounting mismatch");

  box.close();  // 已入队的帧仍可读，之后的帧不再接收
}
```

SV 侧，消息结构相同：

```systemverilog
shuttle_mailbox #(Sample) box =
    new("adc.rx", 8, SHUTTLE_OVERFLOW_DROP_NEWEST);
shuttle_publisher #(Sample) pub = new("adc.rx");
Sample sample = new();
shuttle_mailbox_item #(Sample) item;

for (int unsigned i = 0; i < 20; i++) begin
  sample.ch = 0;
  sample.data = i;
  void'(pub.publish_now(sample, SHUTTLE_NOW_SKIP));
end

while (box.try_recv(item)) begin
  // 使用 item.value 和 item.meta
end
$display("received=%0d overflowed=%0d", box.received(), box.overflowed());
box.close();
```

mailbox 注册的是 nonblocking 订阅者，所以 `publish_now` 在调用者栈上直接把帧放进队列。`drop_oldest` 和 `drop_newest` 用 `received()` 记录接收入队的次数，用 `overflowed()` 记录挤出队列的次数；`reject` 把溢出变成投递失败。消费端用 `recv(timeout)` 等下一帧，超时不会丢帧；突发已经排在队列里时，用 `try_recv()` 循环排空。

## 带超时与复位地读一个寄存器值

C++ test driver 向设备模型查询寄存器。一个应答方负责回复；没有应答时 1 ms 后返回，复位则撤销请求。

C++ 应答方和请求方：

```cpp
struct RegReq {
  std::uint32_t addr;
};
struct RegResp {
  std::uint32_t status;
  std::uint32_t value;
};
SHUTTLE_REFLECT(RegReq, addr)
SHUTTLE_REFLECT(RegResp, status, value)

void read_register() {
  auto responder = shuttle::serve<RegReq, RegResp>(
      "reg.req", "reg.resp", [](const RegReq& req, const shuttle::Meta&) {
        RegResp resp{};
        resp.status = (req.addr < 0x100) ? 0 : 1;
        resp.value = (resp.status == 0) ? 0x1000 + req.addr : 0;
        return resp;
      });

  shuttle::Requester<RegReq, RegResp> client("reg.req", "reg.resp");
  auto call = client.send_serial(RegReq{0x04});
  auto replies = call.wait_all(1_ms);

  if (replies.empty()) {
    // 放弃这台设备：结算在途请求，并运行清理钩子。
    call.revoke();
    return;
  }
  if (replies.front().status != 0 || replies.front().value != 0x1004)
    throw std::runtime_error("unexpected register value");

  // 又发了一笔请求，它挂在延时 trigger 上，此时设备复位：
  auto pending = client.send_serial(RegReq{0x08}, shuttle::after(10_ms));
  shuttle::revoke_topic("reg.*");
  pending.publication().wait(1_ms);
}
```

SV 应答方就是一个普通 sink：它持有应答 publisher，在回调里调用 `reply()`：

```systemverilog
class RegBlock implements shuttle_sink;
  local shuttle_publisher #(RegResp) pub_;

  function new(string resp_topic);
    pub_ = new(resp_topic);
  endfunction

  virtual task invoke(input byte payload[], input shuttle_meta meta);
    RegReq req = RegReq::unpack(payload);
    RegResp resp = new();
    #(10ns);
    resp.status = (req.addr < 32'h100) ? 0 : 1;
    resp.value = (resp.status == 0) ? 32'h1000 + req.addr : 0;
    void'(pub_.reply(resp, meta));  // 带回 meta.corr_id；请求已撤销时扣下应答
  endtask
endclass

task automatic query_device();
  shuttle_subscription svc = shuttle_subscribe(
      "reg.req", new RegBlock("reg.resp"), RegReq::type_tag);
  if (svc == null) $fatal(1, "%s", shuttle_c_last_error_());

  shuttle_requester #(RegReq, RegResp) rq = new("reg.req", "reg.resp");
  if (!rq.valid()) $fatal(1, "%s", rq.last_error());
  RegReq req = new();
  req.addr = 32'h04;
  shuttle_call #(RegResp) call = rq.send_serial(req);
  RegResp replies[$];
  call.wait_all(replies, weave_us(1));
  if (replies.size() == 0) begin
    call.revoke();  // 结束请求，同时取消这次 call
  end
endtask
```

`wait_all` 按请求帧的目标数等应答，每个目标一个。如果请求 topic 上还有只旁观的订阅者，改用 `wait_for(<应答方数量>, timeout)`。`call.cancel()` 只放弃等待方，之后到达的应答记为 stale；`call.revoke()` 还会结算请求帧并运行清理钩子。requester 不会隐式取消。SV 侧只有 `shuttle_publisher::reply()` 这一个应答入口；请求已撤销时，broker 会扣下应答。

## 让晚创建的订阅者拿到配置

配置在初始化时发布一次，之后创建的组件仍要读到它。retained 让 broker 在注册时重放最新一帧。

C++ 侧：

```cpp
struct Config {
  std::uint32_t base;
  std::uint32_t stride;
};
SHUTTLE_REFLECT(Config, base, stride)

void configure() {
  shuttle::Publisher<Config> pub("soc.config");
  pub.set_retained(true);
  pub.publish_serial(Config{0x1000, 4}).wait();

  // 发布之后才创建的组件仍能拿到 base 和 stride。
  Config seen{};
  auto late = shuttle::subscribe<Config>(
      "soc.config", shuttle::nb([&](const Config& cfg, const shuttle::Meta&) {
        seen = cfg;
      }));
  if (seen.base != 0x1000 || seen.stride != 4)
    throw std::runtime_error("retained configuration was not replayed");
}
```

SV 侧用 nonblocking sink，让重放在 `shuttle_subscribe_nb` 内完成：

```systemverilog
class ConfigSink implements shuttle_sink_nb;
  Config last;
  virtual function void invoke_nb(input byte payload[], input shuttle_meta meta);
    last = Config::unpack(payload);
  endfunction
endclass

task automatic read_config();
  shuttle_publisher #(Config) pub = new("soc.config");
  Config cfg = new();
  cfg.base = 32'h1000;
  cfg.stride = 4;
  pub.set_retained(1);
  pub.publish_serial(cfg).wait_done();

  ConfigSink sink = new();
  shuttle_subscription sub =
      shuttle_subscribe_nb("soc.config", sink, Config::type_tag);
  if (sub == null) $fatal(1, "%s", shuttle_c_last_error_());
  if (sink.last == null || sink.last.base != 32'h1000)
    $fatal(1, "retained configuration was not replayed");
endtask
```

retained 每个具体 topic 只锁存一帧；再发布一帧就替换，调用 `set_retained(false)` 会清掉锁存。它不保存历史，也不会重放多帧。nonblocking 入口和 C++ 订阅者在注册时同步收到重放；SV blocking 入口通过后台回调收到重放。

## 等时钟边沿或手动放行后再发激励

复位序列结束后，下一笔事务才能开始。trigger 在发布调用时固定帧和订阅者快照，条件成立后再启动回调。

C++ 侧等 SV 触发的命名边沿：

```cpp
weave::sv::Edge reset_done("soc.reset_done");
shuttle::Publisher<UartTx> pub("uart0.tx");

auto h = pub.publish_serial(UartTx{0x20, 0x55}, shuttle::after(reset_done));
// 快照现在就固定，reset_done 触发后回调才启动。
h.result();
```

手动放行可能与条件竞争时，把它放进 `Gate`：

```cpp
shuttle::Gate start(shuttle::after(2_us));
auto timed = pub.publish_serial(UartTx{0x21, 0x66}, start.trigger());
start.fire();  // 立即放行，不再等 2 us 条件
timed.result();
```

SV 侧在 testbench 里触发命名边沿：

```systemverilog
task automatic send_after_reset();
  shuttle_publisher #(UartTx) pub = new("uart0.tx");
  weave_edge reset_done = new("soc.reset_done");
  UartTx tx = new();
  tx.addr = 32'h20;
  tx.data = 32'h55;

  shuttle_publication h = pub.publish_serial(
      tx, shuttle_trigger::after_edge(reset_done));
  // ... 复位序列 ...
  reset_done.fire();
  h.wait_done();
endtask
```

`shuttle_trigger start = new();` 是 SV 手动 trigger，`start.fire()` 放行用它发布的帧。要等 RTL 时钟边沿，用 `` `shuttle_posedge_watch_class `` 生成 wrapper，再以 `watch.after(3)` 发布；等待按需进入这一帧自己的投递进程。边沿不锁存：先挂等待再触发；如果早到的放行必须记住，就用 `Gate` 或手动 trigger。

## 复位时取消在途工作

复位要停下一个正在等内容事件的设备模型，并释放它占用的资源。订阅者注册清理钩子，复位时再撤销在途帧。

C++ 侧：

```cpp
struct Job {
  std::uint32_t id;
};
SHUTTLE_REFLECT(Job, id)

void reset_device() {
  weave::Event busy;
  bool entered = false;
  int released = 0;

  auto sub = shuttle::subscribe_with_cleanup<Job>(
      "dev.job",
      [&](const Job&, const shuttle::Meta&) {
        entered = true;
        try {
          busy.wait();  // weave 内阻塞点；复位在这里取消
        } catch (const weave::CancelledError&) {
          throw;
        }
      },
      [&](const Job& job, const shuttle::Meta&) {
        ++released;  // 释放已占资源，不许阻塞
      });

  shuttle::Publisher<Job> pub("dev.job");
  auto h = pub.publish_serial(Job{7});
  while (!entered)
    weave::sleep(1_us);  // 让回调走到 busy.wait()

  // 拉复位：撤销设备前缀下所有在途帧。
  if (shuttle::revoke_topic("dev.*") != 1)
    throw std::runtime_error("the active job was not revoked");
  h.wait(1_ms);
  if (h.revoked() != 1 || released != 1)
    throw std::runtime_error("revoke did not settle the target and run cleanup");
}
```

SV 侧用 cleanup sink：

```systemverilog
class JobWatch implements shuttle_cleanup_sink;
  int cleaned = 0;

  virtual task invoke(input byte payload[], input shuttle_meta meta);
    started++;
    #(10ns);  // weave 外工作：回调可以跑完这段延时，目标仍记 revoked
  endtask

  virtual function void cleanup(input byte payload[], input shuttle_meta meta);
    cleaned++;
  endfunction
endclass

task automatic reset_job();
  JobWatch watch = new();
  shuttle_subscription sub =
      shuttle_subscribe_with_cleanup("dev.job", watch, Job::type_tag);
  if (sub == null) $fatal(1, "%s", shuttle_c_last_error_());

  shuttle_publisher #(Job) pub = new("dev.job");
  Job job = new();
  job.id = 7;
  shuttle_publication h = pub.publish_serial(job);
  while (watch.started == 0) #(1ns);

  if (shuttle_revoke_topic("dev.*") != 1)
    $fatal(1, "the active job was not revoked");
  h.wait_done();
  if (h.revoked() != 1 || watch.cleaned != 1)
    $fatal(1, "revoke did not settle the target and run cleanup");
  sub.unsubscribe();
endtask
```

`cleanup()` 在撤销调用里同步运行，位置在取消之前，不能阻塞。回调停在 weave 外阻塞时，那段延时仍可能跑完，但目标结算为 `revoked`；之后算出的应答也会被扣下。`Publication::revoke()` 管一帧，`revoke_topic` 和 `revoke_all` 管调用时仍在途的集合，不碰之后发布的帧和 retained 值。

## 排查挂死和计数器不一致

先用带超时的等待，并保留发布句柄。帧迟迟不结束时，比较已完成的目标数和发布时快照的目标数。

```cpp
shuttle::Publisher<UartTx> pub("uart0.tx");
auto h = pub.publish_serial(UartTx{0x30, 0x01});

if (!h.wait(5_ms)) {
  std::printf("still active: finished=%zu subscribers=%zu deferred=%zu\n",
              h.finished(), h.subscriber_count(), h.deferred());
}

if (!shuttle::quiesce_topic("uart0.*", 5_ms)) {
  if (auto info = shuttle::broker::topic_info("uart0.tx")) {
    std::printf("published=%llu delivered=%llu dropped=%llu "
                "retired=%llu skipped=%llu failed=%llu revoked=%llu\n",
                static_cast<unsigned long long>(info->published),
                static_cast<unsigned long long>(info->delivered),
                static_cast<unsigned long long>(info->dropped),
                static_cast<unsigned long long>(info->retired),
                static_cast<unsigned long long>(info->skipped),
                static_cast<unsigned long long>(info->failed),
                static_cast<unsigned long long>(info->revoked));
  }
}
```

topic 和订阅者两级都满足 `dropped = retired + skipped + failed + revoked`。`deferred` 统计 `publish_now` 交给后台链的 blocking 目标，不算丢帧。常见挂死是回调在自己的 topic 上发布，又等这一帧完成：`serial` 和 `ordered` 共用 topic 链，新帧根本起不来。shuttle 在等待处诊断，经 `weave::fatal` 结束运行。转发时不要等待，或者把往返放到另一个 topic，或者在帧不该加入链时用 `publish_unordered`。还要确认 SV 进程等的投递目标确实在发布快照里，而不是发布之后才注册。
