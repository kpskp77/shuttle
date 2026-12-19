# Recipes

Task-shaped examples. Each one names the rule that matters; the full signatures are in the
[C++](api/cpp.md) and [SystemVerilog](api/sv.md) references.

## Publish a first frame

A publisher binds a topic to a type. A blocking subscriber may wait; this one just records.

```cpp
#include <shuttle/shuttle.hpp>

struct UartTx { std::uint32_t addr, data; };
SHUTTLE_REFLECT(UartTx, addr, data)

shuttle::Publisher<UartTx> pub("uart0.tx");
auto sub = shuttle::subscribe<UartTx>("uart0.tx",
    [](const UartTx& tx, const shuttle::Meta&) { /* handle tx */ });

auto h = pub.publish_serial(UartTx{0x10, 0xA5});
h.result();                 // wait for every target, rethrow the first failure
```

`publish_serial` is FIFO per topic. Delivery runs in a background weave task, so a blocking
subscriber may consume simulation time without holding up the publisher.

## Cross the language boundary

The two declarations must encode to the same bytes: same fields, same order, same type tag.

```cpp
struct UartTx { std::uint32_t addr, data; };
SHUTTLE_REFLECT(UartTx, addr, data)              // type tag "UartTx"
```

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

Compile `weave_pkg.sv`, `simlog_pkg.sv`, `sv/shuttle/shuttle_pkg.sv`, then the testbench. Both sides now
publish and subscribe on `uart0.tx`; the `svdpi` backend carries the frames. A type without
`SHUTTLE_REFLECT` still works between C++ components, but it cannot cross the boundary.

## Choose the publish flavor

| Flavor | Synchronous segment | Delivery |
| --- | --- | --- |
| `publish_now(msg)` | yes, on the caller's stack | nonblocking entries inline; blocking targets follow `NowPolicy` (`defer` default: background chain, `skip`: counted `skipped`, `reject`: throws) |
| `publish_serial(msg)` | no | one serial FIFO per topic; background execution |
| `publish_ordered(msg)` | no | one chain per (topic, subscriber); slow subscribers do not delay others |
| `publish_unordered(msg)` | no | one independent task per target; no chain, no ordering |

The registration decides whether an entry is nonblocking: `subscribe(nb(fn))` in C++,
`shuttle_subscribe_nb` in SV. The publish call never converts an entry to make it fit.

## Wait for delivery and read counters

```cpp
h.wait();                       // every target reached a terminal state
if (!h.wait(1_ms)) { /* timeout */ }
h.result();                     // wait + rethrow the first failure
h.subscriber_count(); h.finished(); h.done();
h.skipped(); h.deferred(); h.retired(); h.revoked();
for (const auto& f : h.failures()) { /* f.subscriber, f.error */ }
```

A revoked frame still finishes, so it satisfies a wait. Failures are not aggregated across frames:
read `failures()` on the handles you kept. On the SV side, `wait_done()` returns
`SHUTTLE_WAIT_CANCELLED` when the frame is revoked; `first_error()` is `""` when nothing failed.

## Wait for exactly the frames you mean

```cpp
std::size_t n = shuttle::wait_topic("uart0.*");   // active frames at this call
shuttle::wait_all();                              // every active frame
if (!shuttle::wait_all(1_ms)) { /* deadline expired */ }
```

Both take a snapshot of the active set at the call and wait only for that set. Frames published
afterwards are not included. `wait_all()` inside a delivery callback is fatal because the snapshot
contains the frame being delivered; `wait_topic()` is fatal only when its pattern covers that
frame. This is diagnosed before the first blocking point, through `weave::fatal`.

## Wait until a topic is quiet

```cpp
shuttle::quiesce_topic("uart0.*");   // no matching frame left active
shuttle::quiesce_all();              // nothing active at all
if (!shuttle::quiesce_all(1_ms)) { /* still busy at the deadline */ }
```

A quiesce is a loop over fresh snapshots, not a bigger wait. It returns only when a pass sees the
matching set empty, so a system that keeps publishing can keep an untimed quiesce waiting. Neither
form cancels or revokes anything.

## Keep the latest value

```cpp
pub.set_retained(true);
pub.publish_serial(UartTx{0x13, 0x01});

// later, possibly after the publish:
auto late = shuttle::subscribe<UartTx>("uart0.tx",
    [](const UartTx& tx, const shuttle::Meta&) { /* gets the retained frame */ });
```

Retained is one latched frame per topic, replayed at registration — synchronously for C++
subscribers and for SV nonblocking entries, asynchronously for SV blocking entries. There is no
history and no QoS level.

## Buffer frames with a mailbox

```cpp
auto mb = shuttle::mailbox<Resp>("dev.resp", {16, shuttle::OverflowPolicy::drop_oldest});
auto item  = mb.recv();        // blocks; throws MailboxClosed when drained and closed
auto maybe = mb.recv(1_ms);    // std::optional; nullopt on timeout
auto now   = mb.try_recv();    // never blocks, never throws
mb.close();                    // idempotent; queued items stay readable
```

A mailbox is a subscriber plus a queue. It is nonblocking by construction, counts in
`subscriber_count()`, honours wildcard patterns and receives retained replays. Bounded mailboxes
must choose `drop_oldest`, `drop_newest` or `reject`; `OverflowPolicy::block` is rejected at
construction. Overflow is reported by `overflowed()`, not by `Subscription::dropped()`.

## Ask and answer with a timeout

```cpp
// responder, either language, any number of them
shuttle::serve<Req, Resp>("dev.req", "dev.resp",
    [](const Req& r, const shuttle::Meta&) { return Resp{/* ... */}; });

// requester
shuttle::Requester<Req, Resp> client("dev.req", "dev.resp");
auto call = client.send_serial(Req{21});
auto rsps = call.wait_all(1_ms);   // collect up to subscriber_count() replies
auto one  = call.recv(1_ms);       // one reply, std::optional
call.cancel();                     // stop accepting replies
call.revoke();                     // also revoke the request frame
```

The response topic and `corr_id` are conventions, not broker knowledge. A requester never cancels
implicitly; `cancel()` or `revoke()` is the explicit verb. On the SV side use `shuttle_requester`
and `shuttle_call`; the responder is an ordinary `shuttle_sink` / `shuttle_sink_nb` /
`shuttle_cleanup_sink` registered on the request topic, answering with
`shuttle_publisher #(Resp)::reply(resp, meta)`.

## Deliver later

```cpp
auto h1 = pub.publish_serial(msg, shuttle::after(10_us));     // simulation delay
auto h2 = pub.publish_serial(msg, shuttle::after(ev));        // sticky weave Event
auto h3 = pub.publish_serial(msg, shuttle::after_all({t1, t2}));

shuttle::Gate gate(shuttle::after(10_us));
auto h4 = pub.publish_serial(msg, gate.trigger());
gate.fire();                                                   // release now; false on repeat
```

A trigger is snapshotted at publish time; `fire()` means "the condition holds", so the frame is
delivered normally. `h.revoke()` is the other verb: settle without delivering, leaving a shared
trigger untouched for other frames. A bare `shuttle_trigger` in SV is a gate with no condition but
the release.

## Revoke a frame in flight

```cpp
auto sub = shuttle::subscribe_with_cleanup<UartTx>("uart0.tx",
    [](const UartTx& tx, const shuttle::Meta& m) {
      try {
        // ... may reach an in-weave blocking point ...
      } catch (const weave::CancelledError&) {
        throw;   // run the cleanup hook, then record the revocation
      }
    },
    [](const UartTx&, const shuttle::Meta&) { /* cleanup: must not block */ });

if (h.revoke()) { /* accepted while in flight */ }
shuttle::revoke_topic("uart0.*");    // every in-flight frame on a matching topic
shuttle::revoke_all();
```

A target that has not started settles `revoked` at once. A target at an in-weave blocking point is
cancelled there. A callback in out-of-weave blocking — a plain SV `#delay`, an `@` on an SV event —
runs to the end of that region; a `weave::shield` span is never cancelled, and the callback awaiting
its proxy is interrupted there while the span finishes underneath. Both still count `revoked` and
their answers are dropped. The cleanup hook runs before the cancel and may not block. No exception
type is thrown to signal a revocation; on the SV side it arrives as a cancelled wait.

## Diagnose a hang

The common first failure is a callback waiting on a frame only that callback can deliver:
`serial` and `ordered` are FIFO per chain, so publishing to your own topic inside a callback
and then `wait()`ing deadlocks by construction. Shuttle diagnoses it at the wait site and ends the
run through `weave::fatal`, with the wait graph. `unordered` installs no chain: a callback can
publish to its own topic and wait for that frame to finish.

The legal sibling is publishing to your own topic **without** waiting — a relay. Relay to a
different topic, or use a mailbox. A run that prints its pass marker but looks slow may be a
half-deadlock: compare `finished()` with `subscriber_count()`.

## Inspect the broker

```cpp
shuttle::broker::topics();                        // topics with at least one publication
auto info = shuttle::broker::topic_info("uart0.tx");
// published, delivered, dropped, retired, skipped, failed, revoked, deferred,
// subscriber_count, type_tag, retained
```

`dropped = retired + skipped + failed + revoked` holds at topic and subscriber level, so a
counter mismatch points at the layer that lost the frame.
