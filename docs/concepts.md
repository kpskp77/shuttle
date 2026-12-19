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

## Wait kinds and where a suspension sits

Shuttle uses weave's wait model unchanged and adds no wait kind of its own. The definitions of leaf
waits, composite waits (synchronization and task-lifecycle), task context, in-weave and out-of-weave
blocking, and ownerless waits live in [weave's concepts page](https://kpskp77.github.io/weave/concepts#wait-kinds-and-where-a-suspension-sits).

Shuttle's publication, mailbox, requester and non-task trigger waits are synchronization composite
waits; `Task::await`, reached through `after(const Task&)`, is the only task-lifecycle composite wait
Shuttle exposes and is fatal without a task context. A blocking subscriber entry runs in a background
delivery task, so its waits have a task context; a nonblocking callback must never reach a blocking
point inside `publish_now`'s synchronous section. The API reference maps each shuttle member to its
wait kind.

## Core concepts

### Topic and type tag

A **topic** is a dotted name (`uart0.tx`). A publication uses a concrete name; a
subscription may use a pattern with NATS-style wildcards (`*` for one segment,
`>` for a trailing tail). A wildcard is not valid in a published or declared
topic name.

Each topic binds one **type tag** at first declaration, naming the message type
published there. A conflicting declaration or subscription is rejected; a typed
subscriber never receives a message of another type. Cross-language delivery
requires both sides to agree on the tag string.

### Frame

A **frame** is one published message together with its metadata. A publish
creates a frame and fixes its payload and target subscriber set;
`(topic_name, topic_seq)` identifies the frame across both languages.

### Subscriber and entry

A **subscriber** is one registered callback. Every registration declares
exactly one **entry**, fixed at the registering call — never a runtime flag:

| Entry | C++ registration | SV registration | May consume simulation time |
|---|---|---|---|
| blocking | `subscribe<T>(topic, cb)` | `shuttle_subscribe(topic, sink, tag)` | yes |
| nonblocking | `subscribe<T>(topic, nb(cb))` | `shuttle_subscribe_nb(topic, sink_nb, tag)` | no (zero-delay) |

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

`Publisher<T>` (C++) and `shuttle_publisher #(T)` (SV) offer the same four
flavors. Method names express **scheduling only**; the subscriber's entry
decides the callback kind:

| Flavor | Where callbacks run | Ordering | Handle |
|---|---|---|---|
| `publish_now(msg, policy)` | synchronously on the publisher's stack (nonblocking entries only) | strict FIFO | returned after the sync section |
| `publish_serial(msg, trig)` | background, one serial chain per topic | per-topic FIFO, join order | returned immediately |
| `publish_ordered(msg, trig)` | background, one task per subscriber | per-(topic, subscriber) FIFO; subscribers run in parallel | returned immediately |
| `publish_unordered(msg, trig)` | background, one task per target, no chain | none | returned immediately |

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
  (type binding, seq, and the retained snapshot are untouched).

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

### Revoking a frame in flight

`unsubscribe()` says "this subscriber leaves"; `revoke()` says "this frame should not arrive". They
are orthogonal: a revocation targets a `Publication`, an unsubscription targets a `Subscriber`, and a
revoked frame still counts an unsubscribed subscriber's target as `retired`, not `revoked`.

Revocation is nonblocking and idempotent, acts only on frames still in flight (never future publishes
or retained values), and is best effort rather than rollback: the callback may already have changed
application state when the revocation takes effect.

What matters is when the revocation is accepted. A target still queued or running at that moment
settles `revoked`, whether or not its callback later returns normally or observes the cancellation.
Only targets that had already finished settle `delivered`. Cancellation interrupts a callback only at
an in-weave blocking point; out-of-weave blocking and shielded spans may run to completion while the
target still settles `revoked`.

The cleanup hook is part of a subscription registration: you supply it when registering the
subscriber (`subscribe_with_cleanup<T>` on the C++ side, `shuttle_cleanup_sink` /
`shuttle_subscribe_with_cleanup` on the SV side), and it applies to every frame that subscriber
receives. It runs once when a frame targeting that subscriber is revoked while the target is active,
in the revoking process and before the cancellation is issued. It must not block and must be
idempotent. The revoked callback may still be running when the hook executes — cancellation only
lands at an in-weave blocking point — so the hook must tolerate the callback continuing to use the
frame.

Bulk revocation (`revoke_topic` / `revoke_all`) follows the same rule: it moves only in-flight frames
into revoking and returns how many this call moved.

### Frame identity and Meta

Every delivery carries a `Meta` (C++) / `shuttle_meta` (SV) with the same
fields on both sides:

| Field | Meaning |
|---|---|
| `topic_name` | the concrete topic published to (never a wildcard, even for pattern subscribers) |
| `type_tag` | the message type tag |
| `topic_seq` | per-topic counter from 1, assigned by the broker, shared by both languages and all publishers — `(topic_name, topic_seq)` is the frame's identity |
| `corr_id` | correlation id for request/response; 0 = uncorrelated, and it rides in the header rather than the payload |
| `stamp` | simulation time at publication |

### Retained topics

`set_retained(true)` makes the broker latch the latest frame per topic and
replay it to new subscribers at registration. Only the latest frame is kept;
there is no retained history and no QoS level.

### Mailbox

A **mailbox** is a subscription with a queue: "wait for the next frame"
instead of "let a callback handle each frame". It registers the nonblocking
entry (the internal callback only copies into the queue), so `publish_now`
fills a mailbox synchronously. A mailbox is an ordinary subscriber: it counts
in `subscriber_count()`, receives retained replays, and honours wildcard
patterns.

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

### Trigger

A `Trigger` defers when a background (`serial`/`ordered`/`unordered`) publish
*starts*; the snapshot is still taken at the call, so the trigger decides
*when*, never *to whom* or *what*. A deferred `serial` or `ordered` frame does
not hold its chain while waiting — it joins at trigger time, so a delayed
`publish_serial` never blocks later frames (delivery order for such frames is
join order, not publish order). `unordered` joins no chain at all; its trigger
gates only that unit's own start.

A `Gate` adds manual release on top of a condition: firing it releases every
pending frame of that gate immediately, and the release is sticky, broadcast
and idempotent. A released frame is an ordinary delivery; only revocation
settles a frame without delivering it. Revoking a frame does not stop the
underlying condition.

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
| chain | per-topic (`serial`) or per-subscriber (`ordered`) FIFO of pending frames; `unordered` uses no chain |
| outcome | one target's terminal disposition: delivered / failed / retired / revoked / skipped |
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
| parallel delivery, slow subscriber must not delay others | `publish_ordered` |
| independent callbacks, no ordering requirement | `publish_unordered` |
| deliver later, when a condition holds | any background flavor + `Trigger` |
| "wait until N frames arrived" in my process | `Mailbox` |
| ask-and-answer with timeout | `Requester` + `serve` |
| latest value to late joiners | retained topic |
| watch a topic without knowing its type | `subscribe_bytes`, or SV `"*"` (on a subscription or a mailbox) |
