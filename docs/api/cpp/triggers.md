# Triggers and Gate

## Triggers

**Header:** `<shuttle/trigger.hpp>`

A `Trigger` delays the start of a background publication (`publish_serial` /
`publish_ordered` / `publish_unordered`). The snapshot — message copy and target set — is still
taken at the publish call; the trigger only decides when the background callback process starts.
A pending `serial` or `ordered` trigger does not hold a chain: the frame joins at condition time.
`unordered` joins no chain, so its trigger gates only its own target units.

### At a glance

| Symbol | Suspends | Cancellable | Failures |
|---|---|---|---|
| `Trigger()` | no | — | — (immediate) |
| `Trigger::wait()` | yes, until condition (wait kind follows the condition) | yes, at the condition's in-weave blocking point | `weave::CancelledError`; condition errors propagate |
| `Trigger::immediate()` | no | — | never throws |
| `after(weave::Event&)` | no (wait happens on dispatch) | yes | — |
| `after(weave::Pulse&)` | no (wait happens on dispatch) | yes | — |
| `after(weave::sv::Edge&)` | no (wait happens on dispatch) | yes | — |
| `after(weave::duration)` | no (delay happens on dispatch) | yes | — |
| `after(const weave::Task&)` | no (await happens on dispatch) | yes | — (terminal state is swallowed) |
| `after_all(vector<Trigger>)` | no | — | condition failure propagates at wait |
| `after_any(vector<Trigger>)` | no | — | schedules racing tasks at construction; call from a task context for ≥ 2 triggers |
| `after_all({...})` / `after_any({...})` | same as vector overloads | — | — |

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

### Contracts

- **Default trigger** is empty: `publish_serial(msg)`, `publish_ordered(msg)` and
  `publish_unordered(msg)` with no trigger, or with `Trigger{}`, start immediately.
- **Snapshot first, trigger later.** Publishing with a trigger locks the message and subscriber
  set immediately. The trigger only releases the background callback process; it never changes
  the target set or payload. While pending, the frame is not on the serial chain and does not block
  later frames of the same topic. Ordering of chain frames is join order, not publish time.
- **`after(Event&)`** wait is sticky: a condition already set releases immediately; a later set
  releases every frame waiting on it. The event is handled through a shared handle; the trigger
  keeps it alive.
- **`after(Pulse&)`** is edge semantics: only frames already waiting at the instant `fire()` lands
  are released. A fire before the dispatch wait starts is lost, and the frame waits for the next
  fire.
- **`after(weave::sv::Edge&)`** waits on a weave edge through `Edge::wait()`, so cancellation and
  the wait graph stay visible to weave. It is the safe cross-language edge trigger; the edge name
  is resolved by weave, so both languages share one edge object.
- **`after(duration)`** waits a simulation duration using weave time; the underlying wait is a
  leaf wait (`weave::sleep`) and can be cancelled when the frame is revoked. The wait begins when
  the frame's delivery process starts, not at the publish call.
- **`after(const Task&)`** waits for the task to reach any terminal state (`done`, failed or
  cancelled); the task's exception is swallowed. It conveys only "the task is over".
- **`after_all(trigs)`** waits for all sub-triggers in order. An empty set is satisfied
  immediately on its first wait. The first failure (non-cancellation) propagates out of
  `Trigger::wait()`.
- **`after_any(trigs)`** returns a trigger satisfied when the first sub-trigger settles. An empty
  set returns an immediate trigger; a single trigger is returned unchanged. With two or more
  sub-triggers it spawns one weave task per sub-trigger **at construction** and cancels the losing
  waits when the first settles; a racing task's cancellation or failure counts as settling. It
  schedules those tasks at construction, so call it from a task context and never from a nonblocking
  callback. The winner is sticky once released.
- **`Trigger::wait()`** invokes the stored condition. It is part of the public class because the
  broker's dispatch path uses it; user code should normally pass triggers to `publish_*`
  rather than calling `wait()` itself. Calls from a task with no `fn_` return immediately. The
  wait kind follows the condition: `after(Event/Pulse/Edge/duration)` is a leaf wait;
  `after_all` and racing `after_any` are synchronization composite waits; `after(const Task&)`
  awaits a task's terminal state and is a task-lifecycle composite wait, fatal without a task
  context.
- A `Trigger` is a value handle over `std::function<void()>`: copying one copies the handle and
  shares its captured condition state. Several frames may use the same trigger; each dispatch
  task awaits the same condition independently (for `after(Event&)` / `after(Pulse&)` the captured
  handle is shared; for `after_any` the race state is shared and the winner remains satisfied for
  later calls).

### Failures

| Operation | Condition | Result |
|---|---|---|
| `Trigger::wait()` | owning dispatch task cancelled while parked | `weave::CancelledError` |
| `after_all(...)` | a sub-trigger fails with a non-cancellation error | that exception propagates from the wait |
| `after(Task)` | awaited task failed or was cancelled | swallowed; the trigger still becomes ready |
| `after(Pulse)` / `after_edge` | fired before waiting starts | fire is lost; wait stays pending until the next fire |

### Example

```cpp
weave::Event ready;
weave::Pulse tick;
auto t1 = shuttle::after(ready);
auto t2 = shuttle::after(tick);
auto t3 = shuttle::after(10_us);
auto all = shuttle::after_all({t1, t2});
auto any = shuttle::after_any({t1, t3});   // racing tasks: call in a task context

pub.publish_serial(msg, all);   // starts when both are satisfied
pub.publish_ordered(msg, any); // starts when either is satisfied
pub.publish_unordered(msg, any); // each target unit starts when either is satisfied
```

## Gate

**Header:** `<shuttle/gate.hpp>`

A `Gate` combines a trigger with a manual release: a frame published with `gate.trigger()` starts
when the condition holds **or** when `fire()` is called.

### At a glance

| Symbol | Suspends | Cancellable | Failures |
|---|---|---|---|
| `Gate()` | no | — | — (immediate, no latch) |
| `Gate(Trigger)` | no (schedules racing tasks for a non-immediate condition) | — | call from a task context for a non-immediate condition |
| `Gate::trigger()` | no | — | never throws |
| `Gate::fire()` | no | — | returns `false` on repeat / immediate gate |
| `Gate::fired()` | no | — | never throws |
| `Gate::immediate()` | no | — | never throws |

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

### Contracts

- **Immediate gate.** `Gate()` or `Gate(Trigger{})`: `trigger()` is immediate, `fire()` returns
  `false`, `fired()` is `false`, `immediate()` is `true`. Nothing is latched.
- **Condition gate.** `Gate(cond)` with a non-immediate condition races `cond` against an internal
  `weave::Event` latch using `after_any` at construction, so the same task-context requirement
  applies. `trigger()` returns the racing trigger. `fire()` sets the latch, wakes every frame
  published with this gate, returns `true` the first time and `false` afterwards (idempotent).
  The release state is sticky: frames published after `fire()` start immediately, and `fired()`
  stays `true`.
- **Broadcast.** One `fire()` releases every frame waiting on that gate and every later frame
  published with it. A gate never stores broker state; it is only the latch and the condition
  racing together.
- **Condition lifetime.** Revoking frames published with a gate does not stop the condition
  they raced (a delay keeps sleeping, an edge keeps waiting); the condition is retired by itself
  or by `fire()` winning the race. Revocation settles frames, not conditions.
- **Copies share state.** Copying a gate shares its latch and release state, so either copy can
  `fire()` and both observe `fired()`.
- `immediate()` reports the construction shape, not whether the condition is currently satisfied:
  a gate built over a future delay reports `false` even after it has fired.
- `Gate` never blocks; the release trigger's wait happens in the frame's delivery process like any
  other trigger.

### Failures

| Operation | Condition | Result |
|---|---|---|
| `Gate::fire()` | gate immediate, or already fired | returns `false`; no state change |
| `Gate(Trigger)` | condition later fails | the frame's trigger wait fails and settles the target failed |

### Example

```cpp
shuttle::Gate gate(shuttle::after(10_us));   // "after 10us, or fire()"
auto h = pub.publish_serial(msg, gate.trigger());
gate.fire();                                 // release now; returns true once
gate.fire();                                 // false (idempotent)
pub.publish_serial(msg, gate.trigger());     // starts immediately: fire is sticky
```
