# Concepts

## The execution model

Everything in shuttle follows from one premise: **a simulation process is a
coroutine, not a thread.** Exactly one process runs at a CPU instant; it
suspends only at explicit in-weave blocking points and is never preempted. Consequences
you rely on every day:

- A callback runs to its next blocking point without interference. There are
  no locks in the broker and none in your subscriber code.
- "Blocking" means *this process waits for simulation time*, not *this thread
  stalls*. A callback that waits freezes only itself.
- `publish_now`'s synchronous section runs on the publisher's own stack: the
  publisher cannot be re-entered and cannot reach a blocking point there.

All concurrency orchestration (tasks, time, events) is delegated to weave.
Shuttle adds no clock and no scheduler of its own — simulation time is always
`weave::now()`.

## Wait kinds and where a suspension sits

Shuttle uses weave's wait model without adding a kind of its own. Six terms are used precisely:

- **Leaf wait**: a suspending call whose suspension is one intrinsic wait, with a wake-up
  condition limited to that event, its optional timeout and cancellation; it owns no protocol or
  task-lifecycle state. Members: `Event::wait`, `Pulse::wait`, `Edge::wait`, `weave::sleep`,
  `weave::wait_until`.
- **Composite wait**: a suspending call whose wake-up condition is built from protocol state or
  another task's lifecycle rather than one intrinsic wait. It holds that higher-level state and
  may perform transitions, cancellation or completion dispatch after waking. It has two
  subclasses:
  - **Synchronization composite wait**: holds primitive-protocol state and parks through a leaf
    wait. Shuttle's publication, mailbox, requester and non-task trigger waits are of this kind.
  - **Task-lifecycle composite wait**: holds task-completion state and may cancel or wait for a
    task to land. `Task::await`, reached through `after(const Task&)`, is the only one Shuttle
    exposes; it is fatal without a task context.
- **Task context**: the calling simulation process is executing a task body, so `current_task()`
  has a value. The identity belongs to the simulation process and stays set across a nested
  export/import call made by that body; testbench processes, `sc_main`, non-task `SC_THREAD`s,
  done callbacks and the harness have no task context.
- **In-weave blocking**: the process suspends at weave's single blocking point, the backend wait
  port. Weave owns the wake-up legs and records the suspension: as a task wait node when there
  is a task context, or as an ownerless waiter when there is none. Only a task context attaches
  the cancellation leg. Only in-weave blocking is a blocking point; a callback's **blocking
  entry** class is a separate thing — it may consume simulation time and reaches a blocking point
  only when it actually waits in weave.
- **Out-of-weave blocking**: the process is blocked without reaching the backend wait port — a plain
  SV `#delay` or `@`, a blocking call inside a DPI export, a foreign or third-party blocking
  call. Weave sees no wait and cannot deliver cancellation there; cancellation can only land at
  the next in-weave blocking point.
- **Ownerless wait**: an in-weave wait initiated by a process with no task context. With no
  cancellable task handle it borrows weave's blocking channel and its optional timeout
  capability: it has the event wake-up and timeout legs, no cancellation leg, and nothing to
  cancel. Ownerless describes an instance, not a class of call: every leaf wait and every
  synchronization composite wait may run ownerless, while a task-lifecycle composite wait is
  fatal there.

A blocking subscriber entry runs in a background delivery task, so its waits are in a task
context. A nonblocking callback must never reach a blocking point inside `publish_now`'s
synchronous section.

## Core concepts

### Topic, pattern, type tag

A **topic** is a dotted name (`uart0.tx`). Publishers use concrete names only.
A subscription may use a **pattern** with NATS-style wildcards. Both wildcards
occupy a whole segment: `*` matches exactly one segment and may appear in any
segment, more than once; `>` must be the last segment and matches one or more
trailing segments (`uart0.*`, `uart.*.rx`, `uart.>`). A wildcard in a
publish/declare name throws `TopicPatternError`.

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
the broker performs no runtime check. If a nonblocking callback reaches a
blocking point inside `publish_now`, it suspends the publisher itself.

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

Each target subscriber has exactly one of **six outcomes**, identical in both
languages. Five are terminal; `deferred` is a transient routing outcome that
later resolves into one of them:

| State | Meaning |
|---|---|
| `delivered` | callback ran to completion |
| `failed` | callback threw / frame could not be materialized / delivery cancelled / trigger failed |
| `retired` | unsubscribed after the snapshot, before the callback |
| `revoked` | the revocation was accepted while this target was still in flight: it never started, or it was active and unfinished |
| `skipped` | publisher's policy chose not to deliver (`NowPolicy::skip` only) |
| `deferred` | not terminal: handed to the background serial chain by `publish_now` (`NowPolicy::defer`), and later resolves to `delivered`, `failed`, `retired` or `revoked` |

The `Publication` handle exposes all of them as counters with three invariants:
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
| parked at an in-weave blocking point | interrupted there: `CancelledError` (C++), `SHUTTLE_WAIT_CANCELLED` (SV) | `revoked` |
| in out-of-weave blocking (a plain SV `#delay`, a foreign or third-party blocking call), or past its last in-weave blocking point | runs to the end of that region; a later in-weave blocking point still throws | `revoked` |
| already finished | untouched | `delivered` |

**Revocation outranks completion.** The two middle rows are one rule: a target that was inside its
callback when the revocation was accepted is counted `revoked` whatever that callback then does —
return normally, swallow the `CancelledError`, or read the cleanup hook's effects as "we are being
torn down" and exit early. That early exit is the cooperative shape the hook exists to support, so it
is a revoked delivery, not a completed one. `delivered` therefore means "finished *before* the
revocation was accepted", and no API in either language lets a callback claim the opposite.

Revocation is **best effort, not a rollback**. By the time it takes effect, the callback may already have
popped a queue slot, written a scoreboard entry or driven an SV signal. `revoked` says the frame was
withdrawn; it does not say its side effects were undone, so a retry after a revocation still has to
be idempotent in your design.

What revocation cannot reach:

- **A shielded span.** `weave::shield(inner)` returns a proxy: cancelling the callback's wait on the
  proxy interrupts the callback there while `inner` keeps running — weave's supported way to keep a
  span atomic. The span finishes underneath.
- **Out-of-weave blocking.** A blocking call inside a DPI export, an SV `#delay` or `@`, a
  third-party or HLS blocking call: the cancel stays armed and lands at the callback's next
  in-weave blocking point.
- **Work the callback awaits.** `Task::await` never propagates a cancellation to the task being
  awaited, so the child keeps running; cascade deliberately with a `TaskGroup` or a cancelled
  `gather` inside the callback's own frame.
- **A callback that refuses.** Catching `CancelledError` and returning is legal, and so is stopping
  early after reading the hook's effects. The callback runs on; the target is still `revoked`.

The cleanup hook is the cooperative half of this. It belongs to the registration
(`subscribe_with_cleanup<T>(topic, cb, on_cleanup)`, `shuttle_subscribe_with_cleanup`), so it is
statically known and one-shot, and only a blocking entry can carry one — a nonblocking callback never
reaches a blocking point for cancellation to land at. The revoking process runs it synchronously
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
no broker state — just a `weave::Event` raced with the condition — and, like `after_any`, it
schedules its racing tasks at construction: call it from a task context, never from a nonblocking
callback. The condition keeps running after its frames are revoked:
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
| outcome | one target's disposition: delivered / failed / retired / revoked / skipped, or the transient deferred |
| publication | the handle for one frame's completion and counters |
| retained | per-topic latch of the latest frame, replayed at subscribe time |
| mailbox | a nonblocking subscriber with its own bounded/unbounded queue |
| corr_id | correlation id in the frame header; request/response demultiplexing key |
| backend | `svdpi` (cross-language, under a simulator) or `systemc` (pure C++) |
| blocking point | an in-weave block (leaf wait or composite wait that goes through the backend wait port) |
| leaf wait | one intrinsic wait whose wake-up is limited to that event, its optional timeout and cancellation: Event, Pulse, Edge, sleep or wait_until |
| synchronization composite wait | protocol state plus a leaf wait; legal ownerless, no cancellation leg |
| task-lifecycle composite wait | task-completion state, parks through a blocking point, e.g. `Task::await`; fatal without a task context |
| task context | a process running a weave task body, so `current_task()` has a value; only a task context receives cancellation |
| out-of-weave blocking | time spent outside the backend wait (`#delay`, `@`, blocking foreign calls); not a blocking point |
| ownerless wait | a leaf or synchronization composite wait entered with no task context: no cancellation leg, nothing to cancel |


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
