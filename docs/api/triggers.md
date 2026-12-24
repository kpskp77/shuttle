# Delayed Triggers and Gate

A `Trigger` / `shuttle_trigger` delays the start of a background publication until a condition
holds; a C++ `Gate` lets either a condition or a manual `fire()` release the same frame. Both act
only on when the already-snapshotted delivery starts. The C++ and SystemVerilog surfaces express
the same idea differently: C++ has free functions over a value handle, while SystemVerilog uses one
class with built-in simulation-time, publication and edge kinds plus overridable SV-side conditions
and interface-edge watch wrappers.

## At a glance

| Concept | C++ | SystemVerilog |
|---|---|---|
| Delayed-start handle | `Trigger` | `shuttle_trigger` |
| Immediate trigger | `Trigger{}` or no trigger argument | `shuttle_trigger::none()` or no trigger |
| Simulation-time trigger | `after(weave::duration)` | `after_delay(longint fs)` |
| Publication-completion trigger | `after(const weave::Task&)` | `after_pub(shuttle_publication h)` |
| Edge trigger | `after(weave::Event&)`, `after(weave::Pulse&)`, `after(weave::sv::Edge&)` | `after_edge(weave_edge e)` |
| SV-side condition | — | `new()` with `fire()`, or subclass overriding `wait_ready()` |
| Combine / gate | `after_all`, `after_any`, `Gate` | subclass or trigger reuse; no separate `Gate` class |
| Interface edge watches | — | `shuttle_edge_watch_class` and posedge/negedge macros |

## Shared scheduling rules

A trigger delays only the start of a background publication (`publish_serial` / `publish_ordered` /
`publish_unordered`). The snapshot — message copy and target set — is taken at the publish call; the
trigger only decides when the background callback process starts. Publishing with a trigger locks
the message and subscriber set immediately; the trigger never changes the target set or payload.

A pending `serial` or `ordered` trigger does not hold a chain: the frame joins the chain at
condition time. While pending, the frame is not on the serial chain and does not block later frames
of the same topic. Ordering of chain frames is join order, not publish time. `unordered` joins no
chain, so its trigger gates only its own target units.

One trigger may be shared by several frames; each dispatch task awaits the same condition
independently. In C++, a `Trigger` is a value handle over `std::function<void()>`: copying one
copies the handle and shares its captured condition state (`after(Event&)` / `after(Pulse&)` share
the captured handle; `after_any`'s race state is shared and the winner remains satisfied for later
calls). In SystemVerilog, one `shuttle_trigger` object can be shared by several frames and `fire()`
releases all of them.

Revoking frames published with a trigger settles the frames, not the condition: a delay keeps
sleeping and an edge keeps waiting until the condition retires by itself or `fire()` wins the race.

## C++ triggers

**Header:** `<shuttle/trigger.hpp>`

```cpp
class Trigger {
 public:
  Trigger() = default;               // empty = immediate
  void wait() const;                 // internal: called by the broker's dispatch path
  [[nodiscard]] bool immediate() const;
};

Trigger after(weave::Event& ev);
Trigger after(weave::Pulse& p);
Trigger after(weave::sv::Edge& e);
Trigger after(weave::duration d);
Trigger after(const weave::Task& t);
Trigger after_all(std::vector<Trigger> trigs);
Trigger after_all(std::initializer_list<Trigger> trigs);
Trigger after_any(std::vector<Trigger> trigs);
Trigger after_any(std::initializer_list<Trigger> trigs);
```

The default trigger is empty: `publish_serial(msg)`, `publish_ordered(msg)` and
`publish_unordered(msg)` with no trigger, or with `Trigger{}`, start immediately.

### Condition forms

`after(weave::Event&)` is a sticky wait: a condition already set releases immediately, and a later
set releases every frame waiting on it. The event is handled through a shared handle; the trigger
keeps it alive.

`after(weave::Pulse&)` has edge semantics: only frames already waiting at the instant `fire()` lands
are released. A fire before the dispatch wait starts is lost, and the frame waits for the next fire.

`after(weave::sv::Edge&)` waits on a weave edge through `Edge::wait()`, so cancellation and the wait
graph stay visible to weave. It is the safe cross-language edge trigger; the edge name is resolved
by weave, so both languages share one edge object.

`after(weave::duration)` waits a simulation duration using weave time; the underlying wait is a
leaf wait (`weave::sleep`) and can be cancelled when the frame is revoked. The wait begins when the
frame's delivery process starts, not at the publish call.

`after(const weave::Task&)` waits for the task to reach any terminal state (`done`, failed or
cancelled); the task's exception is swallowed. It conveys only "the task is over".

### Combining triggers

`after_all(trigs)` waits for all sub-triggers in order. An empty set is satisfied immediately on its
first wait. The first non-cancellation failure propagates out of `Trigger::wait()`.

`after_any(trigs)` returns a trigger satisfied when the first sub-trigger settles. An empty set
returns an immediate trigger; a single trigger is returned unchanged. With two or more sub-triggers
it spawns one weave task per sub-trigger **at construction** and cancels the losing waits when the
first settles; a racing task's cancellation or failure counts as settling. It schedules those tasks
at construction, so call it from a task context and never from a nonblocking callback. The winner
is sticky once released.

### Waiting and handle semantics

`Trigger::wait()` invokes the stored condition. It is part of the public class because the broker's
dispatch path uses it; user code should normally pass triggers to `publish_*` instead of calling
`wait()` itself. Calls from a task with no `fn_` return immediately. The wait kind follows the
condition: `after(Event/Pulse/Edge/duration)` is a leaf wait; `after_all` and racing `after_any` are
synchronization composite waits; `after(const Task&)` awaits a task's terminal state and is a
task-lifecycle composite wait, fatal without a task context.

## C++ Gate

**Header:** `<shuttle/gate.hpp>`

A `Gate` combines a trigger with a manual release: a frame published with `gate.trigger()` starts
when the condition holds **or** when `fire()` is called.

```cpp
class Gate {
 public:
  Gate() = default;
  explicit Gate(Trigger cond);

  [[nodiscard]] Trigger trigger() const;
  bool fire();
  [[nodiscard]] bool fired() const;
  [[nodiscard]] bool immediate() const;
};
```

`Gate()` or `Gate(Trigger{})` is an immediate gate: `trigger()` is immediate, `fire()` returns
`false`, `fired()` is `false`, `immediate()` is `true`. Nothing is latched.

`Gate(cond)` with a non-immediate condition races `cond` against an internal `weave::Event` latch
using `after_any` at construction, so the same task-context requirement applies. `trigger()` returns
the racing trigger. `fire()` sets the latch, wakes every frame published with this gate, returns
`true` the first time and `false` afterwards (idempotent). The release state is sticky: frames
published after `fire()` start immediately, and `fired()` stays `true`.

One `fire()` releases every frame waiting on that gate and every later frame published with it. A
gate never stores broker state; it is only the latch and the condition racing together. Copying a
gate shares its latch and release state, so either copy can `fire()` and both observe `fired()`.
`immediate()` reports the construction shape, not whether the condition is currently satisfied: a
gate built over a future delay reports `false` even after it has fired. `Gate` never blocks; the
release trigger's wait happens in the frame's delivery process like any other trigger.

## SystemVerilog triggers

**Package:** `shuttle_pkg`

```systemverilog
localparam int SHUTTLE_TRIG_NONE  = 0;  // immediate
localparam int SHUTTLE_TRIG_DELAY = 1;  // trig_arg = delay in femtoseconds
localparam int SHUTTLE_TRIG_PUB   = 2;  // trig_arg = pub_id of another publication
localparam int SHUTTLE_TRIG_EDGE  = 3;  // trig_name = weave_edge name; trig_arg = fires to wait
localparam int SHUTTLE_TRIG_SV    = 4;  // trig_arg = SV-side trigger registry id
```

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
valid and its `id()` is captured at construction.

`after_edge(e)` starts when the named `weave_edge` fires. Only the edge name crosses the boundary;
C++ resolves it in weave's edge table. This is edge semantics, not a latch: a fire before the wait
is established is lost until the next fire. C++ clamps `arg_ = 0` to 1 for a single fire; use a
watch wrapper's `after(n)` for a counted condition. A null or invalid edge logs an error.

### SV-side conditions

A `new()` with no arguments constructs an SV-side condition (`kind_ = SHUTTLE_TRIG_SV`). The base
implementation releases manually through `fire()`; a subclass may override `wait_ready()` to
perform the wait the design needs. `wait_ready()` is the whole extension point: write plain waits
such as `repeat (3) @(posedge vif.clk);` or `@(vif.valid);`. It runs on demand inside this frame's
delivery process; no background checker or per-edge DPI is armed. `wait_release()` races
`wait_ready()` against the manual release and drops the loser; it is public only for the DPI export
and must not be called from user code.

`fire()` sets the sticky `fired_` flag and wakes every current and future frame waiting on this
object. It is idempotent and delivers the frame normally; it is not `revoke()`, which settles the
frame without delivery. Calling it on a built-in trigger logs an error and does nothing. `fired()`
reports whether `fire()` has latched; a late wait returns immediately once true. Because
`wait_release()` runs the override and the manual-release wait side by side, `fire()` abandons an
overriding wait promptly, even a native `@`.

`publish_id()` allocates and returns the SV-object registry id on first publish. Only that id
crosses the DPI boundary; the object and all its state remain in SV. `drop()` removes the object's
registry entry. A frame created afterwards waits on a stale id and reports a trigger failure; a wait
already in flight is unaffected. Dropping is optional and bounds the registry in long runs.

Built-in triggers (`after_delay`, `after_pub`, `after_edge`) are evaluated by C++/weave. `new()` and
its subclasses are SV-side conditions, and `fire()` is valid only for them. Triggers created by the
watch macros are SV-side conditions.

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

Both generated classes live at package or compilation-unit scope, side by side; the trigger class is
emitted first because the wrapper's `after()` names it. `after(n)` returns a new `shuttle_trigger`
subclass whose `wait_ready()` performs `repeat(n) @(...)`; `n < 1` is clamped to 1. The count is an
argument, not a class: one wrapper serves every count, and each trigger is its own condition with
its own `fire()` and sticky flag. Hoist the result (`shuttle_trigger t = w.after(3);`) when
publishing repeatedly; each call allocates a trigger and a registry id.

Polarity is the macro name, never a runtime parameter. Gating (`@(posedge vif.clk iff vif.ready)`)
and multi-signal conditions are a custom `shuttle_trigger` subclass overriding `wait_ready()`.

A native `@` wait is out-of-weave blocking: a revoked frame is settled immediately and never
delivered (dispatch re-checks the target's terminal state when the wait returns), but that delivery's
SV process stays parked until the edge or `fire()` arrives. This is the same boundary as a bare
`#delay` in an SV callback. A C++ waiter using `after(weave::sv::Edge)` or an SV condition built on
`weave_edge` has a cancellable `Edge::wait()` instead.

VCS 2018.09 treats `edge` as a reserved word (Verilog-AMS); use `edge_name_` internally and choose
user signal names accordingly. Class methods cannot be overloaded in this simulator vintage, hence
the separate `after_edge` / wrapper `after(n)` names.

## Example

::: code-group

```cpp [C++]
weave::Event ready;
weave::Pulse tick;
auto t1 = shuttle::after(ready);
auto t2 = shuttle::after(tick);
auto t3 = shuttle::after(10_us);
auto all = shuttle::after_all({t1, t2});
auto any = shuttle::after_any({t1, t3});   // racing tasks: call in a task context

pub.publish_serial(msg, all);     // starts when both are satisfied
pub.publish_ordered(msg, any);    // starts when either is satisfied
pub.publish_unordered(msg, any);  // each target unit starts when either is satisfied

shuttle::Gate gate(shuttle::after(10_us));   // "after 10us, or fire()"
auto h = pub.publish_serial(msg, gate.trigger());
gate.fire();                                 // release now; returns true once
gate.fire();                                 // false (idempotent)
pub.publish_serial(msg, gate.trigger());     // starts immediately: fire is sticky
```

```systemverilog [SystemVerilog]
shuttle_publisher #(Txn, Txn, Txn::type_tag) pub = new("uart0.tx");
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

:::

## Failures

| Operation | Condition | Outcome |
|---|---|---|
| `Trigger::wait()` | owning dispatch task cancelled while parked | `weave::CancelledError` |
| `after_all(...)` | a sub-trigger fails with a non-cancellation error | that exception propagates from the wait |
| `after(Task)` | awaited task failed or was cancelled | swallowed; the trigger still becomes ready |
| `after(Pulse)` / `after_edge` | fired before waiting starts | fire is lost; wait stays pending until the next fire |
| `after_edge` | null or invalid edge | logs an error; the frame does not wait on an edge |
| `Gate::fire()` | gate immediate, or already fired | returns `false`; no state change |
| `Gate(Trigger)` | condition later fails | the frame's trigger wait fails and settles the target failed |
| `fire()` on a built-in SV trigger | — | logs an error and leaves the trigger unchanged |
| A frame using a dropped SV trigger object | — | waits on a stale id and reports a trigger failure |
| `fire()` / `wait_ready()` on an SV-side trigger | — | normal delivery, never a revocation |
