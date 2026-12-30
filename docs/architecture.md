# shuttle architecture

This page explains why shuttle is designed the way it is. Behavior, terminology and API signatures
belong to the other pages.

## The model everything derives from

The [execution model](concepts.md#the-execution-model), blocking points, and waiting rules are
defined in Concepts and are not repeated here. The architecture adds one premise of its own:

**publishing is a snapshot plus a scheduled handoff**. A publish call fixes the payload and target
set at that instant (an immutable *frame*), and hands each target's frame to a callback entry whose
capability was fixed at registration. Nothing about a frame changes after the call. Broker state is
plain data, and no other process can run between two operations with no blocking point, so broker
state needs no locks and all background work is weave tasks.

## Boundaries and contracts

```mermaid
%%{init: {"flowchart": {"nodeSpacing": 18, "rankSpacing": 28, "padding": 8, "diagramPadding": 6}}}%%
flowchart TB
  cpp["C++<br/>Publisher · subscribe"]
  sv["SystemVerilog<br/>shuttle_publisher<br/>shuttle_subscriber"]

  cppapi["C++ API<br/>publish · subscribe<br/>codec · reflection"]
  svpkg["SV package<br/>publish · subscribe<br/>codec · reflection"]
  broker["broker core (C++)<br/>topics · type binding<br/>scheduling · counters"]
  xlang["xlang<br/>broker facade<br/>sv bridge · DPI"]
  weave["weave<br/>time · tasks · events<br/>single active process"]

  cpp --> cppapi
  sv --> svpkg
  cppapi --> broker
  svpkg <-->|DPI| xlang
  xlang <-->|publish / dispatch·revoke| broker
  cppapi --> weave
  broker --> weave
  svpkg --> weave
  xlang --> weave

  classDef user fill:#dbeafe,stroke:#1d4ed8,stroke-width:1px,color:#0f172a
  classDef core fill:#fee2e2,stroke:#b91c1c,stroke-width:1px,color:#0f172a
  classDef external fill:#ede9fe,stroke:#6d28d9,stroke-width:1px,color:#0f172a
  classDef framework fill:#dcfce7,stroke:#15803d,stroke-width:1px,color:#0f172a
  classDef runtime fill:#e5e7eb,stroke:#4b5563,stroke-width:1px,color:#111827
  class cpp,sv user
  class broker core
  class xlang external
  class cppapi,svpkg framework
  class weave runtime
```

Colour key: blue — user side; red — broker core; purple — external language interface; green — language-facing API layer (C++ API and SV package); grey — external runtime dependency (weave).

- The broker core knows nothing about DPI, SystemVerilog or SystemC; it reaches another language
  only through the `detail::xlang::Language` table in `src/xlang/xlang.hpp`, stored per
  external subscriber (plus the shared `FrameScope` / `frame_revoked()` in
  `src/xlang/xlang.cpp`). Broker-side orchestration of external calls is shared in
  `src/xlang/broker_facade.hpp/.cpp`; that facade may see broker internals, while each language
  directory holds only its bridge, FFI, registry and transport. Shuttle has no simulation backend
  of its own — weave supplies time, tasks and events, and its `svdpi` / `systemc` backend switch
  never reaches shuttle. Time is not in the port: all timestamps and timeouts read `weave::now()`
  directly.
- External language directories never include each other and there are no `SHUTTLE_BACKEND_*`
  macros. `xmake.lua` has two build selectors: `backend` configures weave and simlog, and
  `xlang` chooses which external language interfaces are compiled (`auto` enables `sv` for
  `backend=svdpi` and nothing for `backend=systemc`; `systemc` always builds no external
  interface). Each external subscriber carries its language table, so several enabled interfaces
  (SV today, Python later) coexist and exchange frames through broker topics; shared broker-side
  orchestration stays in one facade instead of being copied into each language directory.
- `include/shuttle/detail/interface.hpp` declares the entries and codec traits that public templates
  need; it is installed because those templates compile in the user's translation unit.
- `mailbox.hpp` and `requester.hpp` are header-only components with no broker state: they compose
  existing registration primitives and own their state themselves.

## Key design decisions

### One registration = one subscriber = one entry

The entry a subscriber runs through is fixed by the registration call, with no runtime entry
parameter and no probing a class to register both. The entry is a property of the registration,
visible at the call site; hiding it in a runtime argument or a class capability would desynchronise
behaviour between languages. A subscriber that needs both entries registers twice.

### Blocking vs nonblocking describes the callback, not the publish call

The label says whether the callback may reach a weave blocking point: a blocking callback may
suspend its delivery task at one, while a nonblocking callback must contain none. It does not
describe how the publish call behaves; the publish flavor decides where and when callbacks run.
`weave::sleep(0)` advances no simulation time but is still a blocking point, so a nonblocking
callback cannot call it. Thus `publish_now`'s synchronous segment invokes only nonblocking entries,
on the publisher's stack; with the default `defer` policy blocking targets still run, on the
background chain after the call returns. The hard constraint is DPI: an export task cannot run
inside an import function call chain, so the broker partitions targets by capability before the
synchronous loop. For nonblocking targets `skip` and `defer` are indistinguishable.

### The serial chain hands off the tail at publish or trigger time

`publish_serial` and `publish_now(defer)` share one FIFO chain per topic; `publish_ordered`
applies the same rule on one chain per (topic, subscriber), so subscribers run in parallel while
each one's consecutive frames stay FIFO. Immediate frames enqueue inside the publish call, delayed
frames when their trigger fires, and `publish_unordered` joins no chain. Chains never mix or
promise cross-flavor ordering.

The tail handoff is non-commutative and must happen inside one segment with no blocking point: each
frame captures the link it queues behind and installs itself as the new tail. Reading the chain at
completion time was the original bug — a concurrent publish replaces the tail, the release this
frame owed is lost, and every later frame on that topic blocks forever, visible only as frozen
simulation time. The release is the delivery unit's terminal task state, not a statement at the end
of its body, so failure or cancellation still releases the chain.

Delayed frames must not hold the tail at publish time: an `after(Event)` wait is unbounded, so they
would pin every later frame on the topic and can deadlock waiting for a condition only a later
frame on that same topic satisfies. Holding the tail's price is head-of-line blocking within the
chain; `publish_ordered` is the escape hatch that keeps per-subscriber FIFO and drops only
cross-subscriber ordering.

The tail holds the delivery task handle, which is both the release signal and the identity the
self-wait check compares. Waiting on the task rather than a private event adds the predecessor's
outcome as a hazard: awaiting a failed or cancelled task rethrows, while the next frame still owes
its delivery. Chain waiting therefore treats the link as ordering only and lets each frame deliver
and settle on its own.

### Unordered is the absence of a chain

`publish_unordered` takes the same snapshot and gives every target its own delivery unit, but no
unit joins a chain or records a dependency; overlap and arbitrary completion follow from that
absence. A delayed trigger gates only that unit's start. The point is that independent callbacks
and order-free delivery must not let one slow subscriber serialize the rest.

### Self-waiting is diagnosed at the wait site, not the enqueue site

Publishing to the same topic inside a callback and then waiting on the new frame deadlocks under
any FIFO design: the inner frame queues behind the frame whose callback is waiting. The diagnosis
uses the chain links' delivery tasks and ends the run via `weave::fatal` before the first blocking
point at the wait site.

It cannot happen at enqueue time: publishing to one's own topic without waiting (relaying) is
legal, and the tail really is held by the current callback's task. A fatal rather than an exception
because the frame has no result to return and a `catch` would only turn the diagnosis into a silent
hang. A cycle between two unrelated tasks remains undiagnosed: chain ownership proves only waiting
on oneself.

### Batch waits are snapshots, and they never exclude the caller

Batch waits use the same in-flight snapshot as bulk revocation: they wait for that copy and are
completion barriers, not failure aggregators. A revoked frame still satisfies the wait because
revocation changes the outcome, not whether the frame finished.

The snapshot rule has an unavoidable consequence: `wait_all()` inside a delivery callback includes
the frame being delivered, and `wait_topic(pattern)` does so whenever the pattern matches that
frame. That frame cannot finish until the callback returns. The impossible call is made fatal
rather than silently excluding the caller's frame: an "all" that omits the frame under the caller's
feet is no longer all, and catching it would again hide a hang. A callback may wait for an
unrelated topic. The check reads both sources of a frame on a task's stack: live delivery units and
the synchronous segment of `publish_now`, which has no unit. A global delivery stack was rejected
because callbacks park at blocking points, so it would attribute frames to tasks that are no longer
delivering them and false-positive on unrelated waits.

### Quiescence is a loop over snapshots, not a bigger snapshot

A single snapshot cannot define quiescence: a frame published while the caller is parked is not
in it and would still be running on return. Each pass therefore takes a fresh snapshot and waits
for it, stopping only when a pass sees an empty matching set; with no blocking point between that
observation and the return, no change event or generation counter is needed.

Self-wait diagnosis is the batch-wait one: quiescing the calling frame's own topic or all topics
is fatal before the first blocking point, while quiescing an unrelated topic is allowed. A system
that keeps publishing can keep untimed quiescence waiting forever; that is the intended meaning.

### Unsubscribe takes effect immediately; in-flight deliveries retire

A snapshot fixes who was selected, not who will be called. Unsubscribing between snapshot and
callback must not invoke the callback, but the frame still has to account for the target: both
language sides record the `retired` terminal state (counted in `dropped`, never `delivered`, no
`Failure`). C++ sets a flag on the subscriber because the snapshot holds a shared pointer that
would otherwise keep it callable; SV's registry removes its entry and tells the broker the delivery
retired. The two sources cannot replace each other: each side knows only its own unsubscriptions,
and pushing the decision across the boundary would need cross-language in-flight reference counts
and callbacks running after `unsubscribe()` returned.

### Revocation is a decision taken while the frame is in flight

Unsubscribing targets a subscriber; revoking targets a frame. They are orthogonal: a revoked frame
still counts an unsubscribed target as `retired`. Revocation is not a new delivery path but a
second terminal-state source, so it reuses the same accounting.

The target is the accounting unit, but revocation acts on the delivery unit. `ordered` and
`unordered` have one unit per target; `serial` and the deferred half of `publish_now` have one task
for the whole frame. Cancelling that task cancels the frame, not just the current target. So each
target slot records whether it is active, whether revocation arrived while it was active, and how
it ended. A target that had not started settles immediately as `revoked`; a target active in its
callback is left to observe cancellation, and later targets never start and settle `revoked`.
Settlement records which terminal state was established first, not what happened to the code, so a
target inside a shield, a foreign region or a nonblocking entry settles `revoked` even without
weave interrupting it.

The cleanup hook exists because `Task::cancel` is cooperative: it stops a callback only at a
blocking point and cannot undo what the callback already did. The hook runs before the cancel — it
is the place to repair that frame's residue, and running after the cancel would race the code it
is repairing. The hook is a property of the registration, passed at subscribe time, so it is
statically known, one-shot and visible in the subscriber type. It runs only for targets active at
revocation: unattempted targets have nothing to clean, and returned targets already cleaned. Only
blocking entries can carry one, because only they have an in-weave blocking point where
cancellation lands; a nonblocking callback cannot be interrupted in place, so a hook would run
against a callback that keeps running.

C++ reuses the same registration on the responder side: a responder is a plain callable and may
block, so cleanup routes through the same blocking registration. SV has no responder interface:
a callback registers an ordinary sink and answers with `reply`, which echoes the correlation id;
the hook travels through that registration, with no adapter deciding when a service is finished.

A revocation can also reach SV waits because the waits SV code sleeps in are the framework's:
`shuttle_c_wait_pub_` parks through a cancellable `Event::wait()` leaf wait, so cancelling the
delivery unit cancels that wait and the callback is interrupted at its next in-weave blocking
point. Out-of-weave blocking is not interruptible, and revocation waits for its return. The frame's
revoked flag is published per delivery task rather than per process because several blocking
entries can be parked at once and resume in scheduler order; a single slot would give one callback
another frame's flag. This is not a terminal-state channel for external languages; `retired` remains the only
terminal state an external interface reports.

Bulk revocation needs an in-flight publication registry, filled at publish and erased at
completion; the bulk call snapshots it before revoking because a cleanup hook may publish or
complete frames and invalidate a live iteration. Both bulk forms return only how many frames this
call newly moved into revoking. The deferred half of `publish_now` is a real background
publication, so its handle's revocation forwards there and its counts merge back on completion; a
request is a publication plus a response subscription, so the explicit request-handle verb revokes
the frame and closes the response side.

### Revocation only interrupts at an in-weave blocking point

This follows from cooperative cancellation in the execution model; it is not a broker limitation.
The design consequence is that revocation stays an accounting decision rather than a delivery
path: the outcome stays countable, and a target reached before finishing is never reported
`delivered`.

### The target set is name ∩ type, fixed at snapshot; type mismatch is not a target

Target selection happens once at the publish call, intersecting name pattern, subscription tag
and frame tag, so delivery never rechecks the tag; a type-disjoint subscriber was never a target
and appears in no counter. Mis-typed tags are caught earlier as a type-mismatch error at
subscription and at first bind; without those checks a wrong tag would silently exclude a
subscriber depending on registration order. A typed callback adapter still rejects a raw byte
frame hitting a typed subscriber rather than bit-casting it.

An empty internal tag matches every type under the name; that is how byte subscriptions register.
It is internal: no user-facing entry lets a caller spell it empty, and the wildcard is spelled
`"*"` on the DPI boundary. A value-typed entry derives its tag from the type, and a type has one
tag; a conflict is fatal. An unregistered type falls back to its declared type name so SV-internal
delivery works, and a type crossing the C++ boundary registers a portable tag. The resolved tag is
never empty: otherwise "forgot the tag" and "want every type" would be the same expression, and
the mistake would surface far away as a mis-decoded payload. A byte subscriber is a serialized view
requiring a codec; a type without one still reaches typed C++ subscribers, but delivery to a byte
or SV subscriber is a counted failure rather than a silent skip.

### Exactly one completion advance point

`finished` advances per target in one settlement function, which first records the terminal
state; every path goes through it: delivery, retired skip, callback exception, unit-level failure
including unattempted targets. No branch sets `finished` to `target_count` wholesale at unit end,
because that would make `done` true before every target was accounted. The one bulk advance is the
deferred half of `publish_now`, whose targets never get their own slot. Completion hooks run
before the done event is signalled, so a waiter never sees the intermediate state; a publish with
zero targets completes immediately. Single-point settlement is what makes double settlement
impossible and keeps counters consistent across the four scheduling flavors; states decided before
a target gets a slot — policy skip and the deferred marker — are counted at partition time.

### Wildcards belong to subscription patterns only

Publish-side validation matters because routing is string comparison: allowing a pattern as a
publish name would create a phantom topic with its own sequence and binding and fan out only to
coincidentally matching names, looking like a subtree broadcast while real children receive
nothing; tag compatibility checks skip wildcard subscribers, so the misuse would not surface
either. Subscription-side validation matters because the matcher accepts the rest after `>` (so an
interior `>` silently degenerates) and `*` is not a prefix wildcard; both would register
successfully and never receive. Read-only queries do not validate an unknown name, and name
validation precedes policy decisions so the same illegal name does not change its error with
policy.

### `topic_name` and `topic_seq` are two orthogonal axes, and the publisher cannot see its own seq

The name identifies the channel shared by all frames of a topic; the sequence identifies which
frame on that channel, counted per topic. Together they identify a frame within a broker lifetime.
Neither can go: a global sequence would make gaps on one topic meaningless; name alone cannot
distinguish frames and counters are per topic; the name itself is needed because wildcard
subscribers must learn the concrete source, and the topic table is keyed by it. The publisher
cannot see its own frame's sequence, which is why it can never serve as a request-response
correlation id. The field names carry their scope prefix because a bare `seq` was once misread as
global.

### `publish_now` has a reentrancy bound

Callbacks run on the publisher's stack, so a subscriber publishing again via `publish_now` recurses
instead of suspending; two mutually publishing subscribers would overflow the stack with no
diagnosis. A depth counter turns the cycle into a publish error. The bound is a diagnostic ceiling,
not a policy: legitimate request → responder → reply nesting is shallow.

### Responses travel on `publish_now`; blocking entries are never reply targets

Replies use `publish_now` with the skip policy, never the serial chain. With a nonblocking
responder and a send-now request, the whole round trip runs on the requester's stack: the reply is
already in the handle when the call returns, zero RTT and no simulation time.

Skip is a delivery policy, not a registration rule: a blocking entry on a response topic is legal
but never a reply target. A reply queued behind a slow blocking observer is a reply in name only,
which is why the policy is skip rather than defer. Reply frames remain observable through
nonblocking subscriptions and the correlation id distinguishes them; publishing to the response
topic by hand is legal and follows the publisher's own policy.

### The responder side is an ordinary subscription

`serve` is sugar over an ordinary subscription that publishes its handler's return value as the
response, so registration picks the entry and one registration still means one entry. The
callback decodes the request itself, so one object can answer more than one response type instead
of being bound by a responder interface.

### The correlation id lives in the frame header, not the payload

The correlation id is allocated by the requester, echoed by the responder, and routes a reply back
to its request handle. It lives in the frame header because the public publish surface cannot
accept it as payload: a publisher cannot see its own sequence before publishing, and the id must be
in the table before the frame goes out because a nonblocking responder may answer synchronously on
the publisher's stack. A per-topic sequence also collides across topics and would turn diagnostic
bookkeeping into a stable contract. The counter is process-level state, sound under the
single-active-process model, so two requesters sharing a response topic do not collide. The reply
table holds weak references, so dropping a handle releases its slot and late replies are counted as
stale rather than silently misdelivered. Without a correlation id, out-of-order replies misassign,
a multi-target request cannot know how many replies remain, a late reply from a timed-out request
poisons the next, and an SV responder has nothing to echo. The expected reply count is always
explicit because the framework cannot know how many targets will answer, and subscriber count
includes observers that never reply. Request and response topics must differ because the responder
publishes inside the request callback and would queue the reply behind itself.

### The SV requester is the same design, with the counter across the DPI

The SV requester shares the design, but the counter stays process-level C++ state and crosses DPI;
a second SV counter would let both languages mint the same id on one response topic. Demultiplexing
needs a subscription callback carrying a handle while the handle queue is typed on the response,
hence the non-parameterized reply target base; response decoding belongs to the requester. Closing
is explicit because SV has no weak references, so pruning can only drop closed handles and replies
for them become stale.

### Mailbox is a subscriber plus a queue, not a new delivery mechanism

A mailbox composes an ordinary subscription with a fixed nonblocking entry and its own queue and
event; the broker gains no state and no exported symbols, so the implementation is header-only.
The entry must be nonblocking because its callback only copies into the queue and may run inside
`publish_now`'s synchronous segment on the publisher's stack; a blocking callback would deadlock
the publisher. So a request to a purely nonblocking peer completes with zero RTT, and no blocking
overflow policy exists. Queue overflow and subscription dropped are different ledgers, and
rejection reuses the ordinary failure channel. The SV mailbox is the same component over SV's
nonblocking primitives with no new DPI entries; decoding belongs to the mailbox so reflected class
handles arrive already decoded. It remains a timing primitive, not an RPC primitive: the requester
is its sibling, not its user, and does not include it.

### Delayed triggers name an edge, they never pass an event id

A delayed edge trigger carries a weave edge name; the C++ side find-or-inserts it in weave's own
name table, so both sides share one id. Shuttle holds no event objects and offers no by-id
restoration: an id crossing DPI forces someone to own an id-to-event table, losing early failure
and single ownership. Waits go through weave's public edge and notification waits, inheriting wait
bookkeeping including the wait graph and ownerless waits that make self-wait diagnosis sound. The SV field is named `edge_name_` because VCS 2018.09 reserves `edge`.

The SV-side producer of that edge must be a class because `@(posedge ...)` is procedural code and
`always` exists only in module or interface scope, so a package or agent cannot own one. The macro
writes a trigger subclass that adds the count and registration and overrides the wait with a
repeated edge expression. A shared base class would save the macro two lines and add a public type
nobody checks by name. The wrapper holds the virtual interface once and returns a fresh trigger per
call, each with its own sticky flag and fire; making the count a class parameter would multiply
classes for every distinct count. A package-level function cannot replace the class because SV has
no structural polymorphism over interface members: only the user's class or macro knows both the
interface type and the signal. Keeping the built-in edge kind on the C++ path is what lets revocation cancel its edge wait in
place; an SV native wait can only settle the frame now and end when the edge arrives.

### An SV-side condition is waited on demand, never pre-armed

Some conditions have no C++ twin: a handshake, a state machine, a gated edge. A pre-armed producer
would run for the whole simulation and cost a DPI crossing per edge whether anyone is waiting or
not, plus shared-edge contention and a crossing per counted edge. Passing a generic function
pointer would add the same cost to every publish. Letting a C++ trigger block in an exported SV
task only works if the wait can be entered lazily. The common case, an interface signal edge, has a
built-in watch form with no producer: the wrapper returns a trigger whose wait is one static
interface expression.

So the condition is an SV object and its wait is entered on demand inside the frame's own delivery
process. This is sound because weave already gives every task its own SV process, so a C++→SV
export parks exactly this delivery unit while siblings keep running. The cost is one crossing per
waiting frame and nothing when nobody waits.

Composition forks the user's wait beside a release latch and kills the loser from a private child
process. Naming the branches would not work: a named block is one statement shared by every
activation, so killing one frame's arm would end every other frame waiting on the same object and
release them early. The private fork keeps the kill local and off the process's other children.

Fire and revoke are separate because merging them would either deliver revoked frames or cancel
siblings: fire lets the condition hold for later frames, while revoke settles one frame and leaves
the shared trigger armed. The cost is stated rather than hidden: a native `@` in an override is
out-of-weave blocking, so revocation settles the target immediately and never delivers the frame,
but the parked delivery process ends only when the condition holds or fire is called; built-in
kinds therefore keep their in-weave waits.

### A manual release races the condition, it does not cancel it

The C++ answer to "release now, condition or not" is a gate: one sticky event latch raced with the
condition by `after_any`. Sticky, broadcast and idempotent are properties of the latch rather than
rules the code restates, clearing is the latch's own operation, and the delivery unit still parks
at a cancellable wait, so revocation interrupts it in one hop. The gate is a few header lines with
no broker state, no external-language change and no DPI entry.

Two alternatives fail for distinct reasons. Baking fire into every trigger makes every condition
include a manual release branch, changes the meaning of a shared delay, and would have to turn edge
and pulse waits into latches, breaking their lost-pre-bind edge contract. Making fire cancel the
condition task is a category error: cancellation is the revocation signal inside a delivery unit,
so the wait would have to distinguish them, and weave gives both the same cancellation error.
Weave's rule is that cancellation is never swallowed. Composite triggers create their racers when
the frame waits, so construction stays a plain recipe and every wait races afresh. The wait owns
the racer set: cancelling the waiter cancels all racers before propagating, `after_all` cancels the
rest on the first failure, and `after_any` cancels on the first success while retaining a failed
leg's error until every leg fails. The cost is lifetime: the condition lives as long as the gate,
not the frames, so revoking the frames does not retire an unsettled condition.

### Inheritance is delegated level by level, never flattened at the leaves

Each derived registration encodes its base subobject through the base codec instead of repeating
inherited fields. The resulting byte layout equals flattening at the leaf: the base encoding comes
first because the C++ base subobject precedes derived members. Delegation is the form to write
because a flat listing repeats inherited names at every depth, and changing a base field edits
every descendant; with delegation each level names its direct base once and a base change touches
only its own registration. Compatible layout makes the two forms interchangeable, so existing
frames need no migration. Constraints follow from the mechanism: exactly one public base per
level, the base codec must already be registered, and a pass-through level with no fields needs a
hand-written codec specialization. SV copies the derived handle into a base-typed local during
unpack because VCS 2018.09 rejects a derived handle for a `ref` formal; the copy is safe because
the object already exists.

### Object references cross the boundary as an internal id

A class carrying a queue, a nested handle or an interface cannot be a value payload, and widening
the codec subset is not an option: handles break value semantics and `chandle` cannot enter packed
structs. The sanctioned indirection is the ordinary reflection block with one handle codec entry.
The codec encodes a 4-byte big-endian table id and resolves it back to the handle, while the class
keeps its ordinary reflected message surface. Nothing downstream knows about references: the
generated surface is the ordinary message and field codec surface, with no reference branch,
wrapper or family. 
Four constraints come from the reference being a table index. The type must be the same class on
every side that names it because the table and tag are per-type specializations with no runtime
registration; a C++ mirror with another name spells its own tag. Ids are monotonic and never
reused, so stale references decode to null with a loud error instead of aliasing a newer object.
The table holds a strong reference, so freeing before all in-flight copies are decoded turns an
early free into a loud failure rather than a dangling read; typed mailboxes decode on delivery and
hold the handle. Publishing the same object twice keeps one reference, so a hot publisher does not
grow the table per frame; only distinct objects grow it. The mechanism is pure SV, with no DPI
entry and no broker state, because only the owning side resolves and the other side treats the id
as data. It is not a second messaging path: frames still run through broker counters, ordering and
completion; the reference only decides what the payload's number means. Packaging an object graph
is user-level composition, like Mailbox and Requester.

### `Meta` strings are views, and `pubs` holds only external publishes

The metadata strings are views into broker-owned, never-moving storage, so building a frame costs no
header allocation. They are not NUL-terminated; only the DPI bridge materializes a string on the SV
delivery path where export tables require a C string.

The publication table holds only external publishes because an external handle knows an id that
must resolve back to state, while C++ handles hold their state and inserting every frame would grow
the table without bound. It grows monotonically; long-running high-frequency use still needs a
cleanup policy. The external subscriber table similarly keeps state alive after unsubscribe so
handle queries remain readable.

### Handle lifetimes

C++ handles are owning values: a publication handle shares ownership of its state and a
subscription handle shares ownership of the subscriber, so the last C++ subscription handle can
unsubscribe deterministically when it dies. SV has no deterministic destruction, so an SV
subscription handle carries only an id and an active flag and queries the broker's external
subscriber table; pruning must be explicit. That asymmetry is why the broker's external subscriber
table, keyed by `(language table, handle)`, keeps state after unsubscribe: existing handles stay
readable without owning broker state and two languages cannot collide.

## Diagnostics: one simlog logger per module

Every diagnostic goes through simlog, never `printf`, `std::cout` or a private sink. The line must
carry the simulation-time stamp so it can be ordered with other trace lines; under svdpi there is a
harder reason — a DPI library's own `printf` never reaches `simv -l` because it is a host-process
property. Modularity follows weave: one logger per module, every name under the `shuttle.` prefix so
the level variable can target the whole tree or one module. All eight accessors are declared in one
installed detail header because header-only components need the same name tree and the core must
not keep a second copy; `detail/` is not API. SV accessors cover the modules that exist in SV; the
broker, dispatch and svdpi loggers are C++-only, and no name is defined twice.

| Logger | Covers |
| --- | --- |
| `shuttle.broker` | type binding, single-target delivery |
| `shuttle.sub` | subscription lifecycle from both languages: register, unsubscribe, retired deliveries |
| `shuttle.dispatch` | scheduling: units, chain handoffs, completion, recorded failures, timed waits |
| `shuttle.pub` | publish entries (C++ and the shared external facade) and publication wait; SV accepted and rejected publish-now |
| `shuttle.trigger` | trigger races; SV trigger built from a dead edge |
| `shuttle.svdpi` | the SV DPI surface and its private bridge/registry hooks |
| `shuttle.mailbox` | overflow, receive timeout, close — both languages |
| `shuttle.requester` | requests, reply demultiplexing, stale replies, closed handles, responders |

A module is a module regardless of language: simlog keeps one native logger per name, so the SV and
C++ writers of the same name interleave in simulation order and one level rule narrows both halves.
One voice per event: a failure is reported once by the module owning the failed path at error
level, and nothing prints an SV `$error` on top; silent paths log at debug. SV subscription is
reported by the registry, successful registration by the broker, and unsubscription by the broker's
removal path, so each event has exactly one writer. Test pass markers are not diagnostics.

Level convention is weave's: debug for lifecycle and diagnosis, trace for hot bookkeeping paths,
error for a failure the caller would otherwise swallow. Error outranks the default info level, so a
failing run prints its reason unasked; because no diagnostic uses SV `$error`, the test runner also
fails a run whose log carries an error line, keeping the defect as loud as a simulator error. Fatal
is reserved for runs that cannot continue, such as a corrupt payload whose length exceeds its
buffer. Formatting is checked after the level, so a disabled line costs no allocation. simlog is not
an external-language API, and `xlang.hpp` stays the only external door.

## The SV package spells its private half with a trailing underscore

SV visibility modifiers do not hide anything useful: local members are visible to derived classes
and packages, and the DPI boundary erases visibility entirely because C++ matches names alone. So
the SV half follows weave's convention: every non-public identifier ends in one underscore — class
data members, package-level functions, tasks, classes, variables, typedefs, and DPI symbols on
both sides. A reader sees at a glance what is theirs to touch; import and export need no name
mapping because both declarations spell the same symbol; and a rename that updates only one side
fails to link instead of binding the wrong entry. The public surface stays unsuffixed: metadata
fields, constants, interface methods, public class methods, codec methods and the packer entry.
