# Triggers {#triggers}

A `Trigger` / `shuttle_trigger` delays the start of a background publication until a condition
holds; a C++ `Gate` lets either a condition or a manual `fire()` release the same frame. Both act
only on when the already-snapshotted delivery starts. The C++ and SystemVerilog surfaces express
the same idea differently: C++ has free functions over a value handle, while SystemVerilog uses one
class with built-in simulation-time and edge kinds plus custom SV triggers and RTL signal trigger
factories.

## At a glance

| Concept | C++ | SystemVerilog |
|---|---|---|
| Delayed-start handle | `Trigger` | `shuttle_trigger` |
| Immediate trigger | `Trigger{}` or no trigger argument | `shuttle_trigger::none()` or no trigger |
| Simulation-time trigger | `after(weave::duration)` | `after_delay(longint fs)` |
| Edge trigger | `after(weave::Event&)`, `after(weave::Pulse&)`, `after(weave::sv::Edge&)` | `after_edge(weave_edge e)` |
| Custom SV trigger | — | `new()` with `fire()`, or subclass overriding `wait_ready()` |
| Combine / gate | `after_all`, `after_any`, `Gate` | subclass or trigger reuse; no separate `Gate` class |
| RTL signal trigger factory | — | `shuttle_edge_watch_class` and posedge/negedge macros |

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
the captured handle). A composite `after_all` / `after_any` is a recipe: every wait creates a
fresh race, so a later wait does not inherit an earlier winner. In SystemVerilog, one
`shuttle_trigger` object can be shared by several frames and `fire()` releases all of them;
`clear()` re-arms a fired custom trigger for later frames.

Revoking frames published with a trigger settles the frames, not the condition: a delay keeps
sleeping and an edge keeps waiting until the condition retires by itself or `fire()` wins the race.

## C++ triggers

**Header:** `<shuttle/trigger.hpp>`

```cpp
class Trigger {
 public:
  Trigger() = default;               // empty = immediate
  [[nodiscard]] bool immediate() const;
};

Trigger after(weave::Event& ev);
Trigger after(weave::Pulse& p);
Trigger after(weave::sv::Edge& e);
Trigger after(weave::duration d);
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

`after(weave::sv::Edge&)` is the cross-language edge trigger: the edge name is resolved by weave, so
C++ and SystemVerilog share one edge object, and either side can fire it to release the other side's
waiting frames. Same edge semantics as `after(weave::Pulse&)`.

`after(weave::duration)` waits a simulation duration using weave time; the underlying wait is
`weave::sleep`. The wait begins when the frame's delivery process starts, not at the publish call.

### Combining triggers

`after_all(trigs)` releases when every sub-trigger succeeds. An empty set is satisfied immediately;
a single trigger is returned unchanged. With two or more sub-triggers, each wait starts one
racer task per sub-trigger concurrently. The first leg failure or cancellation cancels the
remaining racers and fails the wait with that exception.

`after_any(trigs)` releases when the first sub-trigger succeeds; a failed or cancelled leg does not
release the wait. The first failure is retained while another leg can still succeed. When every leg
has failed, the wait releases as a failure and rethrows the first exception. An empty set returns an
immediate trigger; a single trigger is returned unchanged. With two or more sub-triggers, each wait
starts one racer task per sub-trigger and cancels the losing waits when the first succeeds.
Reusing the trigger runs the race again.

With two or more operands, the composite creates its racer tasks when the wait is entered, not at
construction. The wait therefore requires a task context (the broker's dispatch task supplies it),
and construction is legal outside one.

### Gate {#cpp-gate}

**Header:** `<shuttle/gate.hpp>`

A `Gate` combines a condition trigger with a manual release: a frame published with `gate.trigger()` starts
when the condition holds **or** when `fire()` is called.

```cpp
class Gate {
 public:
  Gate() = default;
  explicit Gate(Trigger cond);

  [[nodiscard]] Trigger trigger() const;
  bool fire();
  bool clear();
  [[nodiscard]] bool fired() const;
  [[nodiscard]] bool immediate() const;
};
```

`Gate()` or `Gate(Trigger{})` is an immediate gate: `trigger()` is immediate, `fire()` returns
`false`, `fired()` is `false`, `immediate()` is `true`. Nothing is latched.

`Gate(cond)` with a non-immediate condition combines `cond` with an internal `weave::Event` latch
through `after_any`. Construction only builds that recipe; the race is created when a frame's
delivery task waits, so no task context is needed to construct a gate. `trigger()` returns the
recipe trigger. `fire()` sets the latch, wakes every frame published with this gate, returns `true`
the first time and `false` afterwards (idempotent). The release state is sticky: frames published
after `fire()` start immediately, and `fired()` stays `true`.

One `fire()` releases every frame waiting on that gate and every later frame published with it. A
gate never stores broker state; it is only the latch and the condition racing together. A condition
that fails does not release the gate or fail the frame; the latch can still fire. Copying a gate
shares its latch and release state, so either copy can `fire()` and both observe `fired()`.
`clear()` re-arms the gate: `clear()` clears the latch and the fired flag, returns `true` once and
`false` afterwards (idempotent; an immediate gate has nothing to clear). Frames already released by
the earlier `fire()` are unaffected; frames published afterwards wait for the condition or a new
`fire()` again. Because copies share the latch, clearing through any copy clears every copy. Do not
clear immediately after `fire()` while a frame published with the gate has not yet reached its
wait: the release is a latched state, not a pulse, so clearing it discards that release.
`immediate()` reports the construction shape, not whether the condition is currently satisfied: a
gate built over a future delay reports `false` even after it has fired. `Gate` never blocks; the
release trigger's wait happens in the frame's delivery process like any other trigger.

## SystemVerilog triggers

**Package:** `shuttle_pkg`

```systemverilog
localparam int SHUTTLE_TRIG_NONE  = 0;  // immediate
localparam int SHUTTLE_TRIG_DELAY = 1;  // after_delay
localparam int SHUTTLE_TRIG_EDGE  = 2;  // after_edge
localparam int SHUTTLE_TRIG_SV    = 3;  // custom SV trigger
```

```systemverilog
class shuttle_trigger;
  static function shuttle_trigger none();
  static function shuttle_trigger after_delay(longint fs);
  static function shuttle_trigger after_edge(weave_edge e);

  virtual task wait_ready();     // override point for a custom SV trigger
  function void fire();
  function bit fired();
  function bit clear();
  function void drop();
endclass
```

### Built-in triggers

`none()` returns an immediate trigger whose frame starts at once; publishing without a trigger has
the same effect. `after_delay(fs)` starts the frame after `fs` femtoseconds of simulation time.

`after_edge(e)` starts when the named `weave_edge` fires. Only the edge name crosses the boundary;
C++ resolves it in weave's edge table. This is edge semantics, not a latch: a fire before the wait
is established is lost until the next fire. An `after_edge` trigger waits for one fire; use an
RTL signal trigger factory's `after(n)` for a counted condition. A null or invalid edge logs an
error.

### Custom SV triggers

A `new()` with no arguments creates a trigger whose readiness is decided in SystemVerilog rather
than by a built-in C++/weave kind. The base implementation releases manually through `fire()`; a
subclass may override `wait_ready()` to perform the wait the design needs. `wait_ready()` is the
whole extension point: write plain waits such as `repeat (3) @(posedge vif.clk);` or
`@(vif.valid);`. It runs on demand inside this frame's delivery process; no background checker or
per-edge DPI is armed. The manual release and the overriding wait run side by side: whichever
finishes first drops the other.

`fire()` sets a sticky release flag and wakes every current and future frame waiting on this
object. It is idempotent and delivers the frame normally; it is not `revoke()`, which settles the
frame without delivery. Calling it on a built-in trigger logs an error and does nothing. `fired()`
reports whether `fire()` has latched; a late wait returns immediately once true. Because the manual
release runs side by side with an overriding wait, `fire()` abandons that wait promptly, even a
native `@`. `clear()` clears that sticky flag and re-arms the trigger: it returns `1` once and `0`
afterwards (idempotent), and returns `0` for built-in triggers (which have no release latch).
Frames already released by the earlier `fire()` are unaffected; frames published afterwards wait for
`wait_ready()` or a new `fire()` again. Do not clear immediately after `fire()` while a frame
published with the trigger has not yet reached its wait: the release is a latched state, not a
pulse, so clearing it discards that release.

`drop()` removes the object's registration. A frame created afterwards reports a trigger failure; a
wait already in flight is unaffected. Dropping is optional and bounds the registry in long runs.

Built-in triggers (`after_delay`, `after_edge`) are evaluated by C++/weave. `new()` and
its subclasses are custom SV triggers, and `fire()` is valid only for them. The RTL signal trigger
factory macros also create custom SV triggers.

### RTL signal trigger factories

`@(posedge vif.clk)` is procedural code and `always` only exists in module/interface scope, so the
package provides three macros that generate an RTL signal trigger factory: a class holding a virtual
interface handle whose `after(n)` returns a trigger for that signal. The factory itself is not a
trigger; the value passed to a publish call is the `shuttle_trigger` returned by `after(n)`.

```systemverilog
`shuttle_edge_watch_class(uart_clk_watch, uart_if, clk)       // any change (both edges)
`shuttle_posedge_watch_class(uart_pos_watch, uart_if, clk)    // posedge
`shuttle_negedge_watch_class(uart_neg_watch, uart_if, clk)    // negedge

// Generated factory:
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
emitted first because the factory's `after()` names it. `after(n)` returns a new `shuttle_trigger`
subclass whose `wait_ready()` performs `repeat(n) @(...)`; `n < 1` is clamped to 1. The count is an
argument, not a class: one factory serves every count, and each trigger is its own condition with
its own `fire()` and sticky flag. Hoist the result (`shuttle_trigger t = w.after(3);`) when
publishing repeatedly; each call allocates a trigger.

Polarity is the macro name, never a runtime parameter. Gating (`@(posedge vif.clk iff vif.ready)`)
and multi-signal conditions are a custom `shuttle_trigger` subclass overriding `wait_ready()`.

Generated triggers wait with a native `@` inside `wait_ready()`, which is out-of-weave blocking:
weave cannot see or cancel that suspension, so it lasts until the edge or `fire()` releases it. The
built-in C++ edge path (`after(weave::sv::Edge&)` / `shuttle_trigger::after_edge(weave_edge)`) waits
through `Edge::wait()` inside the frame's delivery task instead; that wait is an in-weave blocking
point and has a cancellation leg in the task context the delivery task provides. An SV-side
condition that calls `weave_edge::wait_edge()` has no cancellation leg; use the bounded
`wait_edge_for()` when the wait needs a way out.

VCS 2018.09 treats `edge` as a reserved word (Verilog-AMS); choose user signal names accordingly.
Class methods cannot be overloaded in this simulator vintage, hence the separate `after_edge` /
factory `after(n)` names.

## Example

::: code-group

```cpp [C++]
weave::Event ready;
weave::Pulse tick;
auto t1 = shuttle::after(ready);
auto t2 = shuttle::after(tick);
auto t3 = shuttle::after(10_us);
auto all = shuttle::after_all({t1, t2});
auto any = shuttle::after_any({t1, t3});   // racer tasks start when a frame waits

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
shuttle_publisher #(Txn) pub = new("uart0.tx");
shuttle_trigger d  = shuttle_trigger::after_delay(weave_us(2));
shuttle_trigger e  = shuttle_trigger::after_edge(weave_edge("clk"));
shuttle_trigger s  = new();              // custom SV trigger
shuttle_trigger w  = pos_w.after(3);     // three posedges of vif.clk

pub.publish_serial(tx, d);
pub.publish_ordered(tx, s);
pub.publish_unordered(tx, w);
s.fire();                                 // release now; sticky and idempotent
s.clear();                                // re-arm: later frames wait again
```

:::

## Failures

| Operation | Condition | Outcome |
|---|---|---|
| Waiting on a trigger | owning delivery task cancelled while parked | `weave::CancelledError` |
| `after_all(...)` | a sub-trigger fails or is cancelled | remaining racers are cancelled; that exception propagates from the wait |
| `after_any(...)` | a sub-trigger fails or is cancelled, another leg can still succeed | exception is retained; the wait stays pending |
| `after_any(...)` | every sub-trigger fails | the wait releases as a failure and rethrows the first exception |
| `after(Pulse)` / `after_edge` | fired before waiting starts | fire is lost; wait stays pending until the next fire |
| `after_edge` | null or invalid edge | logs an error; the frame does not wait on an edge |
| `Gate::fire()` | gate immediate, or already fired | returns `false`; no state change |
| `Gate::clear()` | gate immediate, or not fired | returns `false`; no state change |
| `Gate(Trigger)` | condition later fails | it does not release the gate; the latch can still fire or the frame can be revoked |
| `fire()` on a built-in SV trigger | — | logs an error and leaves the trigger unchanged |
| `clear()` on a custom SV trigger | already cleared | returns `0`; no state change |
| `clear()` on a built-in SV trigger | — | returns `0`; no state change |
| A frame using a dropped SV trigger object | — | reports a trigger failure |
| `fire()` / `wait_ready()` on a custom SV trigger | — | normal delivery, never a revocation |
