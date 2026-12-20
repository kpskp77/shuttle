# Conventions and diagnostics

## Conventions

### Time and timeouts

All SV timeouts are `longint ..._fs` arguments in femtoseconds, the simulation-wide unit; `0`
means wait forever. Build a bound with `weave_ns` / `weave_us` / `weave_ms` / `weave_s` (not bare
integer literals in an arbitrary timescale) and read the current time with `weave_now()`. The
package's timeunit/timeprecision is `1ps/1ps`; time values still cross as femtoseconds.

### Entry and scheduling vocabulary

- One registration = one subscriber = one entry. `shuttle_subscribe` registers a blocking entry
  (`shuttle_sink`, a task); `shuttle_subscribe_nb` registers a nonblocking entry
  (`shuttle_sink_nb`, a function); `shuttle_subscribe_with_cleanup` registers a blocking entry
  with a cleanup hook (`shuttle_cleanup_sink`). Do not infer the entry from which interfaces a
  class implements; register the object through the function that states the entry. If one object
  needs both entries, implement both interfaces and register it twice (two handles, two entries).
- `publish_now` calls only nonblocking entries synchronously on the publisher's stack; blocking
  targets are handled by the policy (`SHUTTLE_NOW_DEFER` default, `SHUTTLE_NOW_SKIP` or
  `SHUTTLE_NOW_REJECT`). `publish_serial`, `publish_ordered` and `publish_unordered` invoke
  whichever entry the registration used.
- SV has no closures. To put two behaviours behind one entry, create two objects; to get both a
  blocking and a nonblocking entry for the same object, register it twice.
- Topic patterns follow the same NATS syntax as C++. Wildcards belong to subscription patterns
  only; a malformed pattern or a wildcard in a publish name is rejected by the DPI layer and
  reported as a failed call/trace error.

### Shared constants

```systemverilog
// Entry capability (mirrors C++ Capability)
localparam int SHUTTLE_CAP_BLOCKING    = 1;
localparam int SHUTTLE_CAP_NONBLOCKING = 2;

// publish_now policy when a blocking target is met
localparam int SHUTTLE_NOW_REJECT = 0;  // fail: frame not published, error in last_error
localparam int SHUTTLE_NOW_SKIP   = 1;  // skip blocking targets; counted in skipped()
localparam int SHUTTLE_NOW_DEFER  = 2;  // default: hand to the topic's background serial chain

// Trigger kinds
localparam int SHUTTLE_TRIG_NONE  = 0;  // immediate
localparam int SHUTTLE_TRIG_DELAY = 1;  // trig_arg = delay in femtoseconds
localparam int SHUTTLE_TRIG_PUB   = 2;  // trig_arg = pub_id of another publication
localparam int SHUTTLE_TRIG_EDGE  = 3;  // trig_name = weave_edge name; trig_arg = fires to wait
localparam int SHUTTLE_TRIG_SV    = 4;  // trig_arg = SV-side trigger registry id

// Wait status
localparam int SHUTTLE_WAIT_OK        = 0;
localparam int SHUTTLE_WAIT_TIMEOUT   = 1;
localparam int SHUTTLE_WAIT_FAILED    = 2;  // subscriber failure (see first_error/last_error)
localparam int SHUTTLE_WAIT_CANCELLED = 3;  // frame revoked while the wait was parked

// Mailbox overflow policy (mirrors shuttle::OverflowPolicy)
localparam int SHUTTLE_OVERFLOW_DROP_OLDEST = 0;
localparam int SHUTTLE_OVERFLOW_DROP_NEWEST = 1;
```

`SHUTTLE_OVERFLOW_BLOCK` and `SHUTTLE_OVERFLOW_REJECT` have no SV counterpart: a delivery
callback must not block, and SV has no exception to reject with.

### Metadata and payload

`shuttle_meta` is the SV mirror of `shuttle::Meta`:

```systemverilog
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

`stamp` is `weave_now()` at publish time, the same instant as the C++ `weave::time_point`.
`topic_name` is the concrete topic, never the subscription pattern; `(topic_name, topic_seq)`
identifies the frame; `type_tag` is the publisher's tag. Subscriptions receive a copy of this
object per delivery.

Inside a dispatch callback (`shuttle_sink::invoke` or `shuttle_sink_nb::invoke_nb`), the helper
`shuttle_frame_bytes_(output byte b[])` pulls the current frame payload as a dynamic byte array.
It is valid only during the dispatch body under the single-active-process invariant; do not call
it from arbitrary SV processes. Typed message callbacks normally use their `unpack(payload)`
method instead.

## Choosing a primitive

| Need | Use |
|---|---|
| Fire and forget, immediate, no ordering requirement | `shuttle_publisher::publish_serial` (one FIFO per topic) |
| Fan-out with independent callback timing | `publish_ordered` (one background task per subscriber) |
| Independent callbacks, no ordering requirement | `publish_unordered` (one independent task per target, no chain) |
| Callback runs inline before `publish_now` returns | `publish_now` with nonblocking registrations (`shuttle_subscribe_nb`) |
| Decouple producer and consumer / poll or block for the next frame | `shuttle_mailbox #(T)` (decoded item) or `shuttle_mailbox_bytes` (raw bytes) |
| Request followed by one or more replies | `shuttle_requester` + a sink and `shuttle_publisher::reply` (correlation by `corr_id`) |
| Start a frame later, or on an edge / publication / task | `shuttle_trigger` (`after_delay`, `after_pub`, `after_edge`, or an SV-side subclass / watch wrapper) |
| Manual release in addition to a condition | C++ `Gate`; in SV race a manual `shuttle_trigger::new()` with `after_any`-style conditions in a custom trigger |
| Send a class handle with queues/interfaces | Reflect with `` `shuttle_reflect_begin(T) `` + `` `shuttle_this(shuttle_ref #(T)) ``, then `shuttle_publisher #(T)` / `shuttle_subscribe*` / `shuttle_mailbox #(T)` |
| Declare a message type and encode it | Reflection macros + `shuttle_publisher #(T)` / `sv/shuttle/codec.svh` |

## Failures and diagnostics

- **No exceptions.** Construction and registration failures are `null` handles or `valid() == false`
  with `last_error()` where the class provides it; otherwise the failure is logged at error level on
  the owning logger. A wait reports timeout/cancel through `ok == 0` or logs through the trace;
  `wait_done` returns no status and logs `error` for timeout/failure, `trace` for cancellation.
- **Error-level lines** mark failures the caller might otherwise miss: failed registration,
  `publish_serial` / `publish_ordered` / `publish_unordered` failure, `wait_done` timeout/failure,
  batch wait/quiesce
  timeout/failure, mailbox decode/free errors, `fire()` on a built-in trigger. `debug`/`trace`
  lines cover lifecycle and hot-path events; enable them with
  `SIMLOG_LEVEL="shuttle*=debug"`.
- **Contract calls that end the run.** A self-wait (`shuttle_wait_all` / `shuttle_quiesce_all`
  inside a delivery callback, or matching topic) is diagnosed before the first blocking point and
  ends the run through `weave::fatal`; no SV status represents it. `shuttle_sink_nb::invoke_nb`
  reaching a blocking point inside `publish_now` suspends the publisher's process, violating the
  nonblocking entry contract. A revoked frame's targets settle `revoked` regardless of whether their callback
  observed the cancellation; `SHUTTLE_WAIT_CANCELLED` is not a failure.
- **Terminal accounting.** `finished() = delivered + failed + retired + revoked`;
  `dropped = retired + skipped + failed + revoked` at subscription and topic level. A type
  mismatch is not a target and never appears in any counter. Subscriber handles in diagnostics
  are `sv sid N`; C++ handles are `cpp sub N`.
