# SystemVerilog API

The SV half is the package `sv/shuttle/shuttle_pkg.sv`, compiled with `weave_pkg` and `simlog_pkg` and
imported with `import shuttle_pkg::*;`. The message reflection macros live in
`sv/shuttle/reflect.svh` (included after the package, at compilation-unit scope). The package
defines the public classes, interfaces and functions described below; identifiers ending in `_`
are internal helpers and are not shown in this reference.

There are no exceptions on this side. A handle-returning constructor or factory reports failure by
returning `null` or an object whose `valid()` is false, with the reason in `last_error()` when the
class has one; other failures are written to the simlog trace, and waits report failure/timeout as
an `ok == 0` output or a `SHUTTLE_WAIT_*` status. `shuttle_c_last_error_()` is the DPI error
channel for the immediate-return entry points that do not expose `last_error()`.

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

## Publishing and subscribing

### Interfaces and registration

```systemverilog
interface class shuttle_sink;
  pure virtual task invoke(input byte payload[], input shuttle_meta meta);
endclass

interface class shuttle_sink_nb;
  pure virtual function void invoke_nb(input byte payload[], input shuttle_meta meta);
endclass

interface class shuttle_cleanup_sink extends shuttle_sink;
  pure virtual function void cleanup(input byte payload[], input shuttle_meta meta);
endclass

function automatic shuttle_subscription shuttle_subscribe(
    string topic, shuttle_sink cb, string type_tag);
function automatic shuttle_subscription shuttle_subscribe_nb(
    string topic, shuttle_sink_nb cb, string type_tag);
function automatic shuttle_subscription shuttle_subscribe_with_cleanup(
    string topic, shuttle_cleanup_sink cb, string type_tag);
```

| Entry point | Entry | Callback shape | May consume time |
|---|---|---|---|
| `shuttle_subscribe(topic, cb, tag)` | blocking | `task invoke(payload, meta)` | yes; runs on the background chain |
| `shuttle_subscribe_nb(topic, cb, tag)` | nonblocking | `function void invoke_nb(payload, meta)` | no; also invoked inline by `publish_now` |
| `shuttle_subscribe_with_cleanup(topic, cb, tag)` | blocking + cleanup | `task invoke` + `function void cleanup` | yes; cleanup must not block |

- **`type_tag` is required** at every registration entry point. Pass `T::type_tag` (or
  `$typename(T)`) to filter by type, or `"*"` to match every frame under the pattern regardless
  of tag (the SV counterpart of C++ `subscribe_bytes`). An empty tag is rejected at the DPI
  boundary: the registration fails, logs an error and returns `null`; no silent wildcard exists.
  A concrete tag is validated against the topic's type binding; a mismatch is reported by the C++
  side and fails the registration.
- **Pattern validation** uses the same rules as C++: empty pattern, empty segment (stray `.`),
  an embedded wildcard in a non-wildcard segment, or a non-final `>` logs an error and returns
  `null` without creating a subscriber.
- **Registration failure** returns `null` and logs an `error`-level line on the subscription
  logger; the specific reason is available through `shuttle_c_last_error_()`. The broker's own
  registration report is the single lifecycle line for a successful registration, so the SV
  wrapper adds no duplicate line.
- **Typed payloads.** The callback receives raw `byte payload[]`; unpack it with
  `T::unpack(payload)` (generated by the reflection macros) or handle the bytes directly. The
  broker never reinterprets payload bytes for an SV sink, so a `"*"` filter receives frames of
  every tag.
- **Unsubscribe and retirement.** Each SV registration gets a local SV id (`sid`) that is also
  the DPI handle. `shuttle_subscription::unsubscribe()` is idempotent; after it, the registry
  marks the id retired. A delivery that was already snapshotted and arrives after unsubscribing is
  dropped and reported back to C++ as retired, so the frame counts it `retired`, never
  `delivered`, and raises no failure. An id that was never registered is an error.
- **Cleanup hook.** `shuttle_subscribe_with_cleanup` takes a `shuttle_cleanup_sink`: `cleanup`
  runs in the revoking process, before the callback task is cancelled at its next in-weave blocking
  point, with the same `payload` and `meta` the callback was handed (valid only for the call's
  duration). It must not block and must be idempotent, and it must release what `invoke`
  acquired. Every target is revocable whether or not it has a hook; the hook only says where
  cleanup runs. A revoked frame's target is settled `revoked` by the broker whether or not its
  callback observed `SHUTTLE_WAIT_CANCELLED`. There is no nonblocking cleanup hook.

### Subscription handle

```systemverilog
class shuttle_subscription;
  function int id();
  function void unsubscribe();
endclass
```

`shuttle_subscription` is returned by `shuttle_subscribe*` and is also held by `shuttle_mailbox`,
`shuttle_serve`, `shuttle_requester` and `shuttle_ref_subscription`. There is no `valid()`
method; check the handle for `null`. `id()` returns the registration's SV id (also useful in
diagnostics). `unsubscribe()` is explicit and idempotent; it does not wait for in-flight
deliveries. There is no automatic unsubscribe when the SV object is garbage-collected — call
`unsubscribe()` or let the owning facade's `close()` do it.

### Publisher

```systemverilog
class shuttle_publisher #(type T = byte);
  function new(string topic);

  function shuttle_publication publish_now(T msg, int policy = SHUTTLE_NOW_DEFER);
  function shuttle_publication publish_serial(T msg, shuttle_trigger trig = null);
  function shuttle_publication publish_ordered(T msg, shuttle_trigger trig = null);
  function shuttle_publication publish_unordered(T msg, shuttle_trigger trig = null);
  function shuttle_publication reply(T msg, shuttle_meta request);

  function void set_retained(bit r);
endclass
```

`T` must follow the message-class convention: a `localparam string type_tag` and a
`function void pack(output byte q[$])` (the reflection macros generate both plus `unpack` and the
nested codec surface). `publish_now` / `publish_serial` / `publish_ordered` / `publish_unordered` mirror the C++
flavors one for one; the method name carries scheduling, with no mode argument.

| Method | Suspends | Returns immediately | Failure reporting |
|---|---|---|---|
| `publish_now(msg, policy)` | no in the synchronous section; skipped/deferred blocking targets handled per policy | after the synchronous nonblocking section | returns `null`; `now` is quiet (debug line only) because a reject is an expected outcome |
| `publish_serial(msg, trig)` | no | yes; frame waits for `trig` first | returns `null` and logs an error |
| `publish_ordered(msg, trig)` | no | yes; one background task per target | returns `null` and logs an error |
| `publish_unordered(msg, trig)` | no | yes; one independent background task per target | returns `null` and logs an error |
| `reply(msg, request)` | no | after the synchronous nonblocking section | returns `null` and logs an error |
| `set_retained(bit r)` | no | yes | logs on invalid topic via DPI; no return |

- **`publish_now`** runs only nonblocking entries synchronously on the publisher's stack. With
  `SHUTTLE_NOW_REJECT`, meeting any blocking target fails the call, returns `null` and leaves the
  frame unpublished (no sequence/retained/counter change; reason in `shuttle_c_last_error_()`).
  `SHUTTLE_NOW_SKIP` removes blocking targets from this frame's target set; they are counted in
  `skipped()`. `SHUTTLE_NOW_DEFER` (default) hands them to the topic's background serial chain;
  the returned handle covers them through `done()` / `wait_done()`. The returned handle is valid
  for the whole frame, including deferred targets.
- **`publish_serial`** enqueues one background frame on the topic's serial FIFO chain; callback
  invocation order is join order (publish order for immediate triggers). Both blocking and
  nonblocking entries are supported.
- **`publish_ordered`** starts one background task per target subscriber; subscriptions run
  concurrently with each other, with per-`(topic, subscriber)` FIFO order. Both entry kinds are
  supported.
- **`publish_unordered`** starts one independent background task per target subscriber and
  returns immediately. It joins no chain, so units for the same subscriber may overlap and
  complete in any order; an `unordered` unit may overtake or be overtaken by `serial`/`ordered`
  frames on the same topic. Both entry kinds are supported, and a trigger gates only these units'
  own start.
- **`reply(msg, request)`** publishes on the publisher's topic as the answer to `request`: it
  uses `publish_now` with `SHUTTLE_NOW_SKIP` and writes `request.corr_id` into the response
  frame's `Meta::corr_id`. This is the only SV publish path that sets a correlation id;
  `publish_now` / `publish_serial` / `publish_ordered` / `publish_unordered` leave it 0 so ordinary
  publishers do not deal with correlation. Blocking entries on the response topic are never reply targets and
  are counted `skipped()`.
- **Failure of `publish_*`** means the DPI call returned no positive pub id; the reason is in
  `shuttle_c_last_error_()`. Background target failures (callback exception or impossible decode,
  where SV can surface it) are recorded on the returned `shuttle_publication` (`first_error()`,
  `failed` counters), not returned by the publish call.
- **Retained.** `set_retained(true)` makes the broker latch the latest frame for the topic; new
  matching subscribers receive it at registration. `set_retained(false)` clears the latch. Only
  the latest frame is replayed. The SV blocking entry is replayed asynchronously through a
  background simulation process; C++ and nonblocking entries complete the replay inside the
  registration call. Retained state does not affect sequence numbers or revocation.
- **`T::type_tag`** is sent on every publish; the empty tag and `"*"` are rejected at the DPI
  boundary (wildcards belong to subscriptions only). The publisher object holds only the topic
  string; copies of a frame hold their own payload copy.

### Publication handle

```systemverilog
class shuttle_publication;
  function int id();
  function bit valid();
  function bit done();
  task wait_done(longint timeout_fs = 0);
  function int subscriber_count();
  function int finished();
  function int skipped();
  function int deferred();
  function int retired();
  function int revoked();
  function bit revoke();
  function bit revoke_requested();
  function string first_error();
endclass
```

The table mirrors C++ `Publication`, with SV-appropriate status handling:

| Member | Suspends | Result / failure |
|---|---|---|
| `id()` | no | numeric frame id; `0` for an invalid handle |
| `valid()` | no | `false` for a null/unpublished handle; stays true after completion |
| `done()` | no | `finished() == subscriber_count()`; false on invalid handle |
| `wait_done(timeout_fs = 0)` | yes, until complete or deadline | no return status; logs errors (`error` on timeout/failure, `trace` on normal/cancelled completion) and returns. `0` = wait forever. Check `first_error()` / counters after it returns to distinguish `FAILED` from `OK`. |
| `subscriber_count()` | no | target count snapshot, excluding skipped; 0 on invalid handle |
| `finished()` | no | terminal targets (delivered or failed/retired/revoked); 0 on invalid |
| `skipped()` | no | targets excluded by `NowPolicy::skip`; 0 on invalid |
| `deferred()` | no | targets handed to the background serial chain by `publish_now` defer; transient count |
| `retired()` | no | snapshotted subscribers unsubscribed before callback start; counted in `finished()` |
| `revoked()` | no | targets settled revoked; counted in `finished()` |
| `revoke()` | no | `1` if this call newly accepted revocation, `0` if terminal/already revoking/invalid; never waits |
| `revoke_requested()` | no | latched `1` once revocation was ever accepted (stays true after completion) |
| `first_error()` | no | text of the first subscriber failure; empty string if none / invalid |

- **`wait_done` status mapping.** Internally it receives `SHUTTLE_WAIT_OK` (all targets complete,
  possibly with failures), `SHUTTLE_WAIT_TIMEOUT`, `SHUTTLE_WAIT_FAILED` (a subscriber failure or
  internal error) or `SHUTTLE_WAIT_CANCELLED` (the frame was revoked while this wait was
  parked). A timeout or failure writes an `error`-level line with `first_error()` (or the DPI
  error channel when no subscriber text exists). A cancelled wait writes only a `trace` line: it
  is not an error and not a failure, and the broker settles the target as revoked. `wait_done`
  does not throw and does not return a status; if you need to branch, call `done()` after it
  returns and inspect `first_error()` / the counters.
- **Revocation.** `revoke()` is nonblocking and idempotent, matching C++: not-started targets are
  dropped, running targets get their cleanup hook and are cancelled at their next in-weave
  blocking point. In out-of-weave blocking (a plain SV `#delay`, a native `@` wait) the cancel
  stays armed and lands at the callback's next in-weave blocking point; if the callback returns
  without another one, it still ends `revoked` — the broker settles it from its own state — and
  any answer it produces is withheld by the `shuttle_serve` adapters. A `weave::shield` span is
  never cancelled: the callback awaiting its proxy is interrupted there while the span finishes
  underneath. Targets already finished stay `delivered`.
- **Counters.** `finished() = delivered + failed + retired + revoked`, with a revoked target
  counted in `finished()` and `revoked()`. `subscriber_count() + skipped()` is the complete
  name ∩ type target set at snapshot. Topic and subscription counters obey
  `dropped = retired + skipped + failed + revoked`.

### Batch operations

```systemverilog
function automatic int shuttle_revoke_topic(string pattern);
function automatic int shuttle_revoke_all();

task automatic shuttle_wait_topic(string pattern, longint timeout_fs = 0);
task automatic shuttle_wait_all(longint timeout_fs = 0);

task automatic shuttle_quiesce_topic(string pattern, longint timeout_fs = 0);
task automatic shuttle_quiesce_all(longint timeout_fs = 0);
```

| Call | Suspends | Returns | Failure / tracing |
|---|---|---|---|
| `shuttle_revoke_topic(pattern)` | no | number of in-flight frames newly moved into revoking | invalid pattern returns 0 (error channel); does not wait |
| `shuttle_revoke_all()` | no | number newly revoked | does not wait |
| `shuttle_wait_topic(pattern, timeout_fs)` | yes over call-time snapshot | `void` | logs error on timeout/failure; `timeout_fs = 0` waits forever; revoked frames satisfy the wait |
| `shuttle_wait_all(timeout_fs)` | yes over call-time snapshot | `void` | same |
| `shuttle_quiesce_topic(pattern, timeout_fs)` | yes, loop over fresh snapshots | `void` | timeout logs error; returns only when a pass finds no matching active frame |
| `shuttle_quiesce_all(timeout_fs)` | yes, loop over fresh snapshots | `void` | same |

- **Batch revocation semantics** are identical to C++: active set only (future publishes, retained
  values, sequences and topic lifetimes untouched), snapshot copied before revoking, idempotent
  return counts (a second call over the same frames returns 0). `shuttle_revoke_topic` uses the
  subscription pattern syntax; a malformed pattern yields 0 and an error line.
- **Batch waits** snapshot active frames at call time and wait only for that snapshot; a frame
  published after the snapshot is taken is not included. Failures are not aggregated — keep the
  `shuttle_publication` handle if you need `first_error()`. A revoked frame still completes and
  satisfies the wait. `shuttle_wait_all` inside a delivery callback is a self-wait fatal (the
  snapshot includes the frame being delivered); `shuttle_wait_topic` is fatal only when its
  pattern covers the currently delivered concrete topic; waiting for an unrelated topic is legal.
  The same rule applies to `shuttle_quiesce_*`.
- **Quiescence** loops over fresh snapshots until a pass sees an empty matching set; there is no
  blocking point between that check and return. A continuous publisher can keep an untimed quiesce
  waiting forever; the timed form returns after the deadline with an error line. Quiescence does
  not cancel or revoke frames.

## Triggers

### Trigger class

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

| Member | Suspends | Contract |
|---|---|---|
| `shuttle_trigger::none()` | no | Immediate trigger (`kind = SHUTTLE_TRIG_NONE`); frame starts at once. |
| `after_delay(fs)` | no (dispatch waits) | Starts after `fs` femtoseconds of simulation time. |
| `after_pub(h)` | no (dispatch waits) | Starts when publication `h` completes (success or failure both count as done). `h` must be valid; `id()` is captured. |
| `after_edge(e)` | no (dispatch waits on the edge) | Starts when the named `weave_edge` fires. Only the edge name crosses the boundary; C++ resolves it in weave's edge table. Edge semantics, not a latch: a fire before the wait is lost until the next fire. One fire: `arg_ = 0` is clamped to 1 by C++; for a counted condition use a watch wrapper's `after(n)`. A null/invalid edge logs an error. |
| `new()` (no arguments) | no | An **SV-side condition** (`kind_ = SHUTTLE_TRIG_SV` by default), base implementation is a manual release via `fire()`. A subclass may override `wait_ready()`. |
| `wait_ready()` | yes (in the frame's delivery process); a native `@` / `#delay` in it is out-of-weave blocking, not an in-weave blocking point | The whole extension point for an SV-side condition: write the plain wait the design needs (`repeat (3) @(posedge vif.clk);`, `@(vif.valid);`). It runs on demand inside this frame's delivery process; no background checker or per-edge DPI is armed. |
| `wait_release()` | yes | Internal/public-for-export: races `wait_ready()` against the manual release and drops the loser. Do not call from user code. |
| `fire()` | no | Manual release for an SV-side trigger: sets the sticky `fired_` flag and wakes every current and future frame waiting on this object. Idempotent. Calling it on a built-in trigger (delay/pub/edge) logs an error and does nothing. Delivered normally, not revoked. |
| `fired()` | no | Whether `fire()` has latched this trigger; a late wait returns immediately once true. |
| `drop()` | no | Removes this object's registry entry. A frame created afterwards waits on a stale id and reports a trigger failure; a wait already in flight is unaffected. Optional, bounds a long run's registry. |
| `publish_id()` | no | Internal/public accessor: allocates and returns the SV-object registry id on first publish. Only the id crosses the DPI boundary; the object and all its state stay in SV. |

- **SV-side conditions and `fire()`.** A default-constructed `shuttle_trigger` or a subclass of
  it owns its wait in SV; only its registry id travels in `arg_`. `fire()` is "the condition
  holds now" and delivers the frame normally; it is not `revoke()` (which settles the frame
  without delivery). `wait_release()` runs the override and the manual-release wait side by
  side so a `fire()` abandons an overriding wait (even a native `@`) promptly.
- **Built-in vs SV-side.** `after_delay`, `after_pub` and `after_edge` are built-in kinds
  evaluated by C++/weave; `new()`/a subclass is the SV-side kind. `fire()` is valid only for the
  SV-side kind. `shuttle_trigger` objects created by the watch macros are SV-side conditions.
- **Snapshot first.** Like C++, a trigger only delays the frame's background start; the payload
  copy and subscriber set are fixed at publish time. A pending trigger does not hold the topic's
  serial chain; frames join the chain when released. A trigger may be shared by several frames,
  each waiting independently on the same object/condition; `fire()` releases all of them.

### Interface-edge watch wrappers

`@(posedge vif.clk)` is procedural code and `always` only exists in module/interface scope, so the
package provides three macros that generate a wrapper class holding an interface handle and an
`after(n)` trigger factory:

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

- Both generated classes live at package or compilation-unit scope, side by side; the trigger
  class is emitted first because the wrapper's `after()` names it.
- `after(n)` returns a new `shuttle_trigger` subclass whose `wait_ready()` performs
  `repeat(n) @(...)`; `n < 1` is clamped to 1. The count is an argument, not a class: one wrapper
  serves every count, and each trigger is its own condition with its own `fire()` and sticky
  flag. Hoist the result (`shuttle_trigger t = w.after(3);`) when publishing repeatedly; each
  call allocates a trigger and a registry id.
- Polarity is the macro name, never a runtime parameter. Gating
  (`@(posedge vif.clk iff vif.ready)`) and multi-signal conditions are a custom
  `shuttle_trigger` subclass overriding `wait_ready()`.
- **Revocation boundary for native waits.** A native `@` wait is out-of-weave blocking: a revoked
  frame is settled immediately and never delivered (dispatch re-checks the target's terminal
  state when the wait returns), but that delivery's SV process stays parked until the edge (or
  `fire()`) arrives. This is the same boundary as a bare `#delay` in an SV callback. A C++ waiter
  using `after(weave::sv::Edge)` or an SV condition built on `weave_edge` has a cancellable
  `Edge::wait()` instead.
- VCS 2018.09 treats `edge` as a reserved word (Verilog-AMS); use `edge_name_` internally and
  choose user signal names accordingly. Class methods cannot be overloaded in this simulator
  vintage, hence the separate `after_edge` / wrapper `after(n)` names.

### Trigger example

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

## Mailbox

An SV mailbox is a pure-SV subscription queue: it registers through `shuttle_subscribe_nb` (its
push never blocks), owns an SV queue and a `weave_notify` wakeup, and needs no DPI mailbox entry.

```systemverilog
class shuttle_mailbox_item;
  byte         value[];
  shuttle_meta meta;
  function new(input byte d[], input shuttle_meta m);
endclass

class shuttle_mailbox;
  function new(string pattern, string type_tag, int capacity = 0,
               int overflow = SHUTTLE_OVERFLOW_DROP_OLDEST);

  function bit valid();
  function bit try_recv(output shuttle_mailbox_item item);
  task automatic recv(output bit ok, output shuttle_mailbox_item item,
                      input longint timeout_fs = 0);

  function int size();
  function longint received();
  function longint overflowed();
  function bit closed();
  function void close();
endclass
```

| Member | Suspends | Contract |
|---|---|---|
| `new(pattern, type_tag, capacity, overflow)` | no | Registers a nonblocking subscriber with the given explicit `type_tag` (`"*"` matches every tag; `""` is rejected). `capacity == 0` is unbounded. `overflow` is `SHUTTLE_OVERFLOW_DROP_OLDEST` (default) or `SHUTTLE_OVERFLOW_DROP_NEWEST`. Pattern/type failures leave the mailbox unusable; DPI logs the reason. |
| `valid()` | no | True when construction registered successfully; it is a handle check, not an "open" check — after `close()` it remains true. Check `closed()` for open state. |
| `try_recv(item)` | no | Returns `1` and pops the oldest item, or `0` with `item = null` when empty. Does not block and works on a closed mailbox to drain queued items. |
| `recv(ok, item, timeout_fs)` | queued, at most `timeout_fs` | Blocks until an item is available, the deadline expires, or the mailbox is closed and drained. On success `ok = 1` and `item` is the oldest item; `ok = 0`, `item = null` on timeout or closed+drained. `timeout_fs = 0` waits forever. The queue is checked before the deadline, so an already-delivered frame never turns into a timeout. |
| `size()` | no | Current queued item count. |
| `received()` | no | Frames pushed into the queue (including items later evicted by `drop_oldest`). A closed mailbox ignores new pushes. |
| `overflowed()` | no | Items dropped due to a bounded queue: `drop_oldest` pops the front and counts; `drop_newest` discards the incoming item and counts. |
| `closed()` | no | True after `close()`. |
| `close()` | no | Idempotent: unsubscribes (no new frames targeted; snapshotted not-yet-started deliveries retire) and wakes every blocked `recv`; queued frames stay readable until drained. `close()` on an already-closed mailbox does nothing. |

- **Ordering.** Queue order = callback invocation order: `publish_serial` join order,
  `publish_ordered` per-subscriber chain order (publish order), `publish_now` registration
  order among nonblocking entries; `publish_unordered` promises no ordering. Cross-flavor
  ordering is not promised.
- **Counters.** Queue-level `received()` / `overflowed()` / `size()` are separate from the
  subscription's delivery-level `dropped` counters (a mailbox is a normal subscriber and receives
  retained replay like any other). `try_recv` / `recv`/ `recv(timeout)` move items out of the
  queue; `close()` does not erase them.
- **Mailbox item.** `shuttle_mailbox_item` carries the raw encoded payload bytes in `value[]` and
  the frame's `shuttle_meta`; it is the untyped SV mirror of `shuttle::MailboxItem<T>`. The typed
  reference-owned variant is `shuttle_ref_mailbox #(T)` with `shuttle_ref_mailbox_item #(T)`.
- **Failure reporting.** No SV exceptions: pattern/type registration errors log through the
  subscription path; queue overflow under `drop_*` counts `overflowed`; an empty `recv` after close
  is reported by `ok == 0` (not an exception). A `recv` on a `null` mailbox handle is a null object
  dereference; check `valid()` after construction.

## Request and response

### Responder interfaces and serve

```systemverilog
interface class shuttle_responder #(type TReq, type TResp);
  pure virtual task respond(input TReq req, input shuttle_meta meta, output TResp resp);
endclass

interface class shuttle_responder_nb #(type TReq, type TResp);
  pure virtual function TResp respond_nb(input TReq req, input shuttle_meta meta);
endclass

interface class shuttle_cleanup_responder #(type TReq, type TResp)
    extends shuttle_responder #(TReq, TResp);
  pure virtual function void cleanup(input TReq req, input shuttle_meta meta);
endclass

class shuttle_serve #(type TReq, type TResp);
  static function shuttle_serve blocking(string req_pattern, string resp_topic,
                                         shuttle_responder #(TReq, TResp) handler);
  static function shuttle_serve with_cleanup(string req_pattern, string resp_topic,
                                             shuttle_cleanup_responder #(TReq, TResp) handler);
  static function shuttle_serve nonblocking(string req_pattern, string resp_topic,
                                             shuttle_responder_nb #(TReq, TResp) handler);

  function bit valid();
  function string last_error();
  function shuttle_subscription subscription();
endclass
```

`shuttle_serve` owns one responder registration. The factory names the entry, mirroring C++
`serve(handler)` vs `serve(nb(handler))` vs `serve_with_cleanup`:

| Factory | Entry | Handler shape |
|---|---|---|
| `::blocking(pattern, resp, handler)` | blocking; runs on the background chain and may consume time | `task respond(req, meta, output resp)` |
| `::nonblocking(pattern, resp, handler)` | nonblocking; invoked inline on the caller's stack (including inside `send_now`) | `function TResp respond_nb(req, meta)` |
| `::with_cleanup(pattern, resp, handler)` | blocking + cleanup hook | `task respond(req, meta, output resp)` and `function void cleanup(req, meta)` |

- **Validation.** `req_pattern` and `resp_topic` must both be non-empty and must differ;
  otherwise the returned service has `valid() == false` and `last_error()` holds
  `shuttle: serve needs two non-empty topic names` or
  `shuttle: request and response topics must differ` (a debug line is logged). No publisher or
  subscription is created in that case. A subscribe failure (bad pattern/type tag) likewise
  leaves `valid() == false`, with `last_error()` from the DPI error channel. Successful
  registration is reported through the broker's own registration line; the service's `valid()` is
  true and `subscription()` returns the registration handle.
- **Handler and reply.** The adapter unpacks the request with `TReq::unpack(payload)`, calls the
  handler with the decoded request and `shuttle_meta`, then publishes the returned `TResp` through
  `shuttle_publisher::reply(resp, meta)`: the response is a `publish_now` frame with
  `SHUTTLE_NOW_SKIP` and the request's `corr_id`. Thus nonblocking responders answer on the
  requester's stack before `send_now` returns; blocking responders answer from the background
  chain. A blocking entry subscribed on the response topic is never a reply target (`skipped()`).
- **Cleanup hook.** `::with_cleanup` registers a blocking entry carrying
  `shuttle_cleanup_responder::cleanup(TReq req, shuttle_meta meta)`; the adapter decodes the
  request before calling it, so the hook receives the same typed request the handler got. It runs
  in the revoking process before the handler task is cancelled at its next in-weave blocking
  point, must not block and must be idempotent. No nonblocking cleanup twin exists.
- **Revoked requests.** A blocking adapter checks the broker's frame-revoked flag before
  publishing: if the request frame was revoked, the answer computed by the handler is dropped and
  never published to a requester that already gave up. A nonblocking handler is a function entry
  with no blocking point at which cancellation could land, so it always finishes inline. The handler is invoked only through the
  service; a revoked frame's target still settles `revoked` from broker state.
- **Failures.** There are no SV exceptions. Handler failures are recorded by the broker as the
  request target's failure (SV has no exception to propagate); `shuttle_serve` itself reports only
  construction/registration failures through `valid()` / `last_error()`. `last_error()` is the
  service's own validation/registration reason.

### Requester and call

```systemverilog
class shuttle_requester #(type TReq, type TResp) extends shuttle_reply_target_;
  function new(string req_topic, string resp_topic);

  function bit valid();
  function string last_error();
  function string req_topic();
  function string resp_topic();
  function int inflight();
  function longint stale_responses();

  function shuttle_call #(TResp) send_now(TReq req, int policy = SHUTTLE_NOW_DEFER);
  function shuttle_call #(TResp) send_serial(TReq req, shuttle_trigger trig = null);
  function shuttle_call #(TResp) send_ordered(TReq req, shuttle_trigger trig = null);
  function shuttle_call #(TResp) send_unordered(TReq req, shuttle_trigger trig = null);
endclass

class shuttle_call #(type TResp);
  function int unsigned corr_id();
  function shuttle_publication publication();
  function int queued();
  function bit cancelled();

  task automatic recv(output bit ok, output TResp msg, input longint timeout_fs = 0);
  task automatic wait_for(input int n, output TResp out[$], input longint timeout_fs = 0);
  task automatic wait_all(output TResp out[$], input longint timeout_fs = 0);

  function bit revoke();
  function void cancel();
endclass
```

| Requester member | Suspends | Contract |
|---|---|---|
| `new(req_topic, resp_topic)` | no | Validates non-empty and distinct topics; on error leaves `valid() == false`, `last_error()` set, logs debug. Subscribes the response topic as a nonblocking typed entry with `TResp::type_tag`; successful construction leaves `valid() == true`. |
| `valid()` / `last_error()` | no | Whether construction fully succeeded, and its reason. `req_topic()` / `resp_topic()` return the stored names (even after failure). |
| `inflight()` | no | Number of live slots in the requester's call table; cancelled calls are pruned on the next `send_*`, so a cancelled call can still be counted until then. |
| `stale_responses()` | no | Replies whose `corr_id` matched no live call: cancelled/timed-out/dropped calls. Counted, never reported as errors. |
| `send_now(req, policy)` | no (synchronous section) | Publishes through `publish_now` with default `SHUTTLE_NOW_DEFER`; returns a call or `null` on failure (reason in `last_error()`). A nonblocking responder's reply is already queued when this returns. |
| `send_serial(req, trig)` | no | Background serial publish; returns the call immediately; replies arrive later and are routed by `corr_id`. |
| `send_ordered(req, trig)` | no | Background publish, FIFO per subscriber; returns the call immediately. |
| `send_unordered(req, trig)` | no | Background publish, one independent task per target, no ordering; returns the call immediately. |

- **Correlation.** `corr_id` comes from `shuttle_c_take_corr_id_()`, the same broker-level sequence
  C++ requesters use. The value is never 0 (0 is reserved for uncorrelated frames). The call slot
  is registered in the requester's table before publishing, so a synchronous responder's reply
  finds it; if publishing fails, the slot is removed and `send_*` returns `null` with
  `last_error()` set (the request may already have reached targets; the failure concerns the
  completion handle).
- **Response routing.** The response subscription is nonblocking and delivers on the responder's
  stack (or inline in `publish_now`), so accepting a response is pure bookkeeping: unpack
  `TResp`, route by `corr_id`, queue on the call or count stale. Frames for an unknown or
  cancelled call are discarded and counted in `stale_responses()`. A response with the wrong type
  never reaches the requester (type-disjoint target).
- **Call lifetime.** A call stays in the requester table until cancelled/pruned; `publication()`
  is the request frame handle (null until publish succeeds) and exposes `subscriber_count()` (the
  expected reply count for `wait_all()`), `done()`, `wait_done()` and `first_error()`. SV has no
  weak references, so a call merely forgotten by the caller is not detectable: call `cancel()` or
  `revoke()` when done; cancelled calls are removed from the table on the next send.

#### Call methods

| Member | Suspends | Contract |
|---|---|---|
| `corr_id()` | no | Correlation id of this request (never 0). |
| `publication()` | no | Request frame's `shuttle_publication`, or `null` until the publish succeeded. |
| `queued()` | no | Unread replies currently queued for this call. |
| `cancelled()` | no | Sticky cancellation flag. |
| `recv(ok, msg, timeout_fs)` | queued, at most bound | Returns the oldest reply in `msg` with `ok = 1`; on timeout or cancellation `ok = 0` and `msg` is left unassigned. `timeout_fs = 0` waits forever. Queue is checked before the deadline so an already-queued reply is never lost to a timeout. |
| `wait_for(n, out, timeout_fs)` | bounded | Collects up to `n` replies within one deadline for the whole wait (not per reply). Returns fewer than `n` if the deadline expires or the call is cancelled; `out` is always a new queue (deleted first). |
| `wait_all(out, timeout_fs)` | bounded | `wait_for(publication().subscriber_count(), out, timeout_fs)`; `n = 0` if `publication()` is null. Assumes each target answers exactly once; use `wait_for`/`recv` for a responder that may not answer. |
| `revoke()` | no | If already cancelled, returns 0 without touching the frame. Otherwise calls `publication().revoke()` (if valid), then `cancel()`; returns what the frame's `revoke()` answered (`1` newly accepted, `0` already terminal/revoking). Idempotent on the call. |
| `cancel()` | no | Stops accepting replies: sets cancelled, deletes queued replies, closes the wake notification (never suspends), wakes a blocked `recv`/wait to return `ok == 0`. Later replies count stale. Idempotent. |

### Request/response example

```systemverilog
class Doubler implements shuttle_responder #(XRqReq, XRqResp);
  virtual task respond(input XRqReq req, input shuttle_meta meta, output XRqResp resp);
    #(10ns);                        // a blocking responder may consume time
    resp      = new();
    resp.data = req.op * 2;
  endtask
endclass

shuttle_serve #(XRqReq, XRqResp) svc =
    shuttle_serve #(XRqReq, XRqResp)::blocking("sv.rq.req", "sv.rq.resp", new Doubler());
if (!svc.valid()) $fatal(1, "%s", svc.last_error());

shuttle_requester #(XRqReq, XRqResp) rq = new("sv.rq.req", "sv.rq.resp");
if (!rq.valid()) $fatal(1, "%s", rq.last_error());
shuttle_call #(XRqResp) call = rq.send_now(req);
if (call != null) begin
  bit ok;
  XRqResp reply;
  call.recv(ok, reply, weave_us(1));
  if (!ok) $fatal(1, "no reply");
end

// Nonblocking service and cleanup service
shuttle_serve #(XRqReq, XRqResp) svc_nb =
    shuttle_serve #(XRqReq, XRqResp)::nonblocking("sv.rq2.req", "sv.rq2.resp",
                                                   new FastDoubler());
shuttle_serve #(XRqReq, XRqResp) svc_clean =
    shuttle_serve #(XRqReq, XRqResp)::with_cleanup("sv.rq3.req", "sv.rq3.resp",
                                                   new CleanDoubler());
```

## Object references

Reference messaging sends an object handle across frames without adding a new transport. The
payload is a 4-byte big-endian `u32` id; the type tag defaults to `$typename(T)`. The frame is an
ordinary value frame, so name ∩ type targeting, retained replay, triggers, ordering and
cross-language routing behave exactly as for a reflected message. The id table is internal and
per `#(T)` specialization; only the owning side resolves an id. Ids are allocated monotonically,
never reused; the table holds a strong reference.

### Reference interfaces and codecs

```systemverilog
interface class shuttle_ref_sink #(type T);
  pure virtual task invoke_ref(input T value, input shuttle_meta meta);
endclass

interface class shuttle_ref_sink_nb #(type T);
  pure virtual function void invoke_ref_nb(input T value, input shuttle_meta meta);
endclass

interface class shuttle_ref_cleanup_sink #(type T) extends shuttle_ref_sink #(T);
  pure virtual function void cleanup_ref(input T value, input shuttle_meta meta);
endclass

class shuttle_ref_msg #(type T);
  static function T unpack(input byte payload[]);
endclass

class shuttle_ref_codec #(type T);  // for use as a nested field codec
endclass
```

- `invoke_ref` is a task: a blocking receiver may consume simulation time (it runs on the serial
  chain). `invoke_ref_nb` is a function and must not suspend (also used inline by `publish_now`).
  `cleanup_ref` is the hook flavour: it runs in the revoking process before the delivery task is
  cancelled and receives the resolved handle. `cleanup_ref` must not block or throw and must be
  idempotent.
- A class cannot implement `shuttle_ref_sink #(A)` and `shuttle_ref_sink #(B)` at once: both
  declare `invoke_ref`, and the compiler reports a duplicate declaration. Choose one shape:
  implement the untyped `shuttle_sink` / `shuttle_sink_nb` once and dispatch on
  `meta.type_tag`, using `shuttle_ref_msg #(T)::unpack(payload)` per arm; use one
  `shuttle_ref_sink #(Base)` for a hierarchy and `$cast` down inside `invoke_ref`; or use one
  `shuttle_ref_mailbox #(T)` per type drained by a service loop.
- `shuttle_ref_codec #(T)` is the codec for a field inside a reflected value message: declare
  `typedef shuttle_ref_codec #(FObj) FObj_link;` then
  `` `shuttle_field(obj, FObj_link) ``. The codec encodes the reference as a `shuttle_u32` id
  (matching C++ `Reader`/`Writer` big-endian `u32`), and resolves through the same per-`T`
  table. Request/response needs no reference flavour: `shuttle_requester` / `shuttle_serve` carry
  any reflected message, and a message can embed references via this codec.

### Reference publisher

```systemverilog
class shuttle_ref_publisher #(type T);
  function new(string topic, string type_tag = $typename(T));

  function shuttle_publication publish_now(T obj, int policy = SHUTTLE_NOW_DEFER);
  function shuttle_publication publish_serial(T obj, shuttle_trigger trig = null);
  function shuttle_publication publish_ordered(T obj, shuttle_trigger trig = null);
  function shuttle_publication publish_unordered(T obj, shuttle_trigger trig = null);
  function void set_retained(bit r);

  function void free(T obj);
  function void clear();
endclass
```

- `new(topic, type_tag)` uses `$typename(T)` by default. The tag must never be empty and must
  never be `"*"`: wildcards belong to subscriptions. For a cross-language peer, pass the mirror's
  spelling explicitly (the default includes the declaring scope, e.g. `my_module.FObj`); the C++
  peer reflects a struct with one `u32` field.
- `publish_now` / `publish_serial` / `publish_ordered` / `publish_unordered` have the same
  scheduling contracts as `shuttle_publisher`; they encode the object's id and return `null` on
  failure (error channel for `now`, error log for `serial`/`ordered`/`unordered`). A `null` handle logs an error and returns `null`
  without publishing. `set_retained(bit r)` enables/clears the retained latch for the topic.
- `free(obj)` drops the id bound to `obj`: call it once no in-flight or retained frame carries
  the object. A later delivery of a frame carrying the freed id logs an error and resolves to
  `null` (never a silent alias); a reference mailbox counts it in `unresolved()`. `clear()` drops
  every id this publisher handed out (teardown). There is no `alloc`, id→object lookup, id-table
  access or lookup DPI entry. `free` is named so because VCS 2018.09 reserves `release`.

### Reference subscription

```systemverilog
class shuttle_ref_subscription #(type T);
  static function shuttle_ref_subscription blocking(string topic,
                                                    shuttle_ref_sink #(T) sink,
                                                    string type_tag = $typename(T));
  static function shuttle_ref_subscription nonblocking(string topic,
                                                       shuttle_ref_sink_nb #(T) sink,
                                                       string type_tag = $typename(T));
  static function shuttle_ref_subscription with_cleanup(string topic,
                                                        shuttle_ref_cleanup_sink #(T) sink,
                                                        string type_tag = $typename(T));

  function bit valid();
  function int id();
  function void unsubscribe();
endclass
```

- `blocking` / `nonblocking` / `with_cleanup` choose the entry by the factory name, mirroring
  `shuttle_subscribe` / `shuttle_subscribe_nb` / `shuttle_subscribe_with_cleanup`. A null sink
  logs an error and returns an invalid handle (`valid() == false`). `with_cleanup` is blocking
  only; a nonblocking function entry never reaches a blocking point for a hook.
- `type_tag` defaults to `$typename(T)`; pass `"*"` to receive every tag under the topic pattern
  (C++ `subscribe_bytes` counterpart), or the mirror's spelling for a cross-language type. An
  empty tag is rejected at the DPI boundary. `valid()`, `id()` and `unsubscribe()` have the same
  semantics as `shuttle_subscription`.

### Reference mailbox

```systemverilog
class shuttle_ref_mailbox_item #(type T);
  T            value;
  shuttle_meta meta;
  function new(T value, shuttle_meta meta);
endclass

class shuttle_ref_mailbox #(type T);
  function new(string topic, string type_tag = $typename(T), int capacity = 0,
               int overflow = SHUTTLE_OVERFLOW_DROP_OLDEST);

  function bit valid();
  function bit try_recv(output shuttle_ref_mailbox_item #(T) item);
  task automatic recv(output bit ok, output shuttle_ref_mailbox_item #(T) item,
                      input longint timeout_fs = 0);

  function int size();
  function longint received();
  function longint overflowed();
  function longint unresolved();
  function bit closed();
  function void close();
endclass
```

The reference mailbox has the same queue semantics as `shuttle_mailbox`, with items holding the
resolved handle `value` instead of raw bytes. `unresolved()` counts frames whose payload was not a
4-byte id (`0`) or whose id is unknown to the `#(T)` table (freed, or sent by another type); such
a frame is not queued and logs an error. `recv`/`try_recv`/`close`/`closed`/`size`/`received`/
`overflowed` behave as for the untyped mailbox. `valid()` is the registration check; `close()`
unsubscribes and wakes waiters, and queued items remain readable.

## Codec

The SV codec is byte-for-byte compatible with `<shuttle/codec.hpp>`:

- fields encode in declaration order, no names or padding;
- integers are big-endian by width; signed values are two's complement;
- `shortreal` / `real` use IEEE-754 bits, big-endian;
- `bool` is one byte `0`/`1`;
- `string` is a big-endian `u32` byte count followed by bytes;
- vectors (`T x[$]`) are a big-endian `u32` element count followed by elements;
- nested reflected classes expand recursively inline, with no length prefix;
- enums are encoded by their base width through a shim codec; the SV base width must match the
  C++ underlying type.

SV packing uses `{>>{...}}` (declaration order), never `{<<{...}}`.

### Reflected message class

`` `shuttle_reflect_begin(T) `` / `` `shuttle_field(f, k) `` / `` `shuttle_base(Base) `` /
`` `shuttle_reflect_end `` generate the message-class convention expected by
`shuttle_publisher #(T)` and the nested-codec surface:

```systemverilog
class Txn;
  logic [31:0] addr;
  string       tag;
  `shuttle_reflect_begin(Txn)
    `shuttle_field(addr, shuttle_u32)
    `shuttle_field(tag, shuttle_string)
  `shuttle_reflect_end
endclass

class Derived extends Base;
  `shuttle_reflect_begin(Derived)
    `shuttle_base(Base)
    `shuttle_field(data, shuttle_u32)
  `shuttle_reflect_end
endclass
```

The macros generate:

- `localparam string type_tag = "T"` (the stringified class name; must equal the C++ struct name
  for cross-language delivery);
- `function void pack(output byte q[$])`;
- `static function T unpack(const ref byte b[])` (whole frame, for sinks);
- `static function void pack_obj(ref byte q[$], T o)`;
- `static function void unpack_into(const ref byte b[], ref int pos, ref T o)`;
- the internal `_codec_` dual-mode field function.

`shuttle_field(field, codec)` names a codec class exposing the uniform surface
`pack_obj(ref byte q[$], input <type> v)` and
`unpack_into(const ref byte b[], ref int pos, output <type> v)`. Built-in scalar codecs:

| Codec | SV type |
|---|---|
| `shuttle_u8` / `shuttle_u16` / `shuttle_u32` / `shuttle_u64` | unsigned `byte` / `shortint` / `int` / `longint` |
| `shuttle_i8` / `shuttle_i16` / `shuttle_i32` / `shuttle_i64` | signed same widths |
| `shuttle_f32` / `shuttle_f64` | `shortreal` / `real` |
| `shuttle_bool` | `bit` |
| `shuttle_string` | `string` |
| `shuttle_vec_u8` … `shuttle_vec_u64`, `shuttle_vec_i8` … `shuttle_vec_i64`, `shuttle_vec_f32`, `shuttle_vec_f64`, `shuttle_vec_bool`, `shuttle_vec_string` | typed queue of the matching element |

- **Vectors** take a typed queue (`int unsigned samples[$]` with `shuttle_vec_u32`); the field
  declaration must match the element type exactly. For a custom class vector, write a shim codec
  named `shuttle_vec_Inner` with `pack_obj(ref byte q[$], input Inner v[$])` and
  `unpack_into(const ref byte b[], ref int pos, output Inner v[$])`, writing a `u32` count and
  then each element through `Inner::pack_obj` / `Inner::unpack_into`.
- **Enums** need a one-line per-enum shim codec: `pack_obj(ref byte q[$], input int unsigned v)`
  using `shuttle_u32::pack_obj`, and `unpack_into(const ref byte b[], ref int pos, output my_e v)`
  using `shuttle_u32::unpack_into` then `v = my_e'(t)` (SV macros cannot emit the required cast).
- **`shuttle_base(Base)`** encodes/decodes the direct base subobject as a unit through the base's
  generated `pack_obj` / `unpack_into`; chains compose. The base must itself use the reflection
  macros.
- **Limits and failure.** SV's per-field macro has no arity cap, but the C++ `SHUTTLE_REFLECT`
  counterpart supports at most 64 fields and requires declaration order to match. Decoding
  malformed data is not safe to assume: a string length beyond the array triggers
  `$fatal(1, "shuttle_codec: string length out of bounds")`; other out-of-bounds accesses are not
  guarded (the codec is a wire contract, not a validating parser). `unpack_into` allocates a new
  object when the target handle is `null`.
- **VCS 2018.09 notes** (reflected in the codec design): `ref` formals require the exact type;
  `input`/`output` formals copy and accept assignment-compatible actuals; an untyped formal is not
  generic and silently becomes a 1-bit `logic`; functions cannot return unpacked arrays, so vector
  codecs fill an output queue; multi-line macro bodies need a backslash on every line except the
  last; class methods cannot be overloaded, which is why ref callbacks use distinct
  `invoke_ref` / `invoke_ref_nb` / `cleanup_ref` names.

### Payload helper

`shuttle_frame_bytes_(output byte b[])` is the only payload-pull helper: it queries the current
dispatch context's payload length, allocates `b = new [n]`, and fills it. It is usable only inside
a `shuttle_sink::invoke` / `shuttle_sink_nb::invoke_nb` body (the single-active-process invariant),
not from an arbitrary SV process. Typed message classes use their own `unpack(payload)` instead.

## Choosing a primitive

| Need | Use |
|---|---|
| Fire and forget, immediate, no ordering requirement | `shuttle_publisher::publish_serial` (one FIFO per topic) |
| Fan-out with independent callback timing | `publish_ordered` (one background task per subscriber) |
| Independent callbacks, no ordering requirement | `publish_unordered` (one independent task per target, no chain) |
| Callback runs inline before `publish_now` returns | `publish_now` with nonblocking registrations (`shuttle_subscribe_nb`) |
| Decouple producer and consumer / poll or block for the next frame | `shuttle_mailbox` (or `shuttle_ref_mailbox #(T)` for object handles) |
| Request followed by one or more replies | `shuttle_requester` + `shuttle_serve` (correlation by `corr_id`) |
| Start a frame later, or on an edge / publication / task | `shuttle_trigger` (`after_delay`, `after_pub`, `after_edge`, or an SV-side subclass / watch wrapper) |
| Manual release in addition to a condition | C++ `Gate`; in SV race a manual `shuttle_trigger::new()` with `after_any`-style conditions in a custom trigger |
| Send a class handle with queues/interfaces | `shuttle_ref_publisher` + `shuttle_ref_subscription` / `shuttle_ref_mailbox` |
| Declare a message type and encode it | Reflection macros + `shuttle_publisher #(T)` / `sv/shuttle/codec.svh` |

## Failures and diagnostics

- **No exceptions.** Construction and registration failures are `null` handles or `valid() == false`
  with `last_error()` where the class provides it; otherwise the reason is in
  `shuttle_c_last_error_()`. A wait reports timeout/cancel through `ok == 0` or logs through the
  trace; `wait_done` returns no status and logs `error` for timeout/failure, `trace` for
  cancellation.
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

## Related

- [C++ API](cpp.md) — the C++ counterpart of every class here.
- [Concepts](../concepts.md) — the shared ordering, snapshot, terminal-state and revocation rules.
- [Recipes](../recipes.md) — task-oriented SV and mixed-language examples.
- [Backends](../backends.md) — the DPI entry table, error channel and `SvScopeGuard` behaviour.
