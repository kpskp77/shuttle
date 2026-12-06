# shuttle architecture

For people who need to understand or modify the shuttle implementation — the broker model, the
three publish paths, and why the code is shaped this way. The operational invariant checklist a
diff is checked against lives in [AGENTS.md](../AGENTS.md); the svdpi/systemc backend boundary and
the full DPI protocol live in [backends.md](backends.md); positioning lives in the
[README](../README.md), concepts, terminology and the public API in the
[user guide](user-guide.md).

## The model everything derives from

**A simulation process is a coroutine, not an OS process** (inherited from weave): at any instant
exactly one process runs C++-side code, it is never preempted, and it suspends only at explicit
weave blocking points. Every guarantee in this document follows from that model; a reader who holds
it can derive rules that are not written down.

The second half of the model is what shuttle adds on top: **publishing is snapshot plus scheduled
handoff**. A publish call locks in the payload and the target set at that instant (an immutable
*frame*), and every target's frame is then handed to a callback entry whose capability was fixed at
registration. Nothing about a frame changes after the call; the only question the framework answers
is when and through which entry each target's callback runs, and what terminal state the attempt
reached. Simulation time is the scarce resource, so the interesting design decisions are all about
which callbacks may consume it and where they are allowed to run.

Consequences that are used everywhere below:

- Broker state (`topics` / `subs` / `pubs`) is plain data with no locks; any check-modify sequence
  without a suspension point in between is atomic. `shared_ptr` reference counts crossing the
  language boundary are safe for the same reason.
- All "background" delivery runs in weave tasks; the broker introduces no threads. FIFO ordering
  and cross-subscriber parallelism are properties of the weave scheduler, not of broker code.
- State that must outlive a suspension has to be consistent *before* the suspension point, because
  from that instant another process may inspect it.

## Boundaries and contracts

```
                      ┌──────────────────────────── user code ────────────────────────────┐
                      │  C++: Publisher<T> subscribe<T> Publication Subscription Trigger  │
                      │  SV : shuttle_publisher #(T) shuttle_subscribe sink(_nb) handle   │
                      └───────────────┬────────────────────────────────────────┬──────────┘
                                      │ public headers (include/shuttle/*.hpp) │ SV package (sv/shuttle_pkg.sv)
        ┌─────────────────────────────▼───────────┐        ┌───────────────────▼───────────┐
        │  broker core (src/broker/)              │        │ shuttle_pkg.sv                │
        │  Topic table / wildcards / type binding │        │  registry / sub / handle      │
        │  three publish schedulings / retained   │<──DPI─>│  trigger / event / publisher  │
        │  C++ API and handles: src/*.cpp         │        │  frame pull + {>>{}} packing  │
        └───────┬────────────────────────▲────────┘        └───────────────────────────────┘
                │ backend-agnostic       │ backend boundary (7-entry detail::backend facade,
     ┌──────────▼─────────┐   ┌──────────┴─────────┐          src/backend/backend.hpp)
     │ backend/svdpi/     │   │ backend/systemc/   │
     │ bridge + DPI face  │   │ no SV bridge:      │
     │ FrameContext+scope │   │ dispatch* throws   │
     └──────────┬─────────┘   └────────────────────┘
                ▼
        weave (task/event/port; both backends)  ← concurrency, single-active-process contract
```

- The broker core knows nothing about DPI or SystemC. It reaches the outside only through the
  7-entry `detail::backend` facade in `src/backend/backend.hpp` (`available` / `dispatch` /
  `dispatch_nb` / `revoke` / `note_retired_delivery` / `take_retired_delivery` / `frame_revoked`).
  Time is **not** in that facade: `Meta::stamp` and all timeout arithmetic read `weave::now()` directly.
- `src/backend/<backend>/` directories never include each other; there are no
  `SHUTTLE_BACKEND_*` macros. Switching backend = switching directory (selected by
  `add_files("src/backend/<backend>/**.cpp")` in `xmake.lua`). svdpi is the sole exception to
  backend isolation: it is the only FFI-carrying backend, and its `facade.cpp` additionally sees
  broker internals (`broker/broker.hpp`, `detail/publication.hpp`). There will never be a second
  FFI caller.
- The C++ ↔ SV boundary itself — payload passing, scope, the import/export tables, the byte layout
  — is defined authoritatively in [backends.md](backends.md).
- `include/shuttle/detail/abi.hpp` is a second public layer (stable ABI): installed and versioned,
  but user code includes it only indirectly through `publisher.hpp` / `subscription.hpp`, because
  the public templates (`Publisher<T>` / `subscribe<T>`) must see the `pub_*` / `sub_*`
  declarations in the user's translation unit.
- `mailbox.hpp` and `requester.hpp` are header-only components: no `.cpp`, no exported symbols,
  zero broker state. Their state lives in the header objects themselves.

## Terminology

The terms used below — frame, target, entry, delivery, chain, terminal state — are defined in the
[user guide's terminology table](user-guide.md#terminology), and the decisions assume them. Two
implementation-level terms are local to this document: a **delivery unit** is the background
executor of deliveries (one weave task per frame for `serial`, one per subscriber for
`concurrent`), and **bookkeeping** is the per-frame / per-subscriber / per-topic counters for the
terminal states.

## Key design decisions

### One registration = one subscriber = one entry

The entry a subscriber is invoked through is decided by the function called at registration: C++
`subscribe(fn)` / SV `shuttle_subscribe` = blocking entry; C++ `subscribe(nb(fn))` / SV
`shuttle_subscribe_nb` = nonblocking entry; `serve(...)` follows the same split. There is no
runtime `Capability` parameter anywhere in the public API, and a class is never probed (e.g. with
`$cast` against interface classes) to auto-register both entries.

Why: the entry is a property of the *registration*, not of the class, and it must be visible at the
call site. A runtime parameter would make the entry invisible there and would desynchronise
`subscriber_count()` / `publish_now` behavior between the two languages. A subscriber that needs
both entries registers twice. The rejected alternative — auto-registration of both entries per
class — was removed precisely because it turned capability into a class-level property, which is a
category error against the C++ model.

Observable consequence: `Subscriber` stores exactly one `Capability cap`, and `deliver` reads only
that. The SV bridge's `caps` argument accepts exactly 1 or 2 and rejects everything else.

### Blocking vs nonblocking describes the callback, not the call

`blocking` / `nonblocking` state whether the *callback* may consume simulation time — not whether
the entry blocks its caller. `publish_now`'s synchronous segment invokes only nonblocking entries;
with the default `defer` policy, blocking targets of the same publish still run, but from the
background chain, after `publish_now` returns.

`NowPolicy` applies only to blocking targets:

| Policy | Behavior | Timing consequence |
|---|---|---|
| `reject` | throws `CapabilityError` (C++) / returns null + last_error (SV) | the frame is never published: no `seq`, retained or counter advances |
| `skip` | drops those targets, counted in `skipped()` | other targets unaffected |
| `defer` (default) | hands the frame's blocking targets to the topic's serial chain (the nonblocking ones run now) | those callbacks run after `publish_now` returns |

For nonblocking targets `skip` and `defer` are indistinguishable: both complete before
`publish_now` returns. The hard constraint underneath is DPI: an export *task* may not run inside
an import *function* call chain (`Error-[DPI-INCDIC]`), so `dispatch_now` partitions targets by
capability first and the synchronous loop contains only nonblocking ones.

### The serial chain hands off the tail at publish time — or at trigger time

`publish_serial` and `publish_now(defer)` share one FIFO chain per topic, which yields the
testable law: **background delivery order on a topic equals enqueue order** — immediate-trigger
frames enqueue inside the publish call, delayed frames enqueue at their trigger moment.
`publish_concurrent` uses the same rule on one chain per (topic, subscriber): subscribers run in
parallel, each subscriber's consecutive frames stay strictly FIFO. The two chains never mix:
`serial` frames never enter a per-subscriber chain and vice versa, and no cross-flavor ordering is
promised.

The handoff itself is non-commutative and must happen inside the same non-suspending segment. Each
frame captures the chain-tail link it is queued behind and installs its own as the new tail:

```cpp
// immediate frame: handoff inside the publish call
ChainLinkPtr prev = chain_join(topic, 0, mine);  // link this frame is queued behind
if (prev) pub->blocked_by.push_back(prev);       // an empty tail = nothing in flight yet

// delayed frame: wait_trigger first, then the same step inside the task
```

A delivery unit awaits `prev`'s task and releases `mine` by reaching a terminal state — success or
failure. Reading `topics[topic].chain` at *completion* time instead of capturing it at enqueue time
was the original bug: a concurrent publish installs a different frame's tail, the release this frame
should have performed never happens, and every later frame on the topic blocks forever — observed as
simulation time frozen at the last event with no error. The release is the unit's terminal task
state rather than a statement in its body, so a failed or cancelled unit still releases the chain:
there is no exit path that can skip it.

Delayed frames must not hold the tail at publish time. An `after(Event)` delay is unbounded;
holding the tail would pin every later frame on the topic (including frames with no trigger at
all) and `publish_serial(...).wait()` deadlocks permanently — worst when the trigger is satisfied
by a callback of a *later* frame on the same topic.

The price of the serial chain is head-of-line blocking across subscribers: one subscriber's
callback must fully finish before the next starts. That is an accepted trade-off; the escape hatch
is `publish_concurrent`, which keeps exactly the per-subscriber FIFO and drops only the
cross-subscriber ordering.

The chain tail is a `ChainLink{task}` held by `shared_ptr`, because a waiter must see the *live*
value — a by-value copy would freeze the handle at handoff time. `task` is the delivery task that
releases the link, recorded once from the handle `weave::create_task` returns: a frame knows its
unit the moment it creates it, and a link sitting in the chain without a handle would read as
"nothing to wait for". No id is kept beside it — the handle is both the release signal and the
identity the self-wait check compares against, and a terminal task awaits immediately, so a waiter
that arrives after the release cannot miss it. `Broker::remove_sub` erases that subscriber's tail
slot so unsubscribing never strands chain links in `topics`.

Awaiting the task rather than a private event makes the predecessor's *outcome* a hazard the event
did not have: `Task::await()` rethrows a failed predecessor's exception and raises `CancelledError`
for a cancelled one, while the frame behind it still owes its delivery. `await_chain` therefore
reads the link as ordering only — the failure is already recorded on the predecessor's `PubState`,
and `cancelled()` tells the link's own cancellation apart from one injected into the waiter, which
is rethrown. The order in which the two become terminal decides nothing: whatever the predecessor
did, this frame delivers and is counted on its own.

### Self-waiting is diagnosed at the wait site, not the enqueue site

Publishing to the same topic inside a callback and then `wait()`ing on the new frame deadlocks
under any FIFO design — in `serial` the inner frame queues behind the current one, and in
`concurrent` the same is true whenever the target set includes the publisher's own registration.
The diagnosis relies on `ChainLink::task`: `detail::check_self_blocked` runs *before* the
suspension in `Publication::wait()` / `wait(timeout)` / SV `shuttle_c_wait_pub_`, and ends the run
through `weave::fatal` when any link in `blocked_by` belongs to the calling task.

Why the wait site: publishing to one's own topic *without* waiting (relay/forward) is legal, and in
that case the tail really is held by the current callback's delivery task — the same observation
that must not count as a violation at enqueue time. Why a fatal and not an exception: the frame has
no result to hand back, so a `catch` could only turn the diagnosis into a silent hang; the report
(the same `weave::fatal` entry the core uses for contract violations) carries the wait graph and
ends the simulation on both backends (`$fatal` / `SC_REPORT_FATAL`). What stays undiagnosed is a
cycle between two *unrelated* tasks — chain ownership only proves "waiting for oneself", not an
arbitrary wait graph.

### Batch waits are snapshots, and they never exclude the caller

`wait_topic(pattern)` / `wait_all()` are the waiting half of the same active-set snapshot
`revoke_topic` / `revoke_all` use. They copy `Broker::active_pubs` at the call, wait for every frame
in that copy, and return; a frame published after the snapshot is not theirs to wait for. The
counted form returns the snapshot size, the timed form returns false when its deadline expires, and
a revoked frame still satisfies the wait — revocation changes a frame's outcome, not whether it is
finished. A failure is not aggregated: this is a completion barrier, not `result_all()`; read
`failures()` on the handles you kept.

The snapshot rule has a consequence that cannot be papered over: `wait_all()` called from inside a
delivery callback includes the frame that callback is delivering, and that frame cannot finish until
the callback returns. `wait_topic(pattern)` has the same problem exactly when the pattern matches
the frame being delivered; waiting for an unrelated topic is legal and useful. The choice is to make
the impossible call fatal, not to subtract the caller's frame: an `all` that silently excludes the
one frame the caller is standing in is no longer all, and a `catch` would merely turn the diagnosis
into a silent hang. The report therefore goes through the same `weave::fatal` entry as the self-wait
above.

The check has two sources because a frame has two ways to be on the calling task's stack. A
serial/concurrent frame owns `PubState::units` (one delivery task, or one per target); a
`publish_now` frame has no unit during its synchronous segment, so `PubState::sync_owner` records the
task id around that segment and is restored before the call returns. `check_batch_self_wait` reads
both; `wait_matching` then runs `check_self_blocked` on every frame in the snapshot, covering a frame
queued behind a chain the caller holds. `sync_owner == 0` covers an SV zero-delay callback with no
weave task; an ordinary `initial` block is not inside a synchronous segment, so it does not match.

This is deliberately not a global delivery stack. A callback can suspend at a weave blocking point,
so a stack shared by all tasks would keep a frame attributed to a task that is no longer delivering
it; with two unrelated tasks waiting on each other's frames, that produces a false positive. The
per-frame fields are also cheaper: no `current_task()` call is added to `deliver`, only to the batch
wait itself. The boundary is the same as the self-wait above — a cycle between unrelated tasks
remains undiagnosed.

### Quiescence is a loop over snapshots, not a bigger snapshot

`quiesce_topic(pattern)` / `quiesce_all()` wait for the active set to become empty. They cannot be
one snapshot: a frame published while the caller is suspended is not in that snapshot, and a
snapshot wait that returned after its own frames would leave that later frame running. Each pass
therefore takes a fresh snapshot and waits for it; the next pass observes whatever arrived in the
meantime. The loop stops only when a pass sees an empty matching set. In this cooperative model no
publication can slip between that observation and the return, because there is no suspension point
between them — no active-set change event or global generation counter is needed.

This also means a quiesce has no useful count: the number of frames it observed depends on how long
the system kept publishing. The untimed form returns nothing; the timed form returns true when a
pass saw the set empty before the deadline and false when the deadline expired while a matching
frame was still active. A system that keeps publishing can keep the untimed form waiting forever;
the timed form still returns false at its deadline. That is the intended meaning of quiescence,
not a lost wakeup.

The self-wait diagnosis is the batch-wait one: `quiesce_all()` in a delivery callback, and
`quiesce_topic()` whose pattern covers the frame being delivered, can never see an empty set and end
the run through `weave::fatal` before the first suspension. A callback may quiesce an unrelated
topic; each pass still runs `check_self_blocked` against its snapshot, since a completed frame can
release a chain that a later pass would otherwise wait on.

### Unsubscribe takes effect immediately; in-flight deliveries retire

A snapshot guarantees *who was selected*, not *that they will be called*. Both retirement sources
are recorded as the `retired` terminal state (part of `dropped`, never `delivered`, no `Failure`):

- C++ side: `Broker::remove_sub` sets `Subscriber::removed`; `deliver` checks the flag before the
  kind dispatch. The flag is necessary because the snapshot holds a `shared_ptr` — without the
  check the removed callback would really run.
- SV side: `shuttle_registry_` drops silently via `retired_[id]` (only never-registered ids
  log an `error` line on `shuttle.sub`) and calls `shuttle_c_sub_retired_`; `Broker::deliver` converts the attempt via
  `take_retired_delivery()`.

The two sources are disjoint and neither replaces the other: the C++ flag cannot see SV-side
`shuttle_subscription::unsubscribe()` (it deletes the registry entry directly), and the SV report cannot
cover C++ subscribers. Earlier only the SV source produced `retired` while C++ delivered to
removed callbacks — a backend-specific terminal state, which is a category error. The reverse
(keeping the frame on the SV side too) was rejected: it requires cross-language in-flight
reference counting and callbacks running after `unsubscribe()` returned, both worse than dropping
a frame.

### Revocation is a decision taken while the frame is in flight

`unsubscribe()` says "this subscriber leaves"; `revoke()` says "this frame should not arrive". They are
orthogonal: a revocation targets a `Publication`, an unsubscription targets a `Subscriber`, and
a revoked frame still counts the unsubscribed subscriber's target as retired, not revoked.

Revocation is not a new delivery path — it is a second terminal-state source, so it reuses the same
accounting. The target is the accounting unit, but a revocation acts on the *delivery unit*, and the
two are not the same number:

- `concurrent`: one task per subscriber, one unit per target;
- `serial`, and `now(defer)`'s background half (its blocking targets are handed to a serial frame of
  their own): **one** task for the whole frame, and canceling it is canceling the frame, not the
  current target. So `PubState::slots` records, per target, whether it is currently inside a callback
  (`TargetSlot::active`), whether the revocation was accepted while it was (`TargetSlot::revoke_seen`),
  and how it ended (`TargetSlot::end`); an active serial target is left to its own `CancelledError`,
  and everything after it is settled `revoked` because it will never start.

Which windows exist, what a revocation can and cannot interrupt, and what the counters mean afterwards
are the user-facing contract, stated in the [user guide](user-guide.md), "Revoking a frame in flight".
What matters here is the mechanism that makes it true: `Broker::revoke_pub` settles a target that has
not started at once, cancels the delivery unit's task for one suspended at a weave blocking point, and
records on every slot that was active at that moment (`TargetSlot::revoke_seen`) that the revocation
came first — whether or not the registration carries a hook. `Broker::deliver` reads that slot fact
when the callback returns, which is why a target inside a shield, a foreign region or a nonblocking
entry settles `revoked` without weave ever interrupting it: the settlement records which terminal
state was established first, it is not a report of what happened to the code.

Why the cleanup hook exists at all: `Task::cancel` is cooperative, so it stops a callback only at a
blocking point and cannot undo what the callback already touched (a queue slot popped, a scoreboard
entry written, an SV signal driven). The hook is the one place to put that frame's residue back, and
it runs *before* the cancel — after the cancel the callback is in an unwinding state, and a cleanup
that runs later would race the very code it is supposed to repair.

The hook is a property of the registration, not of the frame: it is passed at subscribe time
(`subscribe_with_cleanup<T>(topic, cb, on_cleanup)`, `shuttle_subscribe_with_cleanup`), which makes
it statically known, one-shot, and visible in the subscriber's type. Every target of a frame is
revocable whether or not its registration carries a hook; the hook decides only *where* the cleanup
of a revoked frame runs. Consequently it is invoked *only* for targets that are `active` at
revocation time — a target that never started has nothing to clean up, and one that already returned
has already cleaned up — and its payload is the frame payload (the raw byte stream for a
`raw_ops` frame, never a null pointer), not the callback's decoded copy.

Only a blocking entry can carry a hook, and that follows from cancellation, not from the registration
surface. `Task::cancel` stops a callback only at a weave blocking point, so a hook is useful exactly
where such a point exists: it has to have run before that point is allowed to throw. A nonblocking
callback has no such point — cancellation never lands in it, and while it runs no other coroutine can
(single active process), so a revocation can observe it in flight only from a callback that sits
above it on the same stack: the synchronous segment of `publish_now` has no delivery unit to cancel,
and the `serial` / `concurrent` units that do invoke nonblocking entries are never interruptible
there. A hook registered on one would only ever
run against a callback that keeps running, which is worse than no hook at all. The capability is
therefore fixed by the registering call, and one registration = one entry still holds: a registration
with a hook is a blocking one.

The responder side carries the same registration: `serve_with_cleanup<Req, Resp>(req_pattern,
resp_topic, handler, on_cleanup)` reuses `serve`'s body and goes through
`subscribe_with_cleanup`, because a C++ responder is a plain callable and may block. SV spells the
same registration `shuttle_serve::with_cleanup`, whose handler implements `shuttle_cleanup_responder`
(the `task` shape plus a `cleanup(TReq, meta)` method — decoded, like C++'s `const Req&`, because
the adapter that owns the interface is parameterized): `serve` owns its subscription, so the hook has to be
passed *through* the factory for the registration it makes, and the factory is the only place that
can name it. A service that answers asynchronously — after a delay, from another process — is still
written out by hand as a `shuttle_cleanup_sink` registered through `shuttle_subscribe_with_cleanup`,
answering later with `shuttle_publisher::reply`, because no adapter can decide *when* such a service
is done. Both forms are supported and neither is a workaround.

An export task cannot be unwound from C++ either: it is the C++ caller's frame, and C++ does not
regain control until it returns. The revocation still reaches SV, because the waits SV code actually
sleeps in are the framework's: `shuttle_c_wait_pub_` suspends on a weave `Event`, whose wait registers
an abort leg when the calling process is a weave task. Cancelling the delivery unit cancels that wait;
the entry answers `SHUTTLE_WAIT_CANCELLED` and re-raises the cancellation on the calling task, so the
rest of the SV callback is interrupted at its next C++-side wait. A callback parked in something weave
cannot see — a plain `#delay`, an `@` on an SV event — is not interruptible, and the revocation waits
for its return.

The frame's revocation flag is still *published* for the duration of the dispatch
(`backend::FrameScope`, reading the frame's own `revoke_requested`), and the responder adapters ask it
(`shuttle_c_frame_revoked_`) before publishing an answer, which is why a revoked request is never
answered: an answer computed after the revocation reaches nobody. The publication is per delivery
task, not per process: a blocking entry suspends inside the export, several such deliveries can be
suspended at once, and their resume order is the scheduler's rather than LIFO — a single slot would
hand one callback the flag of another frame. That publication is not a
terminal-state channel, so no backend may invent a terminal state of its own; the `retired` channel
stays the only one a backend reports (an in-flight unsubscribe is a fact only the SV registry has).

### Revocation only lands where weave can see it

`Task::cancel` is cooperative and only one coroutine runs at a time, so the one thing a revocation can
interrupt is a callback at, or reaching, a weave blocking point; every other shape runs on to the end
of the region it is in. That follows from weave's model rather than from a broker limitation, and the
broker states it instead of papering over it — the shapes, the shield boundary that keeps a span
atomic, and the settlement each one gets are listed in the [user guide](user-guide.md). What the
broker does guarantee is that the outcome stays countable and honest: the hook runs once per target
active at revocation time, and a target the revocation reached before it finished is never reported
as `delivered`.

Scope of a revocation call is a snapshot, never a policy:

- `Publication::revoke()` — this frame;
- `revoke_topic(pattern)` — every in-flight frame whose *concrete* `meta.topic_name` matches the
  pattern (NATS syntax, the same matcher as subscriptions). It matches frame topics, not
  subscription patterns, so `std::string_view` is enough and no broker state changes shape;
- `revoke_all()` — every in-flight frame.

Both bulk forms return the number of frames this call moved into revoking, so a second call returns
0 and nothing is re-run; they do not wait for anything (`wait()` still does the waiting), do not
touch retained values, topic sequences, or topic lifetimes, and do not block future publishes.
Matching needs a registry of in-flight publications (`Broker::active_pubs`, filled at publish, erased
in `pub_complete`), and a bulk call takes a snapshot of it before revoking — a hook may publish or
complete frames, and iterating the live map would make that a self-inflicted invalidation.

Two special cases fall out of the model rather than getting a rule of their own:

- `publish_now`'s synchronous segment cannot be revoked from outside — the call is still inside the
  publisher's stack frame, and nobody else can run while it does. A callback inside it can revoke the
  frame it is part of, and then the rule is the ordinary one: that target was active at revocation
  time and settles `revoked`, and the targets after it never run. Its deferred half is a full
  background publication, so the handle's revocation is forwarded to it (`PubState::deferred_pub`) and
  its counts merge back on completion, which is what makes `revoked()` on a `publish_now` handle add
  up.
- `Requester::call()` is a publication plus a response subscription; revocation does not silently
  cancel the call, and `Call::revoke()` is the one verb that does both halves
  (`publication().revoke()` + `cancel()`) and answers with what the frame said. Writing the two out
  by hand still works — that is what the handle exposes — but a caller that wants "this request is
  no longer wanted" should not have to remember both.

### The target set is name ∩ type, fixed at snapshot; type mismatch is not a target

Target selection happens once, at the publish call (`Broker::match_subs(topic, tag)` intersecting
`Subscriber::filter_tag` with the frame's `meta.type_tag`). A type-disjoint subscriber is not a
target: no `target_count`, no delivery unit, no `dropped`, absent from `subscriber_count()`.
`deliver` therefore never re-checks the tag.

Why: `subscribe<T>("uart.*")` subscribes to *type-T events under `uart.*`*; a frame of another
type was never its frame. Mis-typed tags are caught earlier, as `TypeMismatchError`, by
`Broker::check_filter_early` at subscription and `Broker::check_bind_compat` at first bind — the
latter exists because SV subscribers carry a tag without declaring a binding, and without it a
wrong tag would silently exclude the subscriber from every frame depending on registration order.
The last line of defense inside `deliver`: a `raw_ops` frame (unbound topic, pure bytes) hitting a
typed subscriber throws `PublishError` instead of bit-casting `vector<byte>` to `T`.

An empty `Subscriber::filter_tag` is not type-disjoint: it matches every tag under the name, which
is what `subscribe_bytes` and the SV byte sinks register. It is internal, though — no user-facing
entry point lets a caller spell it empty. The wildcard has a spelling of its own, `"*"` (the same
`*` topic patterns use), and `svdpi` translates it to the empty filter: `subscription_tag` accepts
`"*"`, refuses `""`, and `publication_tag` refuses both (a frame names one type). The tag is a
required argument of the SV subscription entry points, and where it can be omitted it defaults to
`$typename(T)`, never to `""`. An empty default would make "the tag was forgotten" and "every type
is wanted" the same expression, and nothing downstream could tell them apart: external payloads
are never reinterpreted, so the mistake would surface as a mis-decoded payload inside the SV
callback, far from the call site that made it.

### Exactly one completion advance point

`Publication::finished()` means "targets that reached a terminal state", and the only place that
advances it per target is `Broker::target_finished()`:

```cpp
void target_finished(const std::shared_ptr<PubState>& pub) {
  if (++pub->finished == pub->target_count && !pub->done_flag) pub_complete(pub);
}
```

Every per-target path — successful delivery, retired skip, callback exception, a serial unit's
unit-level failure (unattempted targets are still counted) — goes through it. There is no branch that
sets `finished = target_count` wholesale at unit end; that shape would make `done()` true before
anding. The one bulk advance is the `publish_now(defer)` merge: those targets never get a slot of
their own, so the deferred chain's `on_complete` adds its `target_count` in one step
(`pub->finished += n`) and then calls `pub_complete`. `pub_complete()` runs hooks before setting
`done_ev`, so a waiter woken by the event never observes the "SV process not yet woken" intermediate
state. A publish with zero targets completes immediately (`publish_serial` short-circuits too).
Everything that
"did not arrive" is countable: policy `skip` lands in `skipped()`, snapshot-time unsubscribe in
`retired()`, type-disjoint frames never enter the target set.

The six terminal states:

| State | Meaning | Counted at |
|---|---|---|
| delivered | callback ran to completion before the revocation was accepted (SV: export returned) | `Topic::delivered`, `Subscriber::received` |
| retired | never entered the callback, nobody at fault: unsubscribed after snapshot, before callback | `Publication::retired()`, `Topic::retired`, `Subscriber::retired` |
| failed | delivery did not complete cleanly: callback threw, frame failed to materialize, cancelled, unit-level failure | `Topic::failed`, `Subscriber::failed`, `failures()` |
| revoked | revocation accepted while the target had not finished: it never entered the callback, or it was active at that moment and settles revoked whatever its callback then did | `Publication::revoked()`, `Topic::revoked`, `Subscriber::revoked` |
| deferred | not yet started at return time (only `now`'s defer segment); later falls into one of the four above | `Publication::deferred()` (a marker) |
| skipped | never entered the callback, nobody at fault: removed from the frame-level target set by policy (only `now` + `skip`) | `Publication::skipped()`, `Topic::skipped`, `Subscriber::skipped` |

Accounting invariants (`dropped = retired + skipped + failed + revoked` at both topic and subscriber
level):

1. `done()` iff `finished() == subscriber_count()`, all three flavors, no exceptions;
2. `subscriber_count() + skipped()` = this frame's target-subscriber count (name ∩ type, fixed at snapshot);
3. `finished()` counts only delivered + retired + failed + revoked; hence `finished() ≤ subscriber_count()`;
4. subscriber-level `received() + dropped()` counts every frame whose name ∩ type matched it — note the frame-level/subscriber-level denominator differs by the `skip` step: `dropped()` counts policy-skipped frames, `subscriber_count()` does not.

Every settlement state is produced by one place, `Broker::settle_target(pub, idx, end)`, which reads
the target's slot: that is what makes a second settlement of the same target impossible, and what
keeps the counters above true across the four scheduling flavors. The two states that are decided
before a target ever gets a slot — `skipped` (policy) and `deferred` (the defer marker) — are
counted by `dispatch_now` at partition time, because those targets are not part of the frame's
slot list.

### Wildcards belong to subscription patterns only

Publish, `topic_declare` and `topic_set_retained` take concrete names; `>` must stand alone in the
last segment of a pattern, `*` alone in any segment; empty segments and empty strings are rejected
on both sides (`TopicPatternError`). Validation runs **before any state is built**.

Why publish-side rejection matters: routing is string comparison, so allowing
`publish_serial("uart.*")` would erect a phantom topic named `uart.*` in the `topics` table — with
its own `seq`, binding and retained slot — and it would really fan out to `uart.*`, `uart.>` and
`>` subscribers. It looks like broadcasting to a subtree; it is a name coincidence, and `uart0.*`
subscribers would not receive it. Worse, `check_bind_compat` skips wildcard subscribers, so the
misuse would not even surface a wrong tag. Why subscription-side validation matters: `match`
accepts the rest of the pattern once it sees `>`, so `a.>.b` silently degenerates to `a.>`; `a.rx*`
only matches the literal `a.rx*`. Both are "registered successfully, never receives" silences.

Read-only queries (`topic_retained`) do not validate: an illegal name simply reads as "never
bound". In `now_preflight`, name validation precedes the policy decision — the same illegal name
must not change its error with `NowPolicy`.

### `topic_name` and `topic_seq` are two orthogonal axes, and the publisher cannot see its own seq

`Meta::topic_name` answers "which channel" (shared by all frames of a topic, so it does not
identify a frame); `Meta::topic_seq` answers "which frame on that channel" (per-topic, from 1, so
`a.1` and `b.1` coexist). The pair identifies a frame within the broker's lifetime. Neither can go:

- a single global seq makes the gap between adjacent frames on one topic meaningless, while all
  counters are per-topic and `topic_seq` exists precisely to be reconciled with them (a gap means a
  missed frame; on the `serial` chain it must be strictly increasing);
- name alone makes frames indistinguishable — a retained replay could not be told from a live
  frame (a late subscriber first sees the *old* `topic_seq`, then live frames continue: the jump is
  the "replayed history" signal);
- the name itself cannot go: a wildcard registration matches several concrete names, so a callback
  must learn the concrete source; the `topics` table is keyed by it. Frames always carry the
  concrete name; patterns never enter `Meta`.

`topic_seq` crosses the DPI boundary as-is (`longint topic_seq`), so C++ logs and SV `$display`
align on `(topic_name, topic_seq)`. It can never serve as a request-response correlation id,
because the publisher cannot see its own frame's `topic_seq` (see the correlation decision below).
The field names carry their scope prefix precisely because a bare `seq` was misread as global.

### `publish_now` has a reentrancy bound

Because callbacks run on the publisher's stack, a subscriber that `publish_now`s again recurses
rather than suspends; two mutually-publishing subscribers overflow the stack with no diagnosis.
`dispatch_now` carries a file-scope depth counter (`kMaxNowDepth = 8`) turning the cycle into
a `PublishError`. The bound is a diagnostic ceiling, not a policy: legitimate nesting
(request frame → responder handler → reply frame) reaches depth 2–3. Within the synchronous
segment a single callback failure does not abort the frame — it is recorded in `failures()` and
`first_error`, the loop continues, and the first exception is rethrown to the caller only after
all targets finished. On the SV side `shuttle_c_publish_now_` converts the exception into a return
code plus `shuttle_c_last_error_()`.

### Responses travel on `publish_now`; blocking entries are never reply targets

Replies use `detail::pub_now` with `NowPolicy::skip` (SV `shuttle_publisher::reply` likewise),
never `publish_serial`: with a `nb(handler)` responder and `send_now()`, the entire round trip
runs on the requester's stack — `send_now()` returns with the reply already in the `Call`
(`call.queued() == 1`), zero RTT, no simulation time consumed.

`skip` is the whole response-channel contract, and it is a delivery policy, not a registration
rule: a response topic is an ordinary topic to the broker. A blocking entry on it is legal to
register (a wildcard pattern covering the topic registers too) but is never a reply target —
the frame counts it in `skipped()` and the `skipped` component of `dropped()`, its callback
never runs, and it never touches the topic's serial chain, so a slow blocking observer cannot
delay a requester, a responder, or another observer. A reply is half of a rendezvous; a copy
queued behind a blocking observer's chain is a reply in name only, which is why the policy is
`skip` and not `defer`.

To watch the reply stream, register `nb()`: reply frames are delivered to every matching
nonblocking subscriber, the requester's own `Call` table included, and `Meta::corr_id`
distinguishes them — nonzero means a correlated reply (echoed from the request), `0` means a
hand-published frame. The topic name itself stays public (`resp_topic()`, hardcoded
cross-language strings are legal), and publishing to the topic by hand is legal; hand-published
frames reach blocking entries there per the publisher's own policy.

### A responder's answer is the handler's return value

`serve` owns its subscription, so its registration shape follows from what the handler returns, not
the other way round: the answer is the handler's *return value* on both sides. C++ spells it
`TResp fn(req, meta)` and lets the type decide. SV has no overloading on an entry, so the shape is
carried by two interface classes: `shuttle_responder` is a `task` with an `output TResp resp` (the SV
way to say "this function returns a value", and the only shape that may suspend before answering),
`shuttle_responder_nb` is a plain `function TResp respond_nb` that answers on the requester's stack.
`shuttle_serve::blocking` / `::with_cleanup` / `::nonblocking` pick the adapter, which is why one
registration still means one entry: `::with_cleanup` is the blocking shape with the cleanup hook
added, not a third answer shape.

### The correlation id lives in the frame header, not the payload

`Meta::corr_id` is the request-response correlation id: allocated by the requester, echoed back
by the responder, used to route a reply to its `Call`. It is the only business-writable field of
`Meta` (the rest are broker-filled); `0` means "not a correlated exchange". The public publish
trio does not expose it — `Publisher::publish_*` always sends `corr_id = 0`; only `Requester::send_*`,
`serve` and SV `shuttle_publisher::reply` write it (via the trailing argument of the internal
`detail::pub_*`).

Why not in the payload, in three load-bearing arguments:

- the publisher cannot see its own `topic_seq`, so a seq-derived id could not be written into the
  payload before publishing;
- ordering requires the id to be in the table *before* the publish: `send_now` + nonblocking entry
  means the responder replies on the publisher's stack synchronously — one step late and the reply
  is stale (`stale_responses()` grows);
- `topic_seq` is per-topic bookkeeping (`a.req` and `b.req` both start at 1, and `serve` supports
  wildcard request topics), so exposing it would collide ids and turn a diagnostic field into an
  ABI contract.

The counter is a process-level plain `static` (sound under the single-active-process model), so
two `Requester` instances sharing a response topic do not collide. The reply table holds
`weak_ptr`s; the `Call` holds the only strong reference, so dropping the handle (or `cancel()`)
releases the slot and late replies land in `stale_responses()` — countable, never silently
misdelivered. Without the id, out-of-order replies misassign (two in-flight requests, FIFO
order, swapped answers are undetectable when values coincide), a 3-target request cannot answer
"how many replies remain", a late reply from a timed-out request poisons the next one, and SV
responders have no integer to echo back.

`wait_all()`'s expected reply count is a convention, not knowledge: the framework defaults to
"each target of the request frame replies exactly once" (`publication().subscriber_count()`);
with non-replying observer subscribers, use `wait_for(n)` / `recv`. Request and response topics
must differ — the responder publishes its reply inside the request callback, and a shared topic
would queue the reply behind the callback that published it; the constructors throw
`std::invalid_argument`.

### The SV requester is the same design, with the counter across the DPI

`shuttle_requester #(TReq, TResp)` / `shuttle_call #(TResp)` mirror `Requester` / `Call` shape for
shape: the call slot is registered before the frame goes out (an nb responder answers inside the
publish call), `wait_for` bounds the whole wait with one deadline, and `wait_all` reads its
expected count from the request frame's `subscriber_count()`. One piece cannot live in SV and
becomes a DPI entry instead — `shuttle_c_take_corr_id_` (the [`detail::take_corr_id`] counter is
process-level C++ state; a second counter would let an SV call and a C++ call on one response
topic mint the same id).

The differences are the language, not the design: SV has no exceptions, so a failed constructor
leaves `valid()` false with `last_error()` set, `send_*` returns a null call instead of throwing,
and `recv`/`wait_*` report `ok == 0` for both timeout and cancellation (`TimeoutError` /
`CancelledError` do not exist there). The demux needs a handlable subscription callback but the
queue belongs to a parameterized class, so `shuttle_reply_target_` is a non-parameterized base
whose `accept_response_` the requester overrides. Requests go out through the publish DPI entries
directly, not through `shuttle_publisher` — the public trio has no `corr_id` parameter, on purpose, and
that is exactly why `shuttle_publisher::reply` bypasses it too. Cancellation is explicit
(`cancel()`, or `revoke()` for frame and call together) because SV has no `weak_ptr`: a slot the caller merely forgot is invisible, so `prune_()` can only
drop cancelled calls, and replies for those are counted in `stale_responses()`.

### Mailbox is a subscriber plus a queue, not a new delivery mechanism

`Mailbox<T>` composes two existing capabilities: a subscriber identity via the ordinary
`detail::sub_typed` / `sub_raw` registration with a **fixed nonblocking entry**, and its own
`std::deque` + `weave::Event`. The broker gains no state and no exported symbols — hence the
header-only implementation. The entry must be nonblocking because the mailbox's callback only
copies into the queue, and it runs inside `publish_now`'s synchronous segment (publisher's stack);
a blocking mailbox callback would deadlock the publisher. The useful corollary: `publish_now`
fills a mailbox synchronously, so a request to a purely nonblocking peer completes with zero RTT.

Bounded mailboxes must pick `drop_oldest` / `drop_newest` / `reject` at construction;
`OverflowPolicy::block` is rejected because blocking the deliverer deadlocks the publisher.
`overflowed()` ("accepted by the queue, then dropped") and `Subscription::dropped()` ("never
delivered to this subscriber") are two different ledgers; `reject` reuses the normal `Failure`
channel rather than inventing a new one. Closing is idempotent (unsubscribe + wake waiters), and
the queue stays readable after `close()`. The SV mailbox (`shuttle_pkg::shuttle_mailbox`) is pure
SV over `shuttle_subscribe_nb` and weave's public SV pulse (`weave_pulse`: `fire()` /
`wait_pulse()` / `wait_pulse_for()`) — no new DPI entries; SV has no exceptions, so only
`drop_oldest` / `drop_newest` exist there, and every bound is femtoseconds (see the *SV waits and
SV time* section of [backends.md](backends.md)). A receive hands back one `shuttle_mailbox_item`
(encoded payload bytes + `shuttle_meta`), the SV mirror of `MailboxItem<T>`; the typed SV
counterpart is `shuttle_ref_mailbox #(T)`, whose receive hands back one `shuttle_ref_mailbox_item
#(T)` — the resolved handle plus the same metadata.

The mailbox is a timing primitive, not an RPC primitive: a single-responder exchange without a
correlation id can be built on it (and the demo shows exactly that), but `Requester` is its
*sibling*, not its user — the requester reuses the same subscription primitives directly and does
not include `mailbox.hpp`.

### Cross-language frames pass the payload by reverse pull

C++→SV delivery does not pass the payload as a DPI argument: the C++ side parks the encoded frame
in a process-level `FrameContext` (an RAII save/restore stack, nesting-safe), and the SV export
body pulls it with `shuttle_c_frame_len_()` + `shuttle_c_frame_payload_(b)` — the array is SV-owned, so one DPI call per frame and one `memcpy` on the C++ side. The trigger was VCS
2018.09's `svdpi.h` lacking `svCreateArray` — C++ cannot construct an open array — plus the
lifetime problem of caller-stack arguments. The safety premise is the single-active-process
contract: while the export executes, no other process can overwrite the parked frame. The full
protocol — import/export tables, byte layout, scope rules — is [backends.md](backends.md)'s
subject; the decision recorded here is only that the bridge depends on the port contract, never
the other way round.

### Delayed triggers name an edge, they never pass an event id

`SHUTTLE_TRIG_EDGE`'s `trig_name` is a weave edge *name*; the C++ side does
`weave::sv::Edge(name)` find-or-insert in weave's own name table, so both sides share one id.
Shuttle holds no event objects and offers no by-id restoration — the earlier
`shuttle_event` + `shuttle_c_event_*` + `SHUTTLE_TRIG_EVENT` shadow event system was deleted and
must not return: an id crossing DPI forces someone to own an "id → event" table, losing early
failure and single ownership. Waits go through `Edge::wait()` / `Pulse::wait()` rather than weave's private exports
(`weave_sv_wait_` and its siblings), and SV mirrors that with `weave_edge` / `weave_pulse`,
inheriting weave's suspension bookkeeping (cancellation injection, the wait
graph, and "no current task while suspended" — the last one is what makes the self-wait diagnosis
above sound). Edge semantics are edge, not latch: a `fire()` before the wait registers is lost (use
`after(weave::Event&)` for latching). VCS 2018.09 reserves `edge`, so the SV field is `edge_name_`.

The SV-side *producer* of that edge is a class, for one reason: `@(posedge vif_.clk)` is procedural
code and `always` exists only in module/interface scope, so a package or an agent cannot own one.
What the class carries is the expression alone, so the macro writes two of them: the generated
trigger extends `shuttle_trigger` directly, adds a count and the registration, and overrides
`wait_ready()` with `repeat (count_) @(posedge vif_.clk)`. There is no shared base class for the
family: a base would save the macro two lines and cost a public type nobody name-checks. The
generated interface wrapper (`uart_pos_watch`) holds the `virtual uart_if` once, and its
`after(n)` returns one of those triggers — so the count is neither a class parameter nor a member of
`shuttle_trigger`, one wrapper serves every count, and two calls are two triggers with their own
sticky flag and `fire()`. Polarity is the macro name (`shuttle_edge_watch_class` /
`shuttle_posedge_watch_class` / `shuttle_negedge_watch_class`, which write the wrapper and its
trigger class at package or file scope). Making the count a class parameter (`repeat (n)
@(...)` in an override) would make the number of classes grow with the number of distinct counts,
for nothing.

A package-level function cannot replace the class: SV has no structural polymorphism over interface
members, so `vif_.<signal>` must be written statically somewhere, and the only scope that knows both
the interface type and the signal is the user's own class (or the macro that writes it).

The consequence is that path's revocation boundary: the frame is settled at once and never
delivered, but the parked wait ends only when the edge arrives (a native `@` is invisible to
weave). `after_edge(weave_edge)` is the C++ side of the same signal and keeps `Edge::wait()`, so a
revocation cancels it where it stands — that is the reason the built-in edge kind stays on the C++
path, and the reason the two forms are not one.

### An SV-side condition is waited on demand, never pre-armed

Some conditions have no C++ twin: a handshake, a state machine, a `posedge` gated on a signal. The
obvious encodings all fail for a stated reason. An `always`-driven producer would be armed for the
whole run and cost one DPI crossing per edge whether anyone is waiting or not, and counting `n`
edges would mean `n` crossings plus a shared edge several frames contend for. Passing a generic CV
function pointer would carry the same cost onto every `after_edge` publish. Letting the C++
trigger lambda block in an exported SV task — the shape every built-in kind deliberately avoids —
only matters if the *wait* can be entered lazily. An interface signal's edge is the common case of
this, and the `*_watch_class` macros are its built-in form (previous chapter): the wrapper's
`after(n)` returns a trigger whose `wait_edge()` is one static `vif_.<signal>` expression, and there
is no producer.

So the condition is an object in SV (`SHUTTLE_TRIG_SV`), and its wait is entered **on demand, in
the frame's own delivery process**: `build_trigger` builds a lambda that calls
`shuttle_sv_trigger_wait_(id)`, and the export runs `shuttle_trigger::wait_release()` there. That is
sound because weave already gives every weave task its own SV process (`weave_sv_spawn_` forks into
`weave_task_main_`; every suspension goes through `weave_sv_wait_`), so a C++→SV export task parks
exactly this delivery unit while siblings keep running. The cost is one crossing per waiting frame
and nothing at all when nobody waits.

Composition is a `fork` of the user's `wait_ready()` beside the release latch, and the loser is
killed by `disable fork` from a private child process of that invocation. Naming the branches would
not work: a named block is one statement shared by every activation of the method, so one frame's
kill would end the arms of every other frame waiting on the same object and release them early. A
fork of its own keeps the kill local, and it also keeps it off the process's other children — the
timer service starts from the first process that arms a deadline.

`fire()` is kept strictly separate from `Publication::revoke()`. `fire()` means *the condition
holds*: the frame is delivered, later publishes with the same object skip the wait (sticky), and
nothing about revocation changes. Revocation means *do not deliver, settle it*: it settles the
target immediately and leaves the shared trigger armed for its siblings. One verb cannot stand for
both — merging them would either deliver revoked frames or silently cancel every sibling of a
cancelled frame.

What this buys, and what it costs: no pre-armed process, no missed pre-armed edge (the condition is
evaluated when the frame arrives, so a latch-free edge is not the model here), shareable by
handle, one wait per frame. In exchange, a native `@` in an override is a wait weave cannot see:
a revocation still settles the target at once and the frame is still never delivered (`dispatch`
re-checks the terminal state when the wait returns), but that delivery unit's SV process stays
parked until the condition holds or `fire()` lands. This is the revocation boundary the SV surface
already has with a bare `#delay`, and it is why the built-in kinds keep their weave-visible waits
(`weave::sleep`, `pub_wait`, `Edge::wait()`) instead of moving onto this path.

### A manual release races the condition, it does not cancel it

The C++ answer to the same question — "start these frames now, condition or not" — is a `Gate`:
one `weave::Event` latch and `after_any({cond, after(latch)})`, with `fire()` = set the latch.
Sticky, broadcast and idempotent are then properties of the latch rather than rules the code
restates, the delivery unit still suspends on an `Event` (so a revocation interrupts it in one hop
and nothing is swallowed), and the whole thing is a header of twenty lines with no broker state,
no backend change and no new DPI entry.

The two alternatives fail for separate reasons. Baking `fire()` into `Trigger` would put every
condition behind a construction-time racer chain, which changes what `after(d)` does (one shared
sleep instead of a sleep per waiting unit), and it would have to turn `after(Pulse&)` /
`after(sv::Edge&)` into latches — which breaks their "an edge that happens before the wait is
lost" contract. Making `fire()` cancel the condition task is not just a cost
question: a cancellation is the *revocation* signal inside a delivery unit, so `wait()` would have
to swallow either the fire or the frame's own cancellation, and the two are the same
`weave::CancelledError` with no public discriminator. weave's rule is that cancellation is never
swallowed — a task that swallows it finishes DONE and breaks `TaskGroup` / `wait_for` judgement —
and `Task::await()` awaits a child's done event with the *waiter's* abort leg only, so cancelling a
wrapper leaves the racers of an `after_all` / `after_any` operand running.

The cost is stated rather than hidden: the condition lives as long as the `Gate`, not as long as
the frames, so revoking every frame of a gate does not retire a condition that never settles. That
is the lifetime a bare `after(10_ms)` frame already has once its frame is revoked, now shared by
every publisher holding the gate.

### Inheritance is delegated level by level, never flattened at the leaves

`SHUTTLE_REFLECT_DERIVED(Derived, Base, own_fields...)` registers `Derived` by encoding the base
subobject through `Codec<Base>` instead of repeating the inherited field names; the SV twin is
`` `shuttle_base(Base) `` inside the derived class's three-piece block. Both produce the same byte
layout as listing every field flat at the leaf — the base encoding first, then the own fields —
because the C++ base subobject is laid out before the derived members and the codec emits fields
in declaration order. The delegation form is the one to write: at depth *n* a flat listing repeats
the inherited names *n* times, and a base field added at level *k* edits every descendant. With
delegation each level names its direct base once, so a chain composes and a base change touches
only the base's own registration. Byte-layout compatibility is what makes the two forms
interchangeable: a leaf registered flat and a leaf registered by delegation decode each other, and
existing frames need no migration.

Constraints follow from the mechanism, not from taste: exactly one public base per level (the
encode side passes `Derived` where `Base` is expected, decode assigns through
`static_cast<Base&>`); `Codec<Base>` must already be registered when the derived registration is
seen; and a pure pass-through level that contributes no field of its own needs a hand-written
`Codec` specialization, because the field macro cannot expand to nothing. On the SV side the
unpack leg of `` `shuttle_base `` copies the derived handle into a base-typed local first: VCS
2018.09 rejects a derived handle for a `ref` formal (`Error-[IRPC]`), and the copy is safe because
the generated entry points have already constructed the object the handle refers to.

### Object references cross the boundary as an internal id

The user guide states the motivation: a class carrying a queue, a nested handle or an
interface cannot be a value payload, and widening the codec subset is not an option — a handle
breaks value semantics, and `chandle` cannot enter `{>>{...}}` at all. The sanctioned indirection is `sv/shuttle_ref.svh`: the object stays in an SV-side table, the frame
carries a 4-byte reference, and its type tag is `$typename(T)`. Nothing in the broker learns about
it — serial, concurrent, now, triggers, retained replays and cross-language routing apply to the
reference frame unchanged, and a C++ peer that only routes it back sees one big-endian u32.
The SV side encodes that u32 through `shuttle_u32` (`pack_obj` / `unpack_into`), the same codec a
reflected `logic [31:0]` field uses, so there is one byte layout, not two.

The user-facing surface deliberately keeps the shapes the value path already has, so the table
never appears in user code:

| Reference path | Value path it mirrors |
|---|---|
| `shuttle_ref_publisher #(T)::publish_now/serial/concurrent(obj, trig)` | `shuttle_publisher #(T)::publish_*` |
| `set_retained(bit)` | the same |
| `shuttle_ref_mailbox #(T)::new(topic[, capacity, overflow])`, `try_recv`/`recv`/`size`/`close` | `shuttle_mailbox` |
| `shuttle_ref_mailbox_item #(T)` (`value` = handle, `meta`) | `shuttle_mailbox_item` / `MailboxItem<T>` |
| `shuttle_ref_subscription #(T)::blocking/with_cleanup/nonblocking(topic, sink)` | `shuttle_subscribe` / `shuttle_subscribe_with_cleanup` / `shuttle_subscribe_nb` |
| `shuttle_ref_sink #(T)::invoke_ref(value, meta)` (task) | `shuttle_sink::invoke` (unpacked for you) |
| `shuttle_ref_sink_nb #(T)::invoke_ref_nb(value, meta)` (function) | `shuttle_sink_nb::invoke_nb` |
| `shuttle_ref_cleanup_sink #(T)::cleanup_ref(value, meta)` (function) | `shuttle_cleanup_sink::cleanup` |
| `shuttle_ref_msg #(T)::unpack(payload)` inside an untyped sink | `T::unpack(payload)` |
| `typedef shuttle_ref_codec #(T) MyLink;` + `` `shuttle_field(obj, MyLink) `` | a codec for a declared field (nested, vector, enum) |

The entry kind fixes the sink kind, exactly as it does on the value path: `::blocking` takes a
`shuttle_ref_sink #(T)` whose `invoke_ref` is a task and may consume simulation time (it runs inside
the topic's background delivery task, on the serial chain), `::nonblocking` takes a
`shuttle_ref_sink_nb #(T)` whose `invoke_ref_nb` is a function and must not suspend (it is invoked
inline, also by `publish_now`). The method names differ, so one class may implement both and hold
one entry of each kind. Resolving the handle itself never costs time.

`::with_cleanup` is the ref twin of `shuttle_subscribe_with_cleanup`: the same blocking entry, plus
the hook the registration carries. It takes a `shuttle_ref_cleanup_sink #(T)` — a
`shuttle_ref_sink #(T)` that also declares `cleanup_ref` — so the receiver and the hook stay one
object, and the hook is handed the resolved handle, the same one `invoke_ref` got. As on the value
path, every target is revocable and the hook only says where the cleanup of a revoked frame runs;
there is no nonblocking twin.

The `_ref` spelling is not decoration: a bare `invoke` / `invoke_nb` / `cleanup` would collide with
`shuttle_sink` / `shuttle_sink_nb` / `shuttle_cleanup_sink` in any class that consumes value frames
and reference frames at once, and SV has no overloading to separate them by parameter type.

SV has no overloading, so one class cannot implement `shuttle_ref_sink #(A)` and
`shuttle_ref_sink #(B)`: both declare `invoke_ref`, and the compiler rejects the second as already
declared (the same holds for two `shuttle_ref_sink_nb`, which both declare `invoke_ref_nb`). A
receiver that takes several reference types implements the untyped
`shuttle_sink_nb::invoke_nb(payload, meta)` (or the blocking `shuttle_sink::invoke`) once and
resolves each arm with `shuttle_ref_msg #(T)::unpack(payload)` — one line per type, and
`meta.type_tag` picks the arm exactly as it picks a message type on the value path. A type
hierarchy keeps the typed shape instead: implement one `shuttle_ref_sink #(Base)` (or its `_nb`
flavour) and `$cast` down inside `invoke_ref` (the encoded tag is then the base's name, so a
subscriber filtering on a
derived name does not match). A queue-shaped receiver needs no adapter at all: one
`shuttle_ref_mailbox #(T)` per type, drained by one service loop.

There is no reference flavour of `shuttle_requester` / `shuttle_serve` / `shuttle_mailbox`, and
none is needed: request/response carries any reflected message, and a message may carry an object
next to its data. The codec is the whole mechanism — declare the field with `shuttle_ref_codec`
(through a typedef, because `` `shuttle_field `` takes a codec name) and the request, the reply,
the retained frame or the mailbox entry hold a reference instead of a copy:

```systemverilog
typedef shuttle_ref_codec #(FObj) FObj_link;
class AskObj;
  FObj         obj;          // 4 bytes in the encoding
  logic [31:0] mode;
  `shuttle_reflect_begin(AskObj)
    `shuttle_field(obj, FObj_link)
    `shuttle_field(mode, shuttle_u32)
  `shuttle_reflect_end
endclass
shuttle_requester #(AskObj, RspVal) rq = new ("svc.ask", "svc.rsp");  // unchanged
```

The two forms share one table and one encoding, so an object can enter through a reference frame,
leave inside a value frame, and still resolve to the same handle on the far side.

Four constraints follow from the reference being a table index:

- `T` must be the *same* class type on every side that names it (declare it in a package or in a
  file both sides include): the table and the tag are per-`#(T)` specialization, and no runtime
  registration step exists. Because the tag is `$typename(T)`, a package-scope class tags its
  frames `pkg::T` — a C++ mirror reflects that exact spelling with a single `std::uint32_t` field.
- ids are allocated monotonically and never reused, so a stale reference is a loud error line at
  delivery and never a silent alias onto a newer object; the mailbox keeps such frames out of the
  queue and counts them in `unresolved()`.
- the table holds a strong reference, so the publisher calls `free(obj)` (or `clear()`) only
  after every in-flight and retained frame carrying that reference has been consumed. Retained
  frames re-resolve at replay time — which is what makes a post-publish mutation visible to a late
  subscriber, and also what turns an early free into a loud failure instead of a dangling read.
- the same object published twice keeps one reference, so a hot publisher does not grow the table
  per frame; growth follows distinct objects, and `free` is the only way it shrinks.

The mechanism is pure SV — no DPI entry, no broker state — because only the owning side resolves;
the other side treats the reference as data. It is not a second messaging path: the frame still
runs through the broker with the broker's counters, ordering and completion semantics, and the
reference only decides what the payload's number means. Packaging a whole object graph this way is
deliberate user-level composition, in the same spirit as `Mailbox` / `Requester`.

### `Meta` strings are views, and `pubs` holds only external publishes

`Meta::topic_name` / `Meta::type_tag` are `std::string_view`s into storage the broker already
owns and never moves (the `topics` key and `Binding::tag`), so building a frame costs no header
allocation and copying `Meta` is two (pointer, length) pairs. They are not NUL-terminated:
DPI export tables need `const char*`, so `src/backend/svdpi/bridge.cpp` materializes
`std::string` only on the SV delivery path; pure C++ usage is unaffected. Users write `meta.topic_name == "dev.tx"` and `std::string s{meta.topic_name}`
— copy-initialization `std::string s = meta.topic_name;` does not compile (the `string_view` →
`string` constructor is explicit). The price is ABI: `Meta` can no longer be aggregate-initialized
from strings by user code, and old binaries must be recompiled against a new `libshuttle.so`.

The `pubs` table registers only *external* (SV) publishes, because an SV handle knows just a
`pub_id` and must resolve it back to `PubState`; C++ `Publication`s hold their state and inserting
every frame would grow `pubs` without bound. It grows monotonically (`pub_id` is never reused);
long-running SV-side high-frequency regressions still need a periodic cleanup policy.

### Handle lifetimes

`Publication` is a copyable `shared_ptr<Impl>`. `Subscription` is a `shared_ptr<Impl>` whose
*last* destruction unsubscribes (`Impl::~Impl` → `Broker::remove_sub`); `unsubscribe()` is
idempotent. The SV `shuttle_subscription` is an id pair plus an `active_` flag, does not unsubscribe on
destruction (SV has no deterministic destruction), and the SV `shuttle_publication` mirrors
`Publication`'s methods over `pub_id`. "Unsubscribe takes effect immediately" means both: later
frames no longer select the subscriber, and already-snapshotted frames skip it as retired.

## Diagnostics: one simlog logger per module

Every diagnostic line the broker writes goes through the simlog library, never through `printf` /
`std::cout` and never through a hand-rolled sink. The line has to carry the simulation-time stamp
that the rest of the trace uses, so a broker line and a `weave.task` line can be ordered by eye;
under svdpi there is a harder reason — a DPI library's own `printf` never reaches `simv -l` —
which is a host-process property covered in [backends.md](backends.md).

Modularity follows weave's scheme (`src/core/trace.hpp` over there): a function-local static per
module, every name under the `shuttle.` prefix so `SIMLOG_LEVEL` addresses the tree as a whole or
narrows to one module. All eight accessors are declared in one place,
`include/shuttle/detail/trace.hpp` — installed, because `Mailbox` and `Requester` live entirely in
installed headers and the core must not keep a second copy of the name tree; `detail/` is not API.
The SV package's accessors are in `sv/shuttle_trace.svh` and cover the modules that exist in SV —
`trace_pub_()`, `trace_sub_()`, `trace_trigger_()`, `trace_mailbox_()`, `trace_requester_()`;
`shuttle.broker`, `shuttle.dispatch` and `shuttle.svdpi` are C++-only, and no name is defined
twice.

| Logger | Covers |
| --- | --- |
| `shuttle.broker` | type binding, single-target delivery, retained replay |
| `shuttle.sub` | subscription lifecycle from both halves: registration, unsubscription, deliveries that arrive after unsubscribe |
| `shuttle.dispatch` | publish scheduling: units, chain-tail handoffs, completion, recorded failures, timed waits |
| `shuttle.pub` | the publish entry points and `Publication::wait`; SV: accepted frames, rejected `publish_now`, retained toggle |
| `shuttle.trigger` | `after_any` races; SV: a trigger built from a dead edge |
| `shuttle.svdpi` | the external facade (`ext_*` / `pub_*`), i.e. the SV side of the same operations |
| `shuttle.mailbox` | queue overflow, receive timeouts, close — both halves |
| `shuttle.requester` | calls going out, reply demultiplexing, stale replies, cancelled calls, responders — both halves |

A module is a module regardless of the language it is written in: simlog keeps one native logger
per name, so `new ("shuttle.pub")` in `sv/shuttle_trace.svh` and `simlog::get("shuttle.pub")` in
`src/publication.cpp` hand back the same logger, and an SV publisher's line interleaves with the
C++ entry point's in simulation order. A `SIMLOG_LEVEL` rule therefore narrows both halves at
once. The SV accessors mirror the C++ ones name for name, and `shuttle.sub` has writers on both
sides: `Broker::register_sub` / `remove_sub` report a registration once, spelling the half in the
handle (`sv sid 3` vs `cpp sub 2`), and the retired deliveries are logged by whoever knows the
terminal state (`Subscriber::removed` in C++, the registry's `retired_` set in SV).

```bash
SIMLOG_LEVEL='shuttle*=debug'              # lifecycle and failure diagnosis
SIMLOG_LEVEL='shuttle.dispatch=trace'      # one module in full detail, everything else at info
SIMLOG_LEVEL='shuttle.sub=trace'           # subscription lifecycle, both languages
```

One voice per event: a failure is reported once, by the module that owns the failed path, at
`error` level — a failed `wait_done`, a rejected `publish_serial`, an invalid `subscribe`, a
subscription that reached an entry the frame cannot use. Nothing prints `$error` on top of it,
and the silent paths log at `debug`: `publish_now` under the reject policy, a responder whose
request topic already equals its response topic. The same rule binds the two halves together: an
SV subscribe is reported by `shuttle_register_` (`shuttle.sub`, `error`), so `ext_sub`'s catch
block in `src/backend/svdpi/facade.cpp` only hands the reason to the last-error channel and adds
no line; the successful registration is reported by the broker's `register_sub` (which spells it
`sv sid N`) and `unsubscribe()` stays quiet in favour of `Broker::remove_sub`. Test pass markers
are not diagnostics and stay `$display`.

Level convention is weave's: `debug` for the lifecycle and failure-diagnosis events you want when
a run hangs or fails, `trace` for the hot bookkeeping paths (per-frame delivery, chain handoffs,
retained replay, reply routing), `error` for a failure the caller would otherwise swallow. `error`
and above outrank the default `info`, so a failing run prints its reason unasked — and since no
diagnostic uses `$error` any more, `tests/run-eda.sh` fails a run whose log carries an `[error]`
line, which keeps the defect as loud as the simulator's own error count made it. `$fatal` stays
where the run cannot continue at all: a codec frame whose string length exceeds the buffer (a
corrupt payload aborts the decode instead of reading past it). spdlog checks the level before
formatting, so a disabled C++ line costs one level check and no allocation. simlog is not a
backend API, so `src/backend/backend.hpp` stays the only backend door.

## The SV package spells its private half with a trailing underscore

SV has no visibility modifiers worth the name: a `local` member still shows up in a derived class and
in a package-wide reference, and the DPI boundary erases even that — the C++ side matches symbols
by name alone. So the SV half follows the convention weave already settled (`weave_pkg.sv`):
anything that is not part of the public surface ends in one underscore — class data members,
package-level functions, tasks, classes, variables, typedefs, and the DPI symbols on both sides.
The payoff is mechanical: a reader of user code can tell at a glance whether a name is theirs to
touch, an import/export needs no `c_name` mapping because the two declarations spell the same
symbol, and a rename that forgets one half fails to link instead of silently binding to the wrong
entry. What stays unsuffixed is what the user guide shows: `shuttle_meta`'s fields, the `SHUTTLE_*`
localparams, the interface method names (`invoke`, `invoke_nb`, `cleanup`), and the public class
methods — including `shuttle_ref_msg::unpack()`.

## Layering of the public surface

Dependencies point downwards; `shuttle.hpp` is the umbrella and defines what is public:

```
shuttle/types.hpp        Capability / NowPolicy / OverflowPolicy
shuttle/exception.hpp    ShuttleError → PublishError / CapabilityError / TypeMismatchError /
                         TopicPatternError / DecodeError / MailboxClosed / MailboxOverflowError
shuttle/meta.hpp         Meta{topic_name, topic_seq, type_tag, stamp, corr_id}
shuttle/codec.hpp        Writer / Reader (big-endian) + SHUTTLE_REFLECT / SHUTTLE_REFLECT_DERIVED
shuttle/trigger.hpp      Trigger + after/after_all/after_any factories
shuttle/gate.hpp         Gate — manual release raced with a Trigger (header-only)
shuttle/publication.hpp  Publication (handle over shared Impl)
shuttle/subscription.hpp subscribe<T> / subscribe_bytes / Subscription (pulls detail/abi.hpp)
shuttle/publisher.hpp    Publisher<T> (pub_* ABI visible here; pulls detail/abi.hpp)
shuttle/mailbox.hpp      Mailbox<T> — header-only, no broker state
shuttle/requester.hpp    Requester / Call / serve — header-only, no broker state
shuttle/broker.hpp       read-only introspection (shuttle::broker::topic_info …)
shuttle.hpp              umbrella
```

The installed `include/shuttle/detail/` carries `abi.hpp` (the stable second layer the templates
need), `trace.hpp` (the simlog module loggers), and `wait.hpp` (`detail::wait_wake`, shared by the
three event-or-timeout races in mailbox / requester / `Publication::wait`). Notably it does *not*
carry the reflection support: `SHUTTLE_REFLECT` / `SHUTTLE_REFLECT_DERIVED` are macros in
`codec.hpp`.
`xmake.lua`'s header glob must stay `include/(shuttle/**.hpp)`: a narrower glob silently drops
`detail/abi.hpp` from installed packages and user code including `publisher.hpp` fails to compile.

## Scope

Shuttle provides typed publish-subscribe delivery scheduling inside a simulation process, in C++,
in SystemVerilog, and across the DPI boundary. Deliberately not provided:

- RPC pairing in the base model (the request-response sugar of the mailbox/requester sections is
  a composition, and request/reply topics are a convention, not broker knowledge);
- cross-machine communication, persistence and replay;
- a UVM adaptation layer;
- backpressure for plain subscriptions (`SubOptions::max_pending` / `OverflowPolicy` are honored
  only by `Mailbox`);
- shuttle's own clock — simulation time is weave's (`weave::now()`), and there is deliberately no
  `shuttle::now_fs()`-style forwarding wrapper (one existed, and was removed).

Known limitations: an SV-side error line does not propagate back to C++ (a protocol consequence; a
strict error channel would extend `dispatch`'s return value); cross-language payloads are
value-semantics with a declared-field subset — no variants, pointers, references or handles in the
encoding, so an object graph crosses as internal object ids (see above), never as a payload;
`TopicInfo::deferred` (topic-cumulative) and `Publication::deferred()` (per-frame) share a name
across two granularities.

## Design philosophy for large language models

Shuttle assumes an LLM knows pub-sub messaging and asyncio-style scheduling, but not EDA
simulation semantics; the framework's job is to make the simulation-specific part — which
callbacks may consume simulation time, and what "delivery order" can mean when there is exactly
one CPU — explicit and countable. Generalisation to reach: *never* introduce a second
communication mechanism when a composition of entry capability + queue + topic convention
expresses the need; *never* let a terminal state exist that is not visible in the counters; and
*never* add broker state for a header-only component. Every past violation of these three grew a
shadow system (a parallel event table, a backend-specific terminal state, a duplicate clock) that
later had to be deleted.
