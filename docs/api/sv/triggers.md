# Triggers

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

## Trigger example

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
