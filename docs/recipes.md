# Recipes

End-to-end tasks on a running broker. Each recipe keeps the setup and teardown around the call so
you can copy it into a component or testbench. Signatures are in the
[C++](api/cpp.md) and [SystemVerilog](api/sv.md) references; delivery rules are in
[Concepts](concepts.md).

## Cross the language boundary

A C++ test driver sends one transaction to an SV monitor. Both sides use the same field order and
the same type tag.

C++ side:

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
  h.result();  // waits for every matching subscriber, including the SV monitor
}
```

SV side:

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

Compile `weave_pkg.sv`, `simlog_pkg.sv`, `sv/shuttle/shuttle_pkg.sv`, then the message package and
monitor module. Start the monitor before the C++ driver publishes; publishing first would leave the
monitor outside the frame's subscriber snapshot. The fields must stay in the same order and use the
same type tag (`UartTx`); `shuttle_u32` is the SV field codec for the 32-bit wire value.

## Drive a scoreboard from an SV testbench

An SV stimulus process sends a burst to a C++ checker. The publisher waits on each frame before
moving on, so the scoreboard has received the whole burst when the loop ends.

SV side, reusing `UartTx` from the previous recipe:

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

C++ side:

```cpp
std::size_t received = 0;
std::size_t errors = 0;
auto scoreboard = shuttle::subscribe<UartTx>(
    "soc.tx", [&](const UartTx& tx, const shuttle::Meta&) {
      ++received;
      if (tx.data != tx.addr + 1)
        ++errors;
    });

// Run the SV stimulus here, then check the end-of-burst result.
shuttle::quiesce_topic("soc.tx", 1_ms);
if (received != 4 || errors != 0)
  throw std::runtime_error("scoreboard mismatch");
scoreboard.unsubscribe();
```

`publish_serial` keeps each publisher's frames in FIFO order on the topic. If one subscriber is a
slow logger and another is a fast checker that may run independently, publish with
`publish_ordered`; each subscriber then gets its own chain, so the logger cannot delay the checker.
Use `publish_unordered` only when neither order nor overlap matters.

## Buffer a burst in a bounded mailbox

A device can emit more frames than the consumer drains in one burst. A bounded mailbox keeps the
last 8 frames and reports how many overflowed instead of growing without bound.

C++ side:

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

  box.close();  // queued frames stay readable; later frames are not accepted
}
```

SV side, using the same message shape:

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
  // consume item.value and item.meta
end
$display("received=%0d overflowed=%0d", box.received(), box.overflowed());
box.close();
```

A mailbox registers a nonblocking subscriber, so `publish_now` fills the queue on the caller's
stack. `drop_oldest` and `drop_newest` count acceptances in `received()` and evictions in
`overflowed()`; `reject` turns overflow into a delivery failure instead. On the consuming side,
`recv(timeout)` waits for the next frame and returns a timeout result without losing it; use a
drain loop with `try_recv()` when the burst is already queued.

## Ask for a register value with timeout and reset

The C++ test driver asks a device model for a register value. One responder answers; a missing
answer returns after 1 ms, and a reset revokes the request.

C++ responder and requester:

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
    // Give up on this device: settle the in-flight request and run cleanup hooks.
    call.revoke();
    return;
  }
  if (replies.front().status != 0 || replies.front().value != 0x1004)
    throw std::runtime_error("unexpected register value");

  // Another request is queued behind a delay when reset arrives:
  auto pending = client.send_serial(RegReq{0x08}, shuttle::after(10_ms));
  shuttle::revoke_topic("reg.*");
  pending.publication().wait(1_ms);
}
```

SV responder — an ordinary sink that owns a response publisher and calls `reply()`:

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
    void'(pub_.reply(resp, meta));  // echoes meta.corr_id; withheld if revoked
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
    call.revoke();  // stop the request and cancel the call
  end
endtask
```

`wait_all` expects one reply per target of the request frame. If an observer also subscribes to the
request topic, use `wait_for(<responder count>, timeout)` instead. `call.cancel()` only abandons the
waiter and counts later replies as stale; `call.revoke()` also settles the request frame and runs
cleanup hooks. A requester never cancels implicitly. On the SV side, `shuttle_publisher::reply()`
is the only answer verb; the response is withheld when the request has already been revoked.

## Keep configuration for late subscribers

A configuration value is published once during initialization and must still be available to a
component constructed later. Retained makes the broker replay the latest frame at registration.

C++ side:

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

  // A component created after the publish still receives base and stride.
  Config seen{};
  auto late = shuttle::subscribe<Config>(
      "soc.config", shuttle::nb([&](const Config& cfg, const shuttle::Meta&) {
        seen = cfg;
      }));
  if (seen.base != 0x1000 || seen.stride != 4)
    throw std::runtime_error("retained configuration was not replayed");
}
```

SV side, with a nonblocking sink so replay happens during `shuttle_subscribe_nb`:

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

Retained stores one latest frame per concrete topic; publishing a new retained frame replaces it,
and `set_retained(false)` clears the latch. There is no history and no replay of multiple frames.
Replay is synchronous for nonblocking entries and for C++ subscribers; an SV blocking entry receives
the replay through its background callback.

## Hold stimulus until a clock edge or manual release

A reset sequence must finish before the next transaction starts. A trigger snapshots the frame at
the publish call and releases its callback when the condition holds.

C++ side, waiting for an SV-driven edge:

```cpp
weave::sv::Edge reset_done("soc.reset_done");
shuttle::Publisher<UartTx> pub("uart0.tx");

auto h = pub.publish_serial(UartTx{0x20, 0x55}, shuttle::after(reset_done));
// The frame is snapshotted now; callbacks start after reset_done fires.
h.result();
```

For a manual release that can race with a condition, wrap it in a `Gate`:

```cpp
shuttle::Gate start(shuttle::after(2_us));
auto timed = pub.publish_serial(UartTx{0x21, 0x66}, start.trigger());
start.fire();  // releases now; the 2 us condition no longer waits
timed.result();
```

SV side, firing the named edge from the testbench:

```systemverilog
task automatic send_after_reset();
  shuttle_publisher #(UartTx) pub = new("uart0.tx");
  weave_edge reset_done = new("soc.reset_done");
  UartTx tx = new();
  tx.addr = 32'h20;
  tx.data = 32'h55;

  shuttle_publication h = pub.publish_serial(
      tx, shuttle_trigger::after_edge(reset_done));
  // ... reset sequence ...
  reset_done.fire();
  h.wait_done();
endtask
```

A plain `shuttle_trigger start = new();` is an SV manual trigger: `start.fire()` releases frames
published with it. For an RTL clock edge, generate a wrapper with
`` `shuttle_posedge_watch_class `` and publish with `watch.after(3)`; the wait is then entered on
demand in the frame's delivery process. An edge is not a latch: arm the wait before firing, or use
a `Gate` / manual trigger when an early release must be remembered.

## Cancel in-flight work on reset

A reset must stop a device model that is waiting on an internal event and release the resources it
acquired. Register a cleanup hook with the subscriber, then revoke the active frames.

C++ side:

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
          busy.wait();  // in-weave blocking point; reset cancels here
        } catch (const weave::CancelledError&) {
          throw;
        }
      },
      [&](const Job& job, const shuttle::Meta&) {
        ++released;  // release acquired resources; must not block
      });

  shuttle::Publisher<Job> pub("dev.job");
  auto h = pub.publish_serial(Job{7});
  while (!entered)
    weave::sleep(1_us);  // let the callback reach busy.wait()

  // Assert reset: revoke every in-flight frame under the device prefix.
  if (shuttle::revoke_topic("dev.*") != 1)
    throw std::runtime_error("the active job was not revoked");
  h.wait(1_ms);
  if (h.revoked() != 1 || released != 1)
    throw std::runtime_error("revoke did not settle the target and run cleanup");
}
```

SV side, with a cleanup sink:

```systemverilog
class JobWatch implements shuttle_cleanup_sink;
  int started = 0;
  int cleaned = 0;

  virtual task invoke(input byte payload[], input shuttle_meta meta);
    started++;
    #(10ns);  // out-of-weave work: the callback may finish this delay, target still counts revoked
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

`cleanup()` runs synchronously inside the revoking call, before cancellation, and must not block.
A callback stopped in out-of-weave blocking can still finish its delay, but its target settles
`revoked`; an answer it computes afterwards is withheld. `Publication::revoke()` handles one frame,
`revoke_topic` and `revoke_all` handle the in-flight set at the call and never touch future
publishes or retained values.

## Find why a test hangs or counters disagree

Start with bounded waits and keep the handle. If a frame does not finish, inspect how many targets
finished versus how many were snapshotted.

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

The topic and subscriber counters satisfy
`dropped = retired + skipped + failed + revoked`; `deferred` counts blocking targets handed to the
background chain by `publish_now`, not losses. A common hang is a callback publishing on its own
topic and then waiting for that frame: `serial` and `ordered` share the topic chain, so the new
frame cannot start. Shuttle diagnoses this at the wait site and ends the run through
`weave::fatal`. Publish without waiting for a relay, use a different topic for the round trip, or
use `publish_unordered` when the frame must not join the chain. Also check that the SV process is
not waiting for a delivery to a subscriber that registered after the publish snapshot.
