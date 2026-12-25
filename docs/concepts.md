# Concepts

## The execution model

Everything in shuttle follows from one premise: **a simulation process is a
coroutine, not a thread.** Exactly one process runs at a CPU instant, and it keeps
the CPU until it yields. Shuttle's execution model is scoped to the processes
weave manages: a weave task suspends at explicit in-weave blocking points, and
those are the only suspensions the framework can observe or interrupt. Arbitrary
SV code may also yield through out-of-weave blocking (a plain `#delay`, `@`, a
blocking foreign call): simulation time passes, but weave does not see a
blocking point there and cannot interrupt the task. Consequences you rely on every
day:

- Another process cannot run until the callback yields, and only an in-weave
  blocking point can be interrupted. There are no locks in the broker and none in
  your subscriber code.
- "Blocking" means *this process waits for simulation time*, not *this thread
  stalls*. A callback that waits freezes only itself.
- `publish_now`'s synchronous section runs on the publisher's own stack: the
  publisher cannot be re-entered and cannot reach a blocking point there.

All concurrency orchestration (tasks, time, events) is delegated to weave.
Shuttle has no time source and no scheduler of its own — simulation time is
always `weave::now()`.

### Waiting and suspension

Shuttle adds no wait kind and no scheduling rule of its own. A wait can be interrupted by time,
cancellation or revocation only at an in-weave blocking point; out-of-weave blocking yields
simulation time without being one. The classification and the terms around it — leaf waits,
composite waits, task context, ownerless waits — come from
[weave's wait model](https://kpskp77.github.io/weave/concepts#wait-kinds-and-where-a-suspension-sits).
Shuttle does not restate them.

What Shuttle uses:

- Publication, batch/quiesce, mailbox, call and non-task trigger waits are synchronization waits.
  They work outside a task context, but then they are ownerless and cannot be cancelled. In a task
  context cancellation reaches them as `CancelledError`. An SV callback task is interrupted at its
  next in-weave blocking point; the DPI wait bridge carries that cancellation internally as
  `SHUTTLE_WAIT_CANCELLED` and re-arms it on the callback's task.
- `after(const Task&)` is the only task-lifecycle wait Shuttle exposes. `Trigger::wait` over it
  requires a task context and is fatal without one.
- A blocking subscriber entry runs in the background delivery task and therefore has a task
  context. A nonblocking callback never waits, and must not reach a blocking point inside
  `publish_now`'s synchronous section.
- A wait that can only be completed by its own caller is fatal at the wait site, before the first
  blocking point. Examples: waiting on a publication queued behind the caller's own chain,
  `wait_all` / `quiesce_all` inside a delivery callback, or `wait_topic` / `quiesce_topic` covering
  the frame being delivered. Waiting on an unrelated topic from a callback is legal.

Once a wait reaches a blocking point, another process may run and inspect everything the caller
has written. Leave shared state consistent before that blocking point.

The API reference lists each member's wait behavior.

## Core concepts

### Topic and type tag

A **topic** is a dotted name (`uart0.tx`). A publication uses a concrete name; a
subscription may use a pattern with NATS-style wildcards (`*` for one segment,
`>` for a trailing tail, `uart0.*`, `uart0.*.rx`, `uart0.>`). A wildcard is not
valid in a published or declared topic name.

Each topic binds exactly one **type tag** — one data type — the first time
it is named with a tag. Constructing `Publisher<T, C>(topic)` or registering a
typed subscription on a concrete topic binds the topic at that call in C++; in
SV, constructing `shuttle_publisher #(T, C)` or registering a typed subscription
on a concrete topic binds it at construction or registration. A typed
subscription on a wildcard pattern carries a tag without binding a topic; an
SV raw-byte subscription has no tag. A first publish to a topic still unbound
(for example a raw-byte publication) binds it with that frame's tag. A
publisher fixes both the concrete topic and its type tag. A subscription fixes
its type tag and may use a concrete topic or wildcard pattern; a raw-byte
subscription (`subscribe_bytes`, SV `"*"`) has no type filter and matches
every tag. A byte subscriber receives the frame's encoded bytes rather than the
C++ object, so a typed publication reaching it requires `T` to have a codec. A
type without a codec still delivers to typed C++ subscribers, but a wildcard
byte subscription requires every matched typed publisher's type to have a
codec. Cross-language delivery requires both sides to agree on the tag string. On the SV side
that string comes from a registry: built-in scalars have canonical names, reflected classes
register their `type_tag` automatically, and other types register with
`` `shuttle_register_type ``. Handles derive the tag from `T`; a conflicting registration is fatal,
so one type cannot acquire two spellings, and an unregistered type falls back to `$typename(T)`.
Cross-language delivery needs a portable tag, supplied by reflection or `` `shuttle_register_type ``.

Binding conflicts are errors (`TypeMismatchError`): using a tag other than
the bound tag to declare a topic, construct its publisher, publish to it, or
register a subscription on a concrete topic; or first binding a topic to a tag
that disagrees with an existing concrete typed subscription (wildcard
subscriptions are not part of that check). An SV publisher constructor that
fails this way leaves an invalid handle: `valid()` is false and `last_error()`
carries the reason. A wildcard typed subscription whose tag does not match a
frame is not an error: it is simply not a target of that frame and is counted
in no counter. A raw-byte subscription matches every tag and never declares a
binding.

The broker keeps no payload between frames. A subscriber receives only frames whose target
snapshot already included its registration; a publish that has fixed its target set never adds a
subscriber registered afterwards.

### Frame

A **frame** is one published message together with its metadata. A publish
creates a frame and fixes its payload and target subscriber set;
`(topic_name, topic_seq)` identifies the frame across both languages.

The **target set** is fixed at the publish call: subscriptions whose pattern
matches the concrete topic name and whose type filter matches the frame's
`type_tag` (name ∩ type). A raw-byte subscription has no type filter and
matches every tag. A type-disjoint subscriber is not a target at all — it gets
no delivery and is counted in no frame or subscriber counter.

Every delivery carries a `Meta` (C++) / `shuttle_meta` (SV) with the same
fields on both sides:

| Field | Meaning |
|---|---|
| `topic_name` | the concrete topic published to (never a wildcard, even for pattern subscribers) |
| `type_tag` | the message type tag |
| `topic_seq` | per-topic counter from 1, assigned by the broker, shared by both languages and all publishers — `(topic_name, topic_seq)` is the frame's identity |
| `corr_id` | correlation id for request/response; 0 = uncorrelated, and it rides in the header rather than the payload |
| `stamp` | simulation time at publication |

### Subscriber and entry

A **subscriber** is one registered callback. Every registration declares
exactly one **entry**, fixed at the registering call — never a runtime flag:

| Entry | C++ registration | SV registration | May consume simulation time |
|---|---|---|---|
| blocking | `subscribe<T, C>(pattern, cb)` | `shuttle_subscribe(pattern, sink, tag)` | yes |
| nonblocking | `subscribe<T, C>(pattern, nb(cb))` | `shuttle_subscribe_nb(pattern, sink_nb, tag)` | no (zero-delay) |

The entry decides *where* the callback may run:

- `publish_serial` / `publish_ordered` / `publish_unordered` invoke whichever entry the
  registration used.
- `publish_now` invokes **only nonblocking entries** synchronously on the
  publisher's stack; blocking targets are partitioned out beforehand and
  handled per `NowPolicy`.

One registration = one subscriber = one entry. If the same object needs both
behaviors, register twice (two handles, two counters, unsubscribed
separately).

A registration lasts until the subscriber unsubscribes (C++ `Subscription::unsubscribe()`,
SV `shuttle_subscription::unsubscribe()`). Unsubscribing takes effect immediately: no later
publication targets that subscriber, and a frame already in a snapshot settles it as `retired`
if its callback has not started. It does not wait for a callback already running.

The `nb(fn)` contract ("this callback never blocks") is upheld by the user;
the broker performs no runtime check. If a nonblocking callback reaches a
blocking point inside `publish_now`, it suspends the publisher itself.

### Publish flavors

`Publisher<T, C>` (C++) and `shuttle_publisher #(T, C)` (SV) offer the same four
flavors. Method names express **scheduling only**; the subscriber's entry
decides the callback kind. `T` is the message value type and `C` is the codec:
it defines how a value turns into bytes and bytes back into a value. In C++
`C` defaults to `Codec<T>`: a type with an available codec reaches SV or byte
subscribers without naming it, while a type without one still delivers within
C++. SV defaults `C` to `T`, so reflected message classes carry their own codec
and native scalars name one explicitly. To use a different encoding, either
side writes another codec as `C`.

| Flavor | Where callbacks run | Ordering | Handle |
|---|---|---|---|
| `publish_now(msg, policy)` | synchronously on the publisher's stack (nonblocking entries only) | strict FIFO | returned after the sync section |
| `publish_serial(msg, trig)` | background, one serial chain per topic | per-topic FIFO, join order | returned immediately |
| `publish_ordered(msg, trig)` | background, one task per target subscriber | per-(topic, subscriber) FIFO; subscribers run in parallel | returned immediately |
| `publish_unordered(msg, trig)` | background, one task per target subscriber, no chain | none | returned immediately |

A **delivery unit** is a background weave task that runs a publish's deliveries. `serial`
creates one per frame on the topic's chain. `ordered` and `unordered` create one per target
subscriber; `ordered` joins that `(topic, subscriber)` chain, while `unordered` joins no
chain. `publish_now`'s synchronous section runs no
delivery unit; targets deferred by `NowPolicy::defer` join the topic's serial chain as a
delivery unit. Scheduling and revocation are per unit. Like any simulation process, a unit
also yields simulation time at an out-of-weave blocking point, which weave cannot see or
interrupt. Revocation can cancel its task only at an in-weave blocking point; at an
out-of-weave block, revocation cannot interrupt the callback, which runs until it returns.
The target still settles as `revoked` when the callback returns; the revocation call itself
never waits for it.

Within one `serial` frame, target callbacks run one after another in registration order.
`ordered` and `unordered` create separate units per target subscriber, so callbacks to
different subscribers in the same frame have no order guarantee; `ordered` only orders a
subscriber's `ordered` frames along its `(topic, subscriber)` chain.

All four take a **snapshot** at the call: the message copy and the subscriber
set are locked in; later subscribe/unsubscribe calls do not change who this
frame targets. Unsubscribe still takes effect immediately — a snapshotted
subscriber that unsubscribes before its callback runs ends the frame in the
`retired` terminal state, not `delivered`.

Ordering across flavors is not promised: an `ordered` frame and a `serial`
frame of the same topic may overtake each other, and `unordered` units may
overlap or be overtaken by either kind.

#### NowPolicy

What `publish_now` does about subscribers whose entry is blocking (they cannot
be called on the publisher's stack):

- `NowPolicy::defer` (default) — hands them to the topic's background serial
  chain; the returned `Publication` covers their completion.
- `NowPolicy::skip` — drops them from this frame's target set; counted in
  `skipped()` and in the `skipped` component of `dropped()`.
- `NowPolicy::reject` — throws `CapabilityError`; the frame is never published
  (type binding and seq are untouched).

#### Trigger

An omitted trigger argument or a default-constructed `Trigger{}` is **immediate**
(`Trigger::immediate()`; SV `shuttle_trigger::none()`): it adds no wait, so the frame joins its
chain at the publish call, and an unchained unit is readied immediately. Any other `Trigger`
defers when a background (`serial`/`ordered`/`unordered`) publish *starts*; the snapshot is
still taken at the call, so the trigger decides *when*, never *to whom* or *what*. A deferred `serial` or `ordered` frame does
not hold its chain while waiting — it joins at trigger time, so a delayed
`publish_serial` never blocks later frames (delivery order for such frames is
join order, not publish order). `unordered` joins no chain at all; its trigger
gates only that unit's own start.

A `Gate` adds manual release on top of a condition: firing it releases every
pending frame of that gate immediately, and the release is sticky, broadcast
and idempotent. A released frame is an ordinary delivery; only revocation
settles a frame without delivering it. Revoking a frame does not stop the
underlying condition.

### Publication: every frame is accounted

Each target subscriber ends in exactly one of **five terminal outcomes**, identical in both
languages:

| State | Meaning |
|---|---|
| `delivered` | callback ran to completion |
| `failed` | callback threw / frame could not be materialized / delivery cancelled / trigger failed |
| `retired` | unsubscribed after the snapshot, before the callback |
| `revoked` | the revocation was accepted while this target was still in flight: it never started, or it was active and unfinished |
| `skipped` | publisher's policy chose not to deliver (`NowPolicy::skip` only) |

`deferred` is not a terminal outcome: under `publish_now` with `NowPolicy::defer`, a blocking target
is counted as deferred while it is handed to the background chain, then settles as `delivered`,
`failed`, `retired` or `revoked`.

The `Publication` handle exposes those outcomes and the transient deferred count as counters with
three invariants: `finished() ≤ subscriber_count()`, `done() ≡ finished() == subscriber_count()`,
and `subscriber_count() + skipped()` equals the frame's full target set. One subscriber's failure
never stops the others, and completion of all targets does not by itself mean every delivery
succeeded.

#### Counters

Counter names mirror those outcomes:

- **Frame-level counters** (`Publication`): `subscriber_count()` is the name ∩ type target set fixed at snapshot, minus targets removed by `skipped()`; `finished()` counts targets settled as `delivered`, `retired`, `failed` or `revoked`; `skipped()` counts targets removed by `NowPolicy::skip`; `deferred()` counts targets `NowPolicy::defer` handed to the background chain; `retired()` and `revoked()` are the corresponding outcome components; `done()` means `finished() == subscriber_count()`.
- **Subscriber-level counters** (`Subscription`): `received()` counts frames whose outcome for this subscriber was `delivered`; `dropped()` counts frames whose outcome was `retired`, `skipped`, `failed` or `revoked`; `revoked()` is the `revoked` component of `dropped()`. `received() + dropped()` therefore counts every frame whose name ∩ type target set included this subscriber. All three counters stay readable after `unsubscribe()`.
- **Topic-level counters** (`TopicInfo`): `published` counts frames; `delivered`, `retired`, `skipped`, `failed` and `revoked` count targets by outcome; `dropped` is `retired + skipped + failed + revoked`; `deferred` counts deliveries handed to the background chain.

### Revoking a frame in flight

`unsubscribe()` says "this subscriber leaves"; `revoke()` says "this frame should not arrive". They
are orthogonal: a revocation targets a `Publication`, an unsubscription targets a `Subscriber`, and a
revoked frame still counts an unsubscribed subscriber's target as `retired`, not `revoked`.

Revocation is nonblocking and idempotent, acts only on frames still in flight (never future
publishes), and is best effort rather than rollback: the callback may already have changed
application state when the revocation takes effect.

What matters is when the revocation is accepted. A target still queued or running at that moment
settles `revoked`, whether or not its callback later returns normally or observes the cancellation.
Only targets that had already finished settle `delivered`. Cancellation interrupts a callback only at
an in-weave blocking point; out-of-weave blocking and shielded spans may run to completion while the
target still settles `revoked`.

The cleanup hook is part of a subscription registration: you supply it when registering the
subscriber (`subscribe<T, C>(pattern, cb, on_cleanup)` or `subscribe_bytes(pattern, cb, on_cleanup)` on
the C++ side, `shuttle_cleanup_sink` / `shuttle_subscribe_with_cleanup` on the SV side), and it applies to every
frame that subscriber receives. It runs once when a frame targeting that subscriber is revoked while the target is active,
in the revoking process and before the cancellation is issued. It must not block and must be
idempotent. The revoked callback may still be running when the hook executes — cancellation only
lands at an in-weave blocking point — so the hook must tolerate the callback continuing to use the
frame.

In SV the cleanup hook returns `int`: `0` means success and any nonzero value is a cleanup failure.
A failing cleanup hook is recorded as that target's `Failure` and the target settles `failed`;
revocation does not depend on whether the hook succeeded.

Bulk revocation (`revoke_topic` / `revoke_all`) follows the same rule: it moves only in-flight frames
into revoking and returns how many this call moved.

### Mailbox

A **mailbox** is a subscription with a queue: "wait for the next frame"
instead of "let a callback handle each frame". It registers the nonblocking
entry (the internal callback only copies into the queue), so `publish_now`
fills a mailbox synchronously. A mailbox is an ordinary subscriber: it counts
in `subscriber_count()` and honours wildcard patterns.

Bounded mailboxes choose an overflow policy — drop the oldest frame, drop the
newest frame, or reject new frames — and reject blocking policies because a
delivery callback must never block. Queue overflow is tracked separately from
subscription drops.

### Requester and response

Request/response is sugar over the same primitives: one request topic, one
response topic, and the correlation id in the frame header. `Requester`
allocates `corr_id`, subscribes to the response topic, and demultiplexes
replies into per-`Call` queues. On the responder side, C++ `serve` subscribes
to the request topic, calls your handler, and publishes the return value with
the id echoed; SV registers an ordinary sink and answers inside the callback
with `shuttle_publisher::reply`, which echoes the id. Request and response
topics must differ (the responder publishes from inside its request callback
— the same topic would deadlock the serial chain).

A request may target several subscribers. The reply convention is one answer
per target; a caller that tolerates silence must bound how many replies it
waits for.
