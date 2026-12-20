# Triggers

## At a glance

- `shuttle_trigger` — delayed-start trigger: built-in simulation-time, publication and edge kinds,
  or an SV-side condition with `fire()` or an overridden `wait_ready()`.
- `shuttle_edge_watch_class` / `shuttle_posedge_watch_class` / `shuttle_negedge_watch_class` —
  macros generating a watch wrapper whose `after(n)` creates an interface-edge trigger.

## Trigger kinds

```systemverilog
localparam int SHUTTLE_TRIG_NONE  = 0;  // immediate
localparam int SHUTTLE_TRIG_DELAY = 1;  // trig_arg = delay in femtoseconds
localparam int SHUTTLE_TRIG_PUB   = 2;  // trig_arg = pub_id of another publication
localparam int SHUTTLE_TRIG_EDGE  = 3;  // trig_name = weave_edge name; trig_arg = fires to wait
localparam int SHUTTLE_TRIG_SV    = 4;  // trig_arg = SV-side trigger registry id
```

## Trigger class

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

### Built-in triggers

`none()` returns an immediate trigger whose frame starts at once; publishing without a trigger has
the same effect. `after_delay(fs)` starts the frame after `fs` femtoseconds of simulation time.

`after_pub(h)` starts when publication `h` completes, whether it succeeds or fails; `h` must be
valid and its `id()` is captured at construction. `after_edge(e)` starts when the named
`weave_edge` fires. Only the edge name crosses the boundary; C++ resolves it in weave's edge table.
This is edge semantics, not a latch: a fire before the wait is established is lost until the next
fire. C++ clamps `arg_ = 0` to 1 for a single fire; use a watch wrapper's `after(n)` for a counted
condition. A null or invalid edge logs an error.

### SV-side conditions

A `new()` with no arguments constructs an SV-side condition (`kind_ = SHUTTLE_TRIG_SV`). The base
implementation releases manually through `fire()`; a subclass may override `wait_ready()` to
perform the wait the design needs. `wait_ready()` is the whole extension point: write plain waits
such as `repeat (3) @(posedge vif.clk);` or `@(vif.valid);`. It runs on demand inside this frame's
delivery process; no background checker or per-edge DPI is armed. `wait_release()` races
`wait_ready()` against the manual release and drops the loser; it is public only for the DPI
export and must not be called from user code.

`fire()` sets the sticky `fired_` flag and wakes every current and future frame waiting on this
object. It is idempotent and delivers the frame normally; it is not `revoke()`, which settles the
frame without delivery. Calling it on a built-in trigger logs an error and does nothing.
`fired()` reports whether `fire()` has latched; a late wait returns immediately once true. Because
`wait_release()` runs the override and the manual-release wait side by side, `fire()` abandons an
overriding wait promptly, even a native `@`.

`publish_id()` allocates and returns the SV-object registry id on first publish. Only that id
crosses the DPI boundary; the object and all its state remain in SV. `drop()` removes the object's
registry entry. A frame created afterwards waits on a stale id and reports a trigger failure; a
wait already in flight is unaffected. Dropping is optional and bounds the registry in long runs.

### Sharing and scheduling

A trigger only delays a frame's background start; the payload copy and subscriber set are fixed
at publish time. A pending trigger does not hold the topic's serial chain; frames join the chain
when released. One trigger may be shared by several frames, each waiting independently on the
same object or condition; `fire()` releases all of them.

Built-in triggers (`after_delay`, `after_pub`, `after_edge`) are evaluated by C++/weave.
`new()` and its subclasses are SV-side conditions, and `fire()` is valid only for them. Triggers
created by the watch macros are SV-side conditions.

## Interface-edge watch wrappers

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

Both generated classes live at package or compilation-unit scope, side by side; the trigger
class is emitted first because the wrapper's `after()` names it. `after(n)` returns a new
`shuttle_trigger` subclass whose `wait_ready()` performs `repeat(n) @(...)`; `n < 1` is clamped
to 1. The count is an argument, not a class: one wrapper serves every count, and each trigger is
its own condition with its own `fire()` and sticky flag. Hoist the result
(`shuttle_trigger t = w.after(3);`) when publishing repeatedly; each call allocates a trigger and
a registry id.

Polarity is the macro name, never a runtime parameter. Gating
(`@(posedge vif.clk iff vif.ready)`) and multi-signal conditions are a custom `shuttle_trigger`
subclass overriding `wait_ready()`.

A native `@` wait is out-of-weave blocking: a revoked frame is settled immediately and never
delivered (dispatch re-checks the target's terminal state when the wait returns), but that
delivery's SV process stays parked until the edge or `fire()` arrives. This is the same boundary
as a bare `#delay` in an SV callback. A C++ waiter using `after(weave::sv::Edge)` or an SV
condition built on `weave_edge` has a cancellable `Edge::wait()` instead.

VCS 2018.09 treats `edge` as a reserved word (Verilog-AMS); use `edge_name_` internally and
choose user signal names accordingly. Class methods cannot be overloaded in this simulator
vintage, hence the separate `after_edge` / wrapper `after(n)` names.

## Failures

| Operation | Outcome |
|---|---|
| `after_edge` with a null or invalid edge | Logs an error; the frame does not wait on an edge. |
| `fire()` on a built-in trigger | Logs an error and leaves the trigger unchanged. |
| A frame using a dropped trigger object | Waits on a stale id and reports a trigger failure. |
| `fire()` / `wait_ready()` on an SV-side trigger | Normal delivery, never a revocation. |

## Example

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
