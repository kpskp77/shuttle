# Shuttle user guide

English | [简体中文](user-guide_zh.md)

Concepts, terminology, and the public API of shuttle. Read this after the
[README](../README.md) quick start; the design rationale behind every guarantee
lives in [architecture](architecture.md), and the DPI protocol in
[backends](backends.md).

## The execution model

Everything in shuttle follows from one premise: **a simulation process is a
coroutine, not a thread.** Exactly one process runs at a CPU instant; it
suspends only at explicit weave blocking points and is never preempted.
Consequences you rely on every day:

- A callback runs to its next suspension point without interference. There are
  no locks in the broker and none in your subscriber code.
- "Blocking" means *this process waits for simulation time*, not *this thread
  stalls*. A callback that waits freezes only itself.
- `publish_now`'s synchronous section runs on the publisher's own stack: the
  publisher cannot be re-entered and cannot suspend there.

All concurrency orchestration (tasks, time, events) is delegated to weave.
Shuttle adds no clock and no scheduler of its own — simulation time is always
`weave::now()`.

## Core concepts

### Topic, pattern, type tag

A **topic** is a dotted name (`uart0.tx`). Publishers use concrete names only.
A subscription may use a **pattern** with NATS-style wildcards: `*` matches
exactly one segment, `>` matches any non-empty tail and must be the last
segment (`uart0.*`, `uart.>`). A wildcard in a publish/declare name throws
`TopicPatternError`.

Each topic binds one **type tag** at first declaration; a publisher or
subscriber declaring the same topic with a different tag throws
`TypeMismatchError`. The tag is the string given to `SHUTTLE_REFLECT` on the
C++ side; a type without reflection falls back to `typeid(T).name()`
(compiler-dependent, fit only for pure-C++ topics). On the SV side it is the
`localparam type_tag` / `type_tag` argument — the two must agree for
cross-language delivery.

### Subscriber and entry

A **subscriber** is one registered callback. Every registration declares
exactly one **entry**, fixed at the registering call — never a runtime flag:

| Entry | C++ registration | SV registration | May consume simulation time |
|---|---|---|---|
| blocking | `subscribe<T>(topic, cb)` | `shuttle_subscribe(topic, sink, tag)` | yes |
| nonblocking | `subscribe<T>(topic, nb(cb))` | `shuttle_subscribe_nb(topic, sink_nb, tag)` | no (zero-delay) |

Crossing the tag: every SV entry point that takes one requires it explicitly, except the
`shuttle_ref_*` facades, where it may be omitted and defaults to `$typename(T)`; an empty tag is
refused everywhere. Pass `T::type_tag` (or `$typename(T)`) to filter by type,
or `"*"` to match every frame under the pattern whatever its tag — the SV
counterpart of `subscribe_bytes`. An SV publish names one type, so it accepts
neither `""` nor `"*"`. On the C++ side the tag comes from the registered type,
so only the byte verbs (`subscribe_bytes`, `mailbox_bytes`) are untagged.

The entry decides *where* the callback may run:

- `publish_serial` / `publish_concurrent` invoke whichever entry the
  registration used.
- `publish_now` invokes **only nonblocking entries** synchronously on the
  publisher's stack; blocking targets are partitioned out beforehand and
  handled per `NowPolicy`.

One registration = one subscriber = one entry. If the same object needs both
behaviors, register twice (two handles, two counters, unsubscribed
separately).

The `nb(fn)` contract ("this callback never blocks") is upheld by the user;
the broker performs no runtime check. If a nonblocking callback suspends
inside `publish_now`, it suspends the publisher itself.

### Publish flavors

`Publisher<T>` (C++) and `shuttle_publisher #(T)` (SV) offer the same trio.
Method names express **scheduling only**; the subscriber's entry decides the
callback kind:

| Flavor | Where callbacks run | Ordering | Handle |
|---|---|---|---|
| `publish_now(msg, policy)` | synchronously on the publisher's stack (nonblocking entries only) | strict FIFO | returned after the sync section |
| `publish_serial(msg, trig)` | background, one serial chain per topic | per-topic FIFO, join order | returned immediately |
| `publish_concurrent(msg, trig)` | background, one task per subscriber | per-(topic, subscriber) FIFO; subscribers run in parallel | returned immediately |

All three take a **snapshot** at the call: the message copy and the subscriber
set are locked in; later subscribe/unsubscribe calls do not change who this
frame targets. Unsubscribe still takes effect immediately — a snapshotted
subscriber that unsubscribes before its callback runs ends the frame in the
`retired` terminal state, not `delivered`.

Ordering across flavors is not promised: a `concurrent` frame and a `serial`
frame of the same topic may overtake each other.

**Self-wait trap.** Publishing to your own topic from inside a callback and
`wait()`ing on the new frame deadlocks by construction (the inner frame queues
behind the frame that waits for it). Shuttle diagnoses this at the wait site
and ends the run through `weave::fatal`. Publishing without waiting (relay) is
legal; use a different topic or a `Mailbox`. The batch waits below obey the
same rule: `wait_all()` from any delivery callback always includes the frame
being delivered, and `wait_topic()` does when its pattern names that frame.

### NowPolicy

What `publish_now` does about subscribers whose entry is blocking (they cannot
be called on the publisher's stack):

- `NowPolicy::defer` (default) — hands them to the topic's background serial
  chain; the returned `Publication` covers their completion.
- `NowPolicy::skip` — drops them from this frame's target set; counted in
  `skipped()` and in the `skipped` component of `dropped()`.
- `NowPolicy::reject` — throws `CapabilityError`; the frame is never published
  (type binding, seq, and the retained snapshot are untouched).

### Publication: every frame is accounted

Each target subscriber ends in exactly one **terminal state**, identical in
both languages:

| State | Meaning |
|---|---|
| `delivered` | callback ran to completion |
| `failed` | callback threw / frame could not be materialized / delivery cancelled / trigger failed |
| `retired` | unsubscribed after the snapshot, before the callback |
| `revoked` | the revocation was accepted while this target was still in flight: it never started, or it was active and unfinished |
| `skipped` | publisher's policy chose not to deliver (`NowPolicy::skip` only) |
| `deferred` | handed to the background serial chain by `publish_now` (`NowPolicy::defer`) |

The `Publication` handle exposes all of them as counters with two invariants:
`finished() ≤ subscriber_count()`, `done() ≡ finished() == subscriber_count()`,
and `subscriber_count() + skipped()` equals the frame's full target set.
One subscriber's failure never stops the others; `result()` waits and rethrows
the first failure. A `wait()` that returns is a statement about counter
values — read `failures()` (C++) or `first_error()` (SV) before trusting it.

### Revoking a frame in flight

`unsubscribe()` says "this subscriber leaves"; `revoke()` says "this frame should not arrive". They
are orthogonal: a revocation targets a `Publication`, an unsubscription targets a `Subscriber`, and a
revoked frame still counts an unsubscribed subscriber's target as `retired`, not `revoked`.

Revocation is nonblocking and idempotent: it returns false once the frame is done or already revoking.
What it does to a target depends on where that target is when the call lands:

| Target was | What happens | Counted |
|---|---|---|
| queued, not started | never called; the chain tail is released anyway | `revoked` |
| suspended at a weave blocking point | interrupted there: `CancelledError` (C++), `SHUTTLE_WAIT_CANCELLED` (SV) | `revoked` |
| in a region weave cannot see (a plain SV `#delay`, a foreign or third-party blocking call), or past its last blocking point | runs to the end of that region; a later weave wait still throws | `revoked` |
| already finished | untouched | `delivered` |

**Revocation outranks completion.** The two middle rows are one rule: a target that was inside its
callback when the revocation was accepted is counted `revoked` whatever that callback then does —
return normally, swallow the `CancelledError`, or read the cleanup hook's effects as "we are being
torn down" and exit early. That early exit is the cooperative shape the hook exists to support, so it
is a revoked delivery, not a completed one. `delivered` therefore means "finished *before* the
revocation was accepted", and no API in either language lets a callback claim the opposite.

Revocation is **best effort, not a rollback**. By the time it lands, the callback may already have
popped a queue slot, written a scoreboard entry or driven an SV signal. `revoked` says the frame was
withdrawn; it does not say its side effects were undone, so a retry after a revocation still has to
be idempotent in your design.

What revocation cannot reach:

- **A shielded span.** `weave::shield(inner)` returns a proxy, and cancelling it stops at the proxy
  while `inner` keeps running — weave's supported way to keep a span atomic. The callback awaiting the
  proxy is interrupted there; the span finishes underneath.
- **A region weave does not drive.** Another DPI export, an SV `#delay` or `@`, a third-party or HLS
  call: the cancel stays armed and lands at the callback's next weave wait.
- **Work the callback awaits.** `Task::await` never propagates a cancellation to the task being
  awaited, so the child keeps running; cascade deliberately with a `TaskGroup` or a cancelled
  `gather` inside the callback's own frame.
- **A callback that refuses.** Catching `CancelledError` and returning is legal, and so is stopping
  early after reading the hook's effects. The callback runs on; the target is still `revoked`.

The cleanup hook is the cooperative half of this. It belongs to the registration
(`subscribe_with_cleanup<T>(topic, cb, on_cleanup)`, `shuttle_subscribe_with_cleanup`), so it is
statically known and one-shot, and only a blocking entry can carry one — a nonblocking callback never
sits at a blocking point for cancellation to reach. The revoking process runs it synchronously
*before* the cancel, with the frame payload and `Meta`, and only for targets that are active at
revocation time. It must therefore not block, must be idempotent, and must tolerate its callback
still running. It runs before the cancel, so it may already have released the frame's residue while a
shielded span is still using it — keep the two disjoint (the hook owns what is outside the span, the
span owns what is inside) or make the release advisory. A responder carries the same hook
(`serve_with_cleanup` in C++, `shuttle_serve::
with_cleanup` in SV), and a revoked request is never answered: an answer computed after the
revocation is dropped by the responder adapters.

`revoke_topic(pattern)` / `revoke_all()` act on the frames that are in flight when the call is made —
never on future publishes or retained values — return how many frames this call moved into revoking
(0 on a repeat call), and do not wait. `revoke_requested()` is the latched "a revocation was accepted
for this frame" flag; `revoked()` counts the targets it caught.

### Frame identity and Meta

Every delivery carries a `Meta` (C++) / `shuttle_meta` (SV) with identical
content on both sides:

| Field | Meaning |
|---|---|
| `topic_name` | the concrete topic published to (never a wildcard, even for pattern subscribers) |
| `type_tag` | the message type tag |
| `topic_seq` | per-topic counter from 1, assigned by the broker, continuous across both languages and all publishers — `(topic_name, topic_seq)` is the frame's identity |
| `corr_id` | correlation id, allocated by a `Requester` and echoed by responders; 0 = uncorrelated. Rides in the header; payloads need no extra field |
| `stamp` | simulation time at publish, from `weave::now()`. C++ types it as a `weave::time_point` (compare with `weave::now()` or subtract them directly); SV carries the same instant as a `longint` femtosecond count |

### Retained topics

`set_retained(true)` makes the broker latch the latest frame per topic and
replay it to new subscribers at registration time (asynchronously for SV
blocking entries, synchronously for everything else). There is no retained
history and no QoS levels.

### Mailbox

A **mailbox** is a subscription with a queue: "wait for the next frame"
instead of "let a callback handle each frame". It registers the nonblocking
entry (the internal callback only copies into the queue), so `publish_now`
fills a mailbox synchronously. A mailbox is an ordinary subscriber: it counts
in `subscriber_count()`, receives retained replays, and honours wildcard
patterns.

Bounded mailboxes (`SubOptions{max_pending, overflow}`) must choose
`drop_oldest`, `drop_newest`, or `reject` — `block` is rejected at
construction because a delivery callback must never block. Overflow accounting
is separate from subscription accounting: `overflowed()` counts frames dropped
from the queue, `Subscription::dropped()` counts frames that never reached the
subscriber.

### Requester / serve

Request/response sugar over the same primitives: one request topic, one
response topic, and the correlation id in the frame header. `Requester`
allocates `corr_id`, subscribes to the response topic, and demultiplexes
replies into per-`Call` queues; `serve` subscribes to the request topic,
calls your handler, and publishes the return value with the id echoed.
Request and response topics must differ (the responder publishes from inside
its request callback — the same topic would deadlock the serial chain).

`wait_all(timeout)` assumes the convention "every target subscriber replies
exactly once" (`n = subscriber_count()`); use `wait_for(n, timeout)` or
`recv(timeout)` when responders may stay silent.

### Trigger

A `Trigger` defers when a background (`serial`/`concurrent`) publish *starts*;
the snapshot is still taken at the call, so the trigger decides *when*, never
*to whom* or *what*. A deferred frame does not hold its topic's chain while
waiting — it joins at trigger time, so a delayed `publish_serial` never blocks
later frames (delivery order for such frames is join order, not publish
order).

A `Gate` (gate.hpp) adds the manual release: `shuttle::Gate gate(shuttle::after(10_us))`
publishes with `gate.trigger()`, and `gate.fire()` starts those frames at once — condition or
not. The latch is sticky (a later frame on the same gate starts immediately), broadcast (one
`fire()` releases every pending frame of that gate) and idempotent, and a released frame is an
ordinary delivery: only `Publication::revoke()` settles a frame without delivering it. It holds
no broker state — just a `weave::Event` raced with the condition — and, like `after_any`, it is
constructed in a weave task context. The condition keeps running after its frames are revoked:
a revocation settles the frames, it does not retire a condition that never settles.

## Terminology

| Term | Definition |
|---|---|
| topic | dotted message name; concrete on the publish side, may be a wildcard pattern on the subscribe side |
| pattern | subscription name with wildcards: `*` = one segment, `>` = terminal tail |
| type tag | string binding a topic to one message type; from `SHUTTLE_REFLECT` (falling back to the `typeid` name) / SV `type_tag` |
| frame | one published message plus its `Meta`; identified by `(topic_name, topic_seq)` |
| subscriber | one registered callback; one registration = one subscriber |
| entry | the callback's capability class: blocking or nonblocking, fixed at registration |
| target set | subscribers matching a frame by name ∩ type, fixed at snapshot |
| snapshot | message copy + target set, locked at the publish call |
| chain | per-topic (`serial`) or per-subscriber (`concurrent`) FIFO of pending frames |
| terminal state | how one target's delivery ended: delivered / failed / retired / revoked / skipped / deferred |
| publication | the handle for one frame's completion and counters |
| retained | per-topic latch of the latest frame, replayed at subscribe time |
| mailbox | a nonblocking subscriber with its own bounded/unbounded queue |
| corr_id | correlation id in the frame header; request/response demultiplexing key |
| backend | `svdpi` (cross-language, under a simulator) or `systemc` (pure C++) |

## Public API — C++

All headers live under `include/shuttle/`; include the umbrella
`<shuttle/shuttle.hpp>`. Requires a weave task context for any blocking call
(`wait`, `recv`, trigger waits).

### Message declaration

```cpp
struct UartTx { std::uint32_t addr, data; };
SHUTTLE_REFLECT(UartTx, addr, data)          // type tag "UartTx" + codec
SHUTTLE_REFLECT_DERIVED(Pkt, Frame, data)    // derived: base encoded via Codec<Base>
```

The codec subset: integers, floats, `bool`, `std::string`, enums (underlying
width), `std::vector<T>`, `std::array<T,N>`, nested registered structs — up to
64 fields, encoded in declaration order, big-endian. Types without
`SHUTTLE_REFLECT` still work on pure-C++ topics (zero-copy); cross-language
delivery requires the registration.

### Publishing

```cpp
shuttle::Publisher<UartTx> pub("uart0.tx");        // binds topic ↔ type at construction

auto h0 = pub.publish_now(msg);                     // NowPolicy::defer by default
auto h1 = pub.publish_now(msg, shuttle::NowPolicy::skip);
auto h2 = pub.publish_serial(msg);                  // Trigger {} = immediate
auto h3 = pub.publish_serial(msg, shuttle::after(ev));
auto h4 = pub.publish_concurrent(msg, shuttle::after(10_us));

pub.set_retained(true);
pub.topic();                                        // the topic name
```

The message is taken by value: a prvalue argument (`publish_serial(Msg{...})`)
is elided into the frame, not copied.

### Subscribing

```cpp
auto s1 = shuttle::subscribe<UartTx>("uart0.tx",
    [](const UartTx& tx, const shuttle::Meta& m) { /* blocking entry */ });

auto s2 = shuttle::subscribe<UartTx>("uart0.*",
    shuttle::nb([](const UartTx& tx, const shuttle::Meta& m) { /* nonblocking */ }));

auto s3 = shuttle::subscribe_bytes("uart0.>",       // raw bytes, no codec
    [](const std::vector<std::byte>& b, const shuttle::Meta& m) { });
```

`Subscription` (shared semantics; the last handle's destructor unsubscribes):
`unsubscribe()` (idempotent, counters stay readable), `valid()`, `topic()`
(wildcards verbatim), `capability()`, `received()`, `dropped()`, `revoked()`.

### Waiting on a publication

```cpp
h2.wait();                       // all targets finished (requires task context)
if (!h2.wait(1_ms)) { /* timeout */ }
h2.result();                     // wait + rethrow the first failure

h2.subscriber_count();           // targets at snapshot (excludes skipped)
h2.finished();                   // terminal states reached
h2.done();                       // finished() == subscriber_count()
h2.skipped(); h2.deferred(); h2.retired();
for (const auto& f : h2.failures()) { /* f.subscriber, f.error */ }
```

### Waiting for more than one frame

```cpp
std::size_t n = shuttle::wait_topic("uart0.*");  // active frames at this call
shuttle::wait_all();                              // every active frame
if (!shuttle::wait_all(1_ms)) { /* deadline expired */ }
```

Both take a snapshot of `Broker::active_pubs` at the call and wait only for that
set — frames published afterwards are not included. `wait_topic` returns the
snapshot size; the timed forms return false on timeout. A revoked frame still
finishes, so it satisfies the wait. Failures are not aggregated: read
`failures()` on the handles you kept.

`wait_all()` inside a delivery callback can never return, because the snapshot
includes the frame the callback is delivering; it ends the run through
`weave::fatal`. `wait_topic()` does the same only when the pattern matches that
frame — waiting for an unrelated topic is legal.

### Waiting until a topic is quiet

```cpp
shuttle::quiesce_topic("uart0.*");   // no matching frame left active
shuttle::quiesce_all();              // no active frame at all
if (!shuttle::quiesce_all(1_ms)) { /* still busy at the deadline */ }
```

A quiesce is not a snapshot wait. Each pass takes a fresh snapshot and waits for
it; a frame published while the call is suspended is picked up by the next pass,
and the call returns only when a pass sees the matching active set empty. A
system that keeps publishing can therefore keep an untimed quiesce waiting
forever; the timed form returns false when the deadline expires with a matching
frame still active. Neither form cancels or revokes anything. The self-wait rule
is the batch-wait one: `quiesce_all()` in a delivery callback, or
`quiesce_topic()` whose pattern covers the frame being delivered, is fatal;
quiescing an unrelated topic is legal.

### Revoking a frame

```cpp
auto s = shuttle::subscribe_with_cleanup<UartTx>("uart0.tx",
    [](const UartTx& tx, const shuttle::Meta& m) {
      try {
        // ... may reach a weave blocking point ...
      } catch (const weave::CancelledError&) {
        throw;  // run the cleanup hook, then let the frame record the revocation
      }
    },
    [](const UartTx& tx, const shuttle::Meta& m) { /* cleanup hook, must not block */ });

if (h2.revoke()) { /* accepted: it was still in flight */ }
h2.revoke_requested();                  // a revocation was accepted (latched)
h2.revoked();                           // targets counted revoked

shuttle::revoke_topic("uart0.*");       // every in-flight frame on a matching topic
shuttle::revoke_all();                  // every in-flight frame
```

The rules — which targets get interrupted, what happens to the ones that do not, and what the
counters then mean — are the same in both languages and are stated in *Revoking a frame in flight*
above. This section is the C++ spelling of the same verbs.

### Triggers

```cpp
shuttle::after(weave_event);        // sticky weave::Event
shuttle::after(pulse);              // weave::Pulse (edge semantics)
shuttle::after(edge);               // weave::sv::Edge, cross-language by name
shuttle::after(10_us);              // simulation delay
shuttle::after(task);               // a weave task reaches a terminal state
shuttle::after_all({t1, t2});
shuttle::after_any({t1, t2});       // must be constructed in a task context

shuttle::Gate gate(shuttle::after(10_us));   // "the trigger, or my fire()"
auto h = pub.publish_serial(msg, gate.trigger());
gate.fire();                                 // release now; false on a repeat
```

### Mailbox

```cpp
// the factory is the only way to build one: the constructor is private
auto mb = shuttle::mailbox<Resp>("dev.resp", {16, shuttle::OverflowPolicy::drop_oldest});
auto item = mb.recv();              // blocks; throws MailboxClosed when drained
auto maybe = mb.recv(1_ms);         // std::optional; nullopt = timed out
auto now   = mb.try_recv();         // never blocks, never throws
mb.size(); mb.closed(); mb.received(); mb.overflowed(); mb.subscription();
mb.close();                         // idempotent; queued items stay readable
shuttle::mailbox_bytes("raw.>");    // byte mailbox
```

### Request / response

```cpp
// responder (any number, either language)
shuttle::serve<Req, Resp>("dev.req", "dev.resp",
    [](const Req& r, const shuttle::Meta&) { return Resp{...}; });   // blocking entry
shuttle::serve<Req, Resp>("dev.req", "dev.resp", shuttle::nb(handler)); // nonblocking

// requester
shuttle::Requester<Req, Resp> client("dev.req", "dev.resp");
auto call = client.send_serial(Req{21});        // send_now / send_concurrent too
auto rsps = call.wait_all(1_ms);                // n = request's subscriber_count()
auto rsp  = call.recv(1_ms);                    // one reply, optional
call.wait_for(2, 1_ms); call.cancel();          // stop accepting replies
call.revoke();                                  // ... and revoke the request frame too
call.corr_id(); call.publication(); call.queued(); call.cancelled();
client.inflight(); client.stale_responses();
```

### Introspection

```cpp
shuttle::broker::topics();                       // topics with ≥1 publication
auto info = shuttle::broker::topic_info("uart0.tx");
// info->published / delivered / dropped / retired / skipped / failed /
//      revoked / deferred / subscriber_count / type_tag / retained
```

### Exceptions

All derive from `shuttle::ShuttleError` (itself `std::runtime_error`):
`PublishError` (encode failure, payload length limit, `publish_now`
nesting beyond the reentrancy bound), `CapabilityError`
(`NowPolicy::reject`), `TypeMismatchError` (type-binding conflict),
`TopicPatternError` (wildcard
misuse), `DecodeError`, `MailboxClosed`, `MailboxOverflowError`.

## Public API — SystemVerilog

Compile `sv/shuttle_pkg.sv` (after `weave_pkg.sv` and `simlog_pkg.sv`) and
`import shuttle_pkg::*;`. Constants mirror the C++ enums
(`SHUTTLE_NOW_DEFER`, `SHUTTLE_CAP_BLOCKING`, `SHUTTLE_TRIG_DELAY`, …).

### Message declaration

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

The reflect macros generate `type_tag`, `pack`, `unpack`, and the codec
surface, byte-for-byte equal to the C++ layout. Codec helper classes:
`shuttle_u8/u16/u32/u64`, `shuttle_i8/i16/i32/i64`, `shuttle_f32/f64`,
`shuttle_bool`, `shuttle_string`; inheritance via `` `shuttle_base(Base) ``.
A hand-written codec follows the same convention (`{>>{...}}` streaming,
strings with a 32-bit length prefix).

### Publishing

```systemverilog
shuttle_publisher #(UartTx) pub = new("uart0.tx");

shuttle_publication h0 = pub.publish_now(tx);                    // SHUTTLE_NOW_DEFER
shuttle_publication h1 = pub.publish_now(tx, SHUTTLE_NOW_SKIP);
shuttle_publication h2 = pub.publish_serial(tx);                 // trig = null: immediate
shuttle_publication h3 = pub.publish_serial(tx, shuttle_trigger::after_delay(10_000));
shuttle_publication h4 = pub.publish_concurrent(tx, shuttle_trigger::after_edge(clk_edge));

pub.set_retained(1);
pub.reply(resp, req_meta);        // responder shorthand: echoes req_meta.corr_id
```

`publish_*` return `null` on failure (reason via `shuttle_c_last_error_()`;
`serial`/`concurrent` also log an error line).

### Subscribing

```systemverilog
class Monitor implements shuttle_sink;                 // blocking entry
  virtual task invoke(input byte payload[], input shuttle_meta meta);
    UartTx tx = UartTx::unpack(payload);
  endtask
endclass

class FastMon implements shuttle_sink_nb;              // nonblocking entry
  virtual function void invoke_nb(input byte payload[], input shuttle_meta meta);
  endfunction
endclass

Monitor mon = new;
FastMon fast = new;
shuttle_subscription sub  = shuttle_subscribe("uart0.tx", mon, UartTx::type_tag);
shuttle_subscription subn = shuttle_subscribe_nb("uart0.*", fast, UartTx::type_tag);
sub.unsubscribe();                // idempotent
```

### Waiting, triggers

```systemverilog
h2.wait_done();                   // blocks this process; timeout_fs = 0: forever
h2.wait_done(1_000_000);          // femtoseconds
h2.done(); h2.subscriber_count(); h2.finished();
h2.skipped(); h2.deferred(); h2.retired();
h2.first_error();                 // "" = no failure (SV has no exceptions)

shuttle_trigger::after_delay(fs);        // simulation delay
shuttle_trigger::after_pub(h);           // another publication completes
weave_edge clk_edge = new("clk");        // weave edge, by name (VCS 2018.09: no inline new())
shuttle_trigger::after_edge(clk_edge);
w.after(3);                              // an interface edge, three times (see below)

shuttle_wait_topic("uart0.*");           // active frames at this call
shuttle_wait_all();                      // every active frame
shuttle_wait_all(1_000_000);             // timeout in femtoseconds; 0 = forever

shuttle_quiesce_topic("uart0.*");        // wait until none matches
shuttle_quiesce_all();                   // wait until nothing is active
shuttle_quiesce_all(1_000_000);          // timeout in femtoseconds; 0 = forever
```

The batch waits take the same active-set snapshot as `shuttle_revoke_topic` /
`shuttle_revoke_all`; frames published afterwards are not included. They return
status through the trace, not a failure list; a timed call that expires logs the
timeout. Inside a delivery callback `shuttle_wait_all()` is fatal for the same
reason as C++ — it includes the frame being delivered — while
`shuttle_wait_topic()` is fatal only when the pattern names that frame. The
quiesce tasks have the same rule and additionally pick up frames published while
they wait; a timed quiesce that expires logs the timeout.

An interface signal's edge is written where the signal lives, and a class or a package has no
`always`. So a macro writes two classes around one edge expression — an interface wrapper that holds
the vif, and the trigger it hands out:

```systemverilog
`shuttle_edge_watch_class(uart_clk_watch, uart_if, clk)              // both edges
`shuttle_posedge_watch_class(uart_pos_watch, uart_if, clk)          // package or file scope
`shuttle_negedge_watch_class(uart_neg_watch, uart_if, clk)

uart_pos_watch w = new(vif);             // vif: the `virtual uart_if` the wrapper holds
pub.publish_serial(tx, w.after());       // one posedge
pub.publish_serial(tx, w.after(3));      // three of them
uart_pos_watch w2 = new(vif2);           // a second interface instance: its own wrapper
```

Polarity is the macro name, not a runtime parameter. The count is an argument of `after(n)`, so one
wrapper serves every count, and each call returns its own trigger — own sticky flag, own `fire()`, so
"release this frame early" never releases another frame's condition. Hoist the result when the same
condition is published repeatedly (`shuttle_trigger t = w.after(3);`); every call allocates a trigger
and a registry id.

The two classes are a handful of lines each without the macro: the wrapper holds `virtual uart_if vif`
and its `after(n)` builds the trigger; the generated `_<CLASS>_trigger_` extends `shuttle_trigger`, holds
the same vif plus the count, registers itself, and overrides `wait_ready()` with
`repeat (count_) @(posedge vif_.clk)`. Nothing in it names an interface-specific type beyond that one
expression, so the edge expression is the only part a package cannot provide. A condition that
also gates (`@(posedge vif_.clk iff vif_.ready)`) or combines several signals is a `shuttle_trigger`
subclass with `wait_ready()`, next section.

Nothing runs between frames either: the edge is waited for on demand, inside the delivery process of
the frame that needs it — no checker process, no per-edge DPI crossing, nothing armed while nobody
waits.

One difference from a plain `weave_edge`: a native `@` is a wait weave cannot see, so a revoked frame
is settled at once and never delivered, but that unit's process stays parked until the edge or a
`fire()` arrives. When the same signal is also published as a `weave_edge`, `after_edge(e)` keeps
`Edge::wait()` and with it a wait that a revocation cancels where it stands.

### Trigger conditions written in SV

A condition the framework does not model — a handshake, a state machine, several signals at once —
is a `shuttle_trigger` subclass: override `wait_ready()`, write the wait the design needs, publish
with the object. A constructed trigger *is* an SV-side condition — there is no factory to bind it.

```systemverilog
class UartReadyTrigger extends shuttle_trigger;
  virtual uart_if vif;
  function new(virtual uart_if v);
    vif = v;
  endfunction
  virtual task wait_ready();               // runs on demand, in the frame's delivery process
    @(posedge vif.clk iff vif.ready);
  endtask
endclass

UartReadyTrigger     t = new(vif);                   // kind = SHUTTLE_TRIG_SV from construction
shuttle_publication  h = pub.publish_serial(tx, t);  // snapshot now, deliver after the condition
if (abort) t.fire();                                // manual early release: deliver now
t.fired();                                           // released early, the frame delivered
```

Nothing runs while no frame waits, so a condition on the design costs one DPI crossing per frame
and nothing in between — no process is armed. The id is allocated at the first publish, so a
subclass never registers anything itself.
Sharing is the object's: every frame published with the same trigger enters its own `wait_ready()`,
and one `fire()` releases them all (sticky, so a frame created afterwards does not wait either).
A bare `shuttle_trigger` has no condition but the release:

```systemverilog
shuttle_trigger gate = new();   // no condition but the release
shuttle_publication h1 = pub.publish_serial(a, gate);
shuttle_publication h2 = pub.publish_serial(b, gate);   // both deferred, one condition
gate.fire();                                            // both delivered
```

`fire()` means *the condition holds*, so released frames are delivered normally and later frames
skip the wait; `h.revoke()` is the other verb — it settles a target without delivering and leaves
the trigger untouched for the frames that share it. A wait overridden with a raw `@` is invisible
to weave: a revoked frame is still settled at once and still never delivered, but that callback's
process stays parked until the condition holds or `fire()` lands (the same boundary a bare
`#delay` inside a callback already has). `drop()` drops the object's registry entry when a long
run is done with it; a frame published afterwards fails instead of waiting.

### Revoking a frame

Revocation reaches an SV callback through the waits the framework owns: a `wait_done()` on a
publication that is still in flight returns `SHUTTLE_WAIT_CANCELLED` immediately, and every later
`wait_done()` in the same callback throws the cancellation further. A callback parked in
a plain `#delay` or an `@` on an SV event cannot be interrupted — the revocation waits for it to
return, and the target is still counted `revoked` (the `shuttle_serve` adapters drop an answer
computed after the revocation, so a revoked request is never answered; the settlement rules are in
*Revoking a frame in flight* above).

```systemverilog
class Mon implements shuttle_cleanup_sink;             // blocking entry + cleanup hook
  shuttle_publication gate;                           // a frame this callback waits on
  virtual task invoke(input byte payload[], input shuttle_meta meta);
    UartTx tx = UartTx::unpack(payload);
    gate.wait_done();                                 // cancelled when the frame is revoked
    // ...
  endtask
  virtual function void cleanup(input byte payload[], input shuttle_meta meta);
    // runs in the revoking process, before the cancel: must not consume time, must be idempotent
  endfunction
endclass

shuttle_subscription sub = shuttle_subscribe_with_cleanup("uart0.tx", mon, UartTx::type_tag);
h2.revoke();  h2.revoked();  h2.revoke_requested();
shuttle_revoke_topic("uart0.*");  shuttle_revoke_all();
```

A callback that never waits on anything keeps running to completion — the frame did arrive, and a
service that answered from inside a `#delay` is still counted `revoked` with its answer withheld.

### Mailbox

```systemverilog
shuttle_mailbox mb = new("dev.resp", Resp::type_tag, 16,
                         SHUTTLE_OVERFLOW_DROP_OLDEST);
bit ok; shuttle_mailbox_item item;
mb.recv(ok, item);                 // blocks; timeout_fs is the third argument (0 = forever)
mb.recv(ok, item, weave_us(1));    // 1 µs bound, built with weave_us
if (mb.try_recv(item)) use(item.value, item.meta);   // nonblocking
mb.size(); mb.received(); mb.overflowed(); mb.closed(); mb.close();
```

`shuttle_mailbox_item` is the SV mirror of `MailboxItem<T>`: `value` is the encoded
payload (`byte[]`) and `meta` is the publication metadata. The plain mailbox is
untyped, so the payload stays bytes; `shuttle_ref_mailbox #(T)` hands back a
`shuttle_ref_mailbox_item #(T)` instead, whose `value` is the resolved handle.

The second argument is required here too: `"*"` accepts every type,
`Resp::type_tag` accepts only `Resp` frames, and an empty tag is refused.

### Request / response

```systemverilog
class Doubler implements shuttle_responder_nb #(Req, Resp);
  virtual function Resp respond_nb(input Req req, input shuttle_meta meta);
    return ...;
  endfunction
endclass

Doubler doubler = new;
shuttle_serve #(Req, Resp) svc = shuttle_serve #(Req, Resp)::nonblocking(
    "dev.req", "dev.resp", doubler);     // ::nonblocking drives respond_nb on the caller's stack

// The blocking shape answers from a task, so it may consume simulation time first; the reply is
// still the handler's value, it just arrives on the background chain.
class SlowDoubler implements shuttle_responder #(Req, Resp);
  virtual task respond(input Req req, input shuttle_meta meta, output Resp resp);
    #(10ns);
    resp = ...;
  endtask
endclass

shuttle_serve #(Req, Resp) slow = shuttle_serve #(Req, Resp)::blocking(
    "dev.slow.req", "dev.slow.resp", new SlowDoubler);

// ::with_cleanup adds the hook a revocation runs before releasing the responder;
// the handler implements shuttle_cleanup_responder (respond plus cleanup), and the
// hook gets the decoded request respond was handed.
class GuardedDoubler implements shuttle_cleanup_responder #(Req, Resp);
  virtual task respond(input Req req, input shuttle_meta meta, output Resp resp);
    resp = ...;
  endtask
  virtual function void cleanup(input Req req, input shuttle_meta meta);
    // release what respond acquired; runs in the revoking process, before the cancel
  endfunction
endclass

shuttle_serve #(Req, Resp) guarded = shuttle_serve #(Req, Resp)::with_cleanup(
    "dev.guard.req", "dev.guard.resp", new GuardedDoubler);

shuttle_requester #(Req, Resp) client = new("dev.req", "dev.resp");
shuttle_call #(Resp) call = client.send_serial(req);   // send_now / send_concurrent
Resp out[$];
call.wait_all(out, weave_us(1));         // also wait_for(n, out, timeout_fs), recv(...)
call.cancel();                           // stop accepting replies
call.revoke();                           // revoke the request frame as well
call.corr_id(); call.publication(); call.cancelled();
client.inflight(); client.stale_responses(); client.last_error();
```

### Object references

The codec subset is a *cross-language* constraint: SV and C++ have different
type systems, so a message that crosses the boundary can only carry what both
sides encode — a restriction you accept once and design around. Inside one
language there is no such excuse, yet an SV class holding a queue, a nested
handle or an interface still cannot be a value payload. **Reference messaging**
closes that gap: the object stays on the SV side and the frame carries a
4-byte internal id (tagged `$typename(T)` by default), so the topic behaves
like any other — name ∩ type targeting, retained replay, triggers, ordering.
A cross-language peer can still relay the frame as opaque data; only the
owning side resolves the id.

The standalone facades are `shuttle_ref_publisher #(T)`,
`shuttle_ref_subscription #(T)` (`::blocking` / `::with_cleanup` /
`::nonblocking` factories over `shuttle_ref_sink` / `shuttle_ref_cleanup_sink` /
`shuttle_ref_sink_nb`), and `shuttle_ref_mailbox #(T)` (`recv` / `try_recv` hand back a
`shuttle_ref_mailbox_item #(T)`); each takes an optional `type_tag` that
defaults to `$typename(T)`. A value message embeds a reference next to its data through
`typedef shuttle_ref_codec #(T) alias;` plus `` `shuttle_field(f, alias) ``.
Lifetime verbs are `free(obj)` and `clear()` only; ids are monotonic and never
reused.

## Choosing the right primitive

| You want | Use |
|---|---|
| deliver now, on my stack, never suspend | `publish_now` + nonblocking subscribers |
| ordered delivery to mixed subscribers | `publish_serial` |
| parallel delivery, slow subscriber must not delay others | `publish_concurrent` |
| deliver later, when a condition holds | any background flavor + `Trigger` |
| "wait until N frames arrived" in my process | `Mailbox` |
| ask-and-answer with timeout | `Requester` + `serve` |
| latest value to late joiners | retained topic |
| watch a topic without knowing its type | `subscribe_bytes`, or SV `"*"` (on a subscription or a mailbox) |
