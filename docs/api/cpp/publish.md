# Publishing and subscribing

The publishing surface has three handles and one read-only query namespace: a `Publisher<T>`
creates frames, a `Publication` tracks one frame to completion, a `Subscription` owns one
registration, and `shuttle::broker` reports per-topic snapshots.

## At a glance

- `Publication` — completion handle for one published frame, including counters, failures and
  revocation.
- `Subscription` — handle for one registered callback.
- `Publisher<T>` — binds a concrete topic to message type `T` and publishes frames of that type.
- `shuttle::broker::topics` / `topic_info` — read-only snapshots of topic counters and retained
  state.

## Publication

**Header:** `<shuttle/publication.hpp>`

A `Publication` is the completion handle of one frame. Every `publish_now`, `publish_serial`,
`publish_ordered` and `publish_unordered` returns one. It carries the frame's target count and
per-outcome counters, its failures and its revocation verb.

```cpp
class Publication {
 public:
  struct Failure {
    std::string subscriber;       // "cpp sub N" / "sv sid N"
    std::exception_ptr error;     // first exception thrown by the failing target
  };

  Publication() = default;
  [[nodiscard]] bool valid() const;
  void wait();
  bool wait(weave::duration timeout);
  [[nodiscard]] bool done() const;
  void result();
  [[nodiscard]] std::size_t subscriber_count() const;
  [[nodiscard]] std::size_t finished() const;
  [[nodiscard]] std::size_t skipped() const;
  [[nodiscard]] std::size_t deferred() const;
  [[nodiscard]] std::size_t retired() const;
  [[nodiscard]] std::size_t revoked() const;

  bool revoke();
  [[nodiscard]] bool revoke_requested() const;
  [[nodiscard]] std::vector<Failure> failures() const;
};

std::size_t revoke_topic(std::string_view pattern);
std::size_t revoke_all();

std::size_t wait_topic(std::string_view pattern);
std::size_t wait_all();
bool wait_topic(std::string_view pattern, weave::duration timeout);
bool wait_all(weave::duration timeout);

void quiesce_topic(std::string_view pattern);
void quiesce_all();
bool quiesce_topic(std::string_view pattern, weave::duration timeout);
bool quiesce_all(weave::duration timeout);
```

### Outcomes and invariants

Each target of a frame has exactly one outcome; all but `deferred` are terminal:

| Outcome | Meaning |
|---|---|
| `delivered` | The callback ran to completion before any revocation was accepted for it. |
| `failed` | The callback threw, the frame could not be decoded/materialized, the delivery was cancelled, or the trigger failed. |
| `retired` | The subscriber unsubscribed after the snapshot and before its callback began; it counts in `dropped`, not `delivered`, raises no `Failure`. |
| `revoked` | Revocation was accepted while the target was still active: not started, or started and not finished. |
| `skipped` | `publish_now` policy excluded a blocking target (`NowPolicy::skip`). |
| `deferred` | Transient routing: `publish_now` (`NowPolicy::defer`) handed the target to the background serial chain; it later becomes one of the terminal outcomes. |

The invariants are `finished() <= subscriber_count()`,
`done() == (finished() == subscriber_count())`, and that `subscriber_count() + skipped()` is the
complete set of name ∩ type targets at snapshot. `subscriber_count()` excludes `skipped()`;
`finished()` counts every terminal outcome. `delivered = finished - retired - revoked - failed`.
Topic and subscriber counters obey `dropped = retired + skipped + failed + revoked`.

`failures()` returns the recorded `Failure` records in completion order; each record carries the
subscriber label and the exception. A subscriber failure never prevents other subscribers from
being attempted. `wait()` returning only means the counters have settled: inspect `failures()` (or
use `result()`) before concluding success. `result()` waits, then rethrows the first recorded
exception with `std::rethrow_exception`, or returns if none. The exception is rethrown as its
original type.

### Handles and waiting

`Publication` owns a `shared_ptr<Impl>`; copies share one frame, so a `revoke()` through a copy
affects the other copies. A default-constructed or moved-from handle is invalid: `valid()` is
false, queries return 0/false/empty, and `wait` / `result` throw
`std::logic_error("shuttle: empty Publication handle")`.

`wait()` and `wait(timeout)` first observe `done()`. An already-finished frame returns immediately
(`true` for the bounded form). Otherwise `wait()` blocks until all targets are terminal, while
`wait(timeout)` blocks at most `timeout` and returns `false` when the deadline expires with targets
still active. Waiting is a synchronization composite wait; when it parks it is an in-weave blocking
point and can throw `CancelledError` if the owning task is cancelled. Outside a task context the
wait is ownerless and simply cannot be cancelled. `timeout <= 0` does not park when the frame is
already done; if the frame is not done, a non-positive deadline times out immediately.

Waiting on a frame whose completion depends on the waiting task is diagnosed before the first
blocking point and ends the run through `weave::fatal`. This covers the frame's synchronous
`publish_now` section, a frame queued behind the waiting frame's chain, and the waiting delivery
task's own frame.

### Revocation

`revoke()` is nonblocking and idempotent. It returns `true` only when this call newly accepted
revocation; it returns `false` if the frame is already terminal or already revoking. Accepted
revocation takes effect against every active target. Not-started targets are dropped; running
targets get their cleanup hook, if one is registered, and are cancelled at their next in-weave
blocking point. In out-of-weave blocking (plain SV `#delay`, a foreign call) the cancel stays armed
and lands at the callback's next in-weave blocking point, or the target settles `revoked` if the
callback returns without another one. A `weave::shield` span is never cancelled: a callback
awaiting its proxy is interrupted at the await while the span finishes underneath. A callback that
never enters another blocking point still settles `revoked`. Revocation outranks completion; a
target already finished before acceptance stays `delivered`. `revoke_requested()` latches true once
revocation was ever accepted, including after completion.

The cleanup hook runs in the revoking process, synchronously, before `Task::cancel`. It must not
block, must be idempotent, and receives the frame's payload and `Meta`. If the hook throws, that is
recorded as the target's `Failure` and the target settles `failed`. The hook may run while a
shielded callback span is still consuming resources; keep hook-owned state separate from shielded
state.

### Batch revocation

`revoke_topic` and `revoke_all` snapshot the active frame set at the call and return how many
frames this call newly moved into revoking. A pattern goes through the subscription-pattern
validator; a malformed pattern throws `TopicPatternError` before any frame is touched. Only frames
in flight at the call are affected: future publishes, retained values, topic sequence numbers and
topic lifetimes are untouched. Neither function waits for cancelled deliveries to unwind.

### Batch waits

`wait_topic` and `wait_all` take a snapshot of the active frames at the call and wait only for that
snapshot; frames published after the snapshot is taken are not in it. `wait_topic` returns the
snapshot size (0 when nothing matches). The timed forms return `true` when the snapshot completes
and `false` when the deadline expires first. A revoked frame still completes and satisfies the
wait. Failures are not aggregated: read `failures()` from a handle you kept. `wait_all` from a
delivery callback is fatal because the snapshot always includes the frame being delivered;
`wait_topic` is fatal only when its pattern covers the current frame's concrete topic. Waiting for
an unrelated topic from a callback is legal.

### Quiescence

`quiesce_topic` and `quiesce_all` are not snapshot waits. Each pass takes a fresh snapshot and waits
for it; a new frame published while the caller was parked is picked up by the next pass. They
return when a pass sees an empty matching set; there is no blocking point between that check and
the return. The untimed forms return `void` and can wait forever in a system that keeps publishing.
The timed forms return `false` if the deadline expires while a matching frame is still active; if
that last frame completes at the deadline, an empty re-check makes the call quiet. Quiescence
cancels and revokes nothing. Self-wait rules match the batch waits: `quiesce_all` from a delivery
callback, or `quiesce_topic` covering the current frame, is fatal before the first blocking point;
an unrelated pattern is legal.

### Failure composition

`publish_now`'s synchronous section records every failing target, keeps attempting the remaining
targets and hands the defer section to the background chain before rethrowing the first exception
to the publisher. No handle is returned to the caller, but the deferred targets still complete.
`publish_serial`, `publish_ordered` and `publish_unordered` never throw a subscriber failure to the
caller; it is recorded in `failures()` and counted in `failed`. `result()` rethrows only the first
record; the rest remain visible in `failures()` and the counters. An SV-side cancelled wait
(`SHUTTLE_WAIT_CANCELLED`) is a revocation observation, not a `Failure`.

## Frame metadata

**Header:** `<shuttle/meta.hpp>`

`Meta` travels with every delivery and describes the frame. It is a small copyable value; the two
string views point into broker-owned storage.

```cpp
struct Meta {
  std::string_view topic_name;  // the concrete topic published to, never a pattern
  std::string_view type_tag;    // message type tag (SHUTTLE_REFLECT name / typeid name)
  std::uint64_t topic_seq = 0;  // per-topic sequence number, starts at 1
  std::uint32_t corr_id = 0;    // publisher-assigned correlation id, 0 = uncorrelated
  weave::time_point stamp{};    // weave::now() at publish
};
```

| Field | Meaning |
|---|---|
| `topic_name` | The concrete topic name; a wildcard subscription still sees the real name, not its pattern. |
| `type_tag` | The tag of the frame's publisher. Equals the type bound to the topic. |
| `topic_seq` | Starts at 1 for each topic and increments once per published frame. All publishers and both languages share one sequence; `(topic_name, topic_seq)` identifies a frame. |
| `corr_id` | `0` for an ordinary `publish_*`; assigned by `Requester`/`shuttle_requester` and echoed by `serve` and SV `shuttle_publisher::reply`. It lives in the frame header, not in the payload. |
| `stamp` | `weave::now()` at publish time. In the frame it is the same instant in femtoseconds; `shuttle_meta::stamp` is that `longint` value. |

Both string views point into the broker's topic table and type binding, which are stable for the
process. They are not owned by `Meta` and must not be stored past the callback if the caller needs
an owned copy. `include/shuttle/meta.hpp` is part of the ABI; an upgrade of `libshuttle.so` still
requires recompiling translation units against the new headers. Reading any field never
suspends and cannot throw.

## Subscription

**Header:** `<shuttle/subscription.hpp>`

`Subscription` is the handle of one registered callback; the free functions create it. One
registration is one subscriber and fixes one callback entry.

```cpp
class Subscription {
 public:
  Subscription() = default;
  ~Subscription();
  [[nodiscard]] bool valid() const;
  void unsubscribe();

  [[nodiscard]] const std::string& topic() const;
  [[nodiscard]] std::uint64_t received() const;
  [[nodiscard]] std::uint64_t dropped() const;
  [[nodiscard]] std::uint64_t revoked() const;
};

template <typename T, typename F>
Subscription subscribe(std::string topic, F&& cb);
template <typename T, typename F>
Subscription subscribe(std::string topic, NonBlocking<F> cb);
template <typename F>
Subscription subscribe_bytes(std::string topic, F&& cb);
template <typename F>
Subscription subscribe_bytes(std::string topic, NonBlocking<F> cb);
template <typename T, typename F, typename R>
Subscription subscribe_with_cleanup(std::string topic, F&& cb, R&& on_cleanup);
```

### Handle and lifetime

`Subscription` owns a `shared_ptr<Impl>`. Copies share the registration; the last destructor
unsubscribes. `unsubscribe()` is idempotent and explicitly ends the registration; `valid()` stays
true after `unsubscribe()` so the counters and `topic()` remain readable, while a default-constructed
handle has `valid() == false`. All member functions other than `valid()` require a valid handle;
the library does not guard against an empty `Subscription`.

`unsubscribe()` takes effect immediately. A frame already snapshotted with this subscriber, whose
callback has not started, ends `retired`: it counts in `dropped`, never `delivered`, and raises no
`Failure`. A callback already running finishes normally unless the frame is revoked separately.
Removing a subscription does not remove earlier frames from their snapshots.

### Patterns and type binding

`subscribe*` accepts a subscription pattern: `*` matches exactly one segment, `>` is the terminal
segment and matches one or more trailing segments. A malformed pattern (empty, empty segment,
embedded wildcard, non-terminal `>`) throws `TopicPatternError` before any subscriber or type
binding is created. `topic()` returns the pattern verbatim.

A typed subscription to a concrete topic also declares that topic's type binding, exactly like
constructing `Publisher<T>`; a mismatch with an existing binding throws `TypeMismatchError`. A
wildcard typed subscription is not checked early: type filtering is per frame at target-set
snapshot, and a type-disjoint frame never targets it. A raw-byte subscription has an empty filter
tag, matches every type tag and never declares a type binding.

### Typed and byte callbacks

`subscribe<T>` requires `cb(const T&, const Meta&)`; the callable receives the frame's `const T&`
and `Meta`, and does not copy `T`. A blocking callback may consume time; it runs in a background
delivery task and can be cancelled at its in-weave blocking points when the frame is revoked. The
nonblocking overload via `nb(cb)` stores the same signature but invokes it synchronously inside
`publish_now`'s synchronous section; that callback must not reach a blocking point.

`nb(f)` / `NonBlocking<F>` marks a callback as nonblocking for overload resolution: the
`NonBlocking<F>` overload is more specialized than the unconstrained `F&&` overload, so the entry
is carried by the argument's type.

```cpp
template <typename F>
struct NonBlocking { F fn; };
template <typename F>
NonBlocking<std::decay_t<F>> nb(F&& f);
```

The "never blocks" promise is not checked at compile time or at run time. If a nonblocking
callback reaches a blocking point inside `publish_now`, it suspends the publisher's own process;
that is a contract violation.

`subscribe_bytes` takes `cb(const std::vector<std::byte>&, const Meta&)` and passes the frame's
encoded bytes; it never reinterprets them as `T`. `ByteCallback` is the stored form of a raw-byte
callback: `void(const std::vector<std::byte>&, const Meta&)`.

```cpp
using ByteCallback = std::function<void(const std::vector<std::byte>&, const Meta&)>;
```

Delivering a typed frame to a byte subscriber
requires the publisher type to have a codec. A type without a codec still delivers directly to
typed C++ subscribers, but delivering it to a byte subscriber or an SV subscriber throws
`PublishError` ("frame ... was not materialized as a C++ object"). For `publish_now` this reaches
the publisher; for background publishing it is recorded as that target's `Failure` and counted
`failed`.

### Cleanup hook

`subscribe_with_cleanup<T>` registers a blocking entry plus the hook
`on_cleanup(const T&, const Meta&)`. The hook belongs to the registration and runs once when a
frame targeting this subscriber is revoked while the target is active. It runs in the revoking
process before the callback task is cancelled at its next in-weave blocking point, with the same
payload and metadata the callback was handed. It must not block, must be idempotent, and must
release whatever the callback acquired. It is only for blocking entries; there is no nonblocking
variant. The hook runs before cancellation, so it may race with state a shielded callback span
still uses; keep those resources separate or treat the release as a hint. A hook exception is
recorded as that target's `Failure` and the target settles `failed`.

### Storage

The callback is type-erased into `std::function`-like storage and must be callable with the stated
signature. Captures are copied or moved into the registration and live until the subscription is
destroyed or unsubscribed.

### Counters

`received()` is the number of frames this subscriber received as `delivered`; `dropped()` is
`retired + skipped + failed + revoked` for this subscriber; `received() + dropped()` counts every
frame whose name ∩ type target set included this subscriber. `revoked()` is the `revoked`
component of `dropped()`. A counter snapshot is read-only and does not affect delivery.

## Publisher

**Header:** `<shuttle/publisher.hpp>`

`Publisher<T>` binds a concrete topic to message type `T` and publishes frames of that type. It
owns no broker state beyond the topic name; the binding and counters live in the broker.

```cpp
template <typename T>
class Publisher {
 public:
  explicit Publisher(std::string topic);

  Publication publish_now(T msg, NowPolicy policy = NowPolicy::defer) const;
  Publication publish_serial(T msg, Trigger trig = {}) const;
  Publication publish_ordered(T msg, Trigger trig = {}) const;
  Publication publish_unordered(T msg, Trigger trig = {}) const;

  void set_retained(bool r) const;
  [[nodiscard]] bool retained() const;
  [[nodiscard]] const std::string& topic() const noexcept;
};
```

### Construction, value and lifetime

Construction validates the topic as a concrete name (non-empty, no wildcard, no empty segment)
through the broker's type declaration and binds it to `type_tag_of<T>()`. A malformed name throws
`TopicPatternError`; a topic already bound to another tag throws `TypeMismatchError`. Every
`Publisher` copy refers to the same topic, and constructing another `Publisher<T>` for the same
topic is allowed because it reuses the binding. A `Publisher` is a value; copies share nothing
except the topic name, and all publishers of a topic share its sequence and chains.

`publish_*` takes `T msg` by value, then stores one `const T` copy in the frame. A prvalue
(`publish_serial(Tx{...})`) is moved into the parameter and then into the frame; an lvalue is
copied. Subscribers receive the frame's `const T&`; they do not own a copy and must copy if they
need one past the callback.

The publisher object may be destroyed immediately after publishing; the frame holds its own
`const T` payload and the broker owns the rest of the frame state. Destroying a publisher does not
remove the topic binding, retained frame or sequence.

### publish_now

`publish_now(msg, policy)` performs its synchronous section on the caller's stack. Only
nonblocking-entry targets are invoked there, in registration order. Blocking-entry targets are
partitioned out before the loop and handled per `policy`:

```cpp
enum class NowPolicy { reject = 0, skip = 1, defer = 2 };
```

- `reject` — throw `CapabilityError` before the frame is published; type binding, topic sequence
  number and retained state stay untouched.
- `skip` — remove those targets from this frame's target set; they are not in
  `subscriber_count()`, are counted only in `skipped()` and in the `skipped` component of
  `dropped()`. The frame is still delivered to the remaining targets.
- `defer` (the default) — hand those targets to the topic's background serial chain (shared with
  `publish_serial`); the returned `Publication` covers their completion, and per-topic background
  order remains publish-call order.

The policy looks only at the entry; it applies whether or not the same topic also has
nonblocking subscribers. The nonblocking part is complete when the call returns. If synchronous targets fail, the broker
records every failure, continues attempting the remaining targets and hands the defer section to
the background chain; only then is the first exception rethrown to the publisher, and no handle is
returned.

### Background flavors and ordering

`publish_serial(msg, trig)` enqueues a background frame on the topic's single serial chain and
returns a handle immediately. Callbacks run one at a time per topic, in join order (publish order
when the trigger is immediate). Blocking and nonblocking entries are both supported; a blocking
callback runs in the delivery task and may suspend. A trigger delays when the frame joins the
chain; frames wait without occupying the chain.

`publish_ordered(msg, trig)` starts one background delivery task per target subscriber and
returns immediately. Targets run concurrently with respect to each other; per
`(topic, subscriber)` order is the chain order (publish order for immediate triggers). A blocking
subscriber task may suspend independently of other subscribers.

`publish_unordered(msg, trig)` starts one independent background delivery task per target and
returns immediately. It joins no chain and records no self-wait dependency: units for the same
subscriber may overlap and finish in any order, and an `unordered` unit may overtake or be overtaken
by `serial` / `ordered` frames on the same topic. A trigger delays only these units' own start.

Retained: `set_retained(true)` enables latching for the topic. Once enabled, each published frame
is stored as the topic's latest frame; new matching subscribers receive that frame on registration.
C++ and nonblocking entries complete the replay inside the registration call; the SV blocking entry
is replayed asynchronously through a background simulation process. `set_retained(false)` clears the
latch and drops the cached frame. The replay obeys normal name ∩ type targeting; retained state is
not affected by topic sequence numbers or by `revoke_*`. `retained()` reports whether the latch is
enabled (false for an unknown topic).

### Failure and self-publish

Failures of background delivery (callback exception, decode failure, trigger failure) are not
exceptions of `publish_serial`, `publish_ordered` or `publish_unordered`; they are recorded on the
returned `Publication` as `Failures` and counted in `failed`. `publish_now` rethrows the first
synchronous exception to the caller after finishing all targets, as described above.

Under `serial` or `ordered`, publishing to your own topic from a callback and waiting on that new
frame deadlocks by construction; use a different topic or a mailbox, or let the wait site's
self-wait diagnosis end the run. Under `unordered` the inner unit joins no chain and can complete
while the callback waits, so the diagnosis does not fire.

## Introspection

**Header:** `<shuttle/broker.hpp>`

Read-only broker queries. They never suspend, never mutate state and never validate the topic name
(a malformed or unknown name simply yields no result).

```cpp
namespace shuttle::broker {

struct TopicInfo {
  std::string topic_name;
  std::string type_tag;          // empty if no type binding has been formed yet
  bool retained = false;
  std::size_t subscriber_count = 0; // name-only match count, type not considered

  std::uint64_t published = 0;
  std::uint64_t delivered = 0;
  std::uint64_t dropped = 0;
  std::uint64_t retired = 0;
  std::uint64_t skipped = 0;
  std::uint64_t failed = 0;
  std::uint64_t revoked = 0;
  std::uint64_t deferred = 0;    // cumulative deliveries handed to the background chain
};

std::vector<TopicInfo> topics();
std::optional<TopicInfo> topic_info(std::string_view name);

}  // namespace shuttle::broker
```

`topics()` lists topics that have published at least one frame; a topic merely declared by a
publisher or subscribed to with no publication is not included. Entries are sorted by topic name.
Each entry is a snapshot of the topic's counters at the call; later publishes do not update a copy.

`topic_info(name)` returns the same snapshot for one topic or `std::nullopt` if the topic has never
published. `topic_name` is the concrete topic; `type_tag` is empty until a type binding is formed
(for example by a pure wildcard subscriber without a publish). `retained` mirrors the latch state.

`published` counts frames published on this topic; `delivered`, `failed`, `retired`, `skipped` and
`revoked` count target outcomes, so a frame with several targets adds once per target.
`dropped = retired + skipped + failed + revoked` holds. `deferred` is the cumulative number of
target deliveries handed to the background serial chain by `publish_now` under `defer`; it is a
routing count, not a terminal outcome, and the same delivery later also counts as one of the
terminal outcomes. `subscriber_count` is the number of subscriptions whose pattern matches the
topic name, without type filtering; use the frame's `Publication::subscriber_count()` when the
type-tagged target count matters.

These queries read broker state directly; they are safe from callbacks and from any simulation
process. They do not affect tracing or counters.

## Failures

| Operation | Condition | Result |
|---|---|---|
| `wait()`, `wait(d)`, `result()` | invalid handle | `std::logic_error` |
| `wait()`, `wait(d)`, `result()`, batch waits, quiesce | owning task cancelled while parked | `weave::CancelledError` |
| `wait(d)`, `wait_topic(..., d)`, `wait_all(d)` | deadline expires first | `false` |
| `quiesce_topic(..., d)`, `quiesce_all(d)` | deadline expires with a matching frame active | `false` |
| `result()` | first recorded subscriber failure | original exception rethrown |
| `wait`, `result`, batch wait, quiesce | call can only be completed by its own caller | `weave::fatal` before the first blocking point |
| `revoke_topic`, `wait_topic`, `quiesce_topic` | malformed pattern | `TopicPatternError` before touching frames |
| `revoke()` | frame terminal or already revoking | returns `false` (not an error) |
| `subscribe*` | malformed pattern (empty, empty segment, embedded wildcard, non-final `>`) | `TopicPatternError` before state creation |
| `subscribe<T>` on a concrete topic, `subscribe_with_cleanup<T>` | topic already bound to another type tag | `TypeMismatchError` |
| `subscribe<T>(topic, cb)` / `nb(cb)` | callback signature mismatch | compile-time `static_assert` |
| `subscribe_bytes` | callback signature mismatch | compile-time `static_assert` |
| callback at delivery | callback throws; frame cannot be decoded/materialized; byte subscriber on unencodable type | recorded `Failure`, counted `failed`; `publish_now` rethrows first exception to publisher |
| cleanup hook at revocation | hook throws | recorded `Failure`, target settles `failed` |
| `unsubscribe()` | called on a running or in-flight frame | that target settles `retired`, no `Failure` |
| `Publisher<T>(topic)` | empty, malformed or wildcard topic name | `TopicPatternError` |
| `Publisher<T>(topic)` | topic already bound to another type tag | `TypeMismatchError` |
| `publish_now` | blocking target present with `NowPolicy::reject` | `CapabilityError` before frame publication |
| `publish_now` | synchronous callback throws; nested `publish_now` deeper than `kMaxNowDepth` (8) | `PublishError` for the depth bound; otherwise first subscriber exception rethrown after all targets and defer handoff |
| `publish_now` / background publish | payload cannot be encoded for a byte or SV subscriber | `PublishError` directly for `now`; recorded `Failure` for background delivery |
| `set_retained` | malformed or wildcard topic name | `TopicPatternError` |

## Example

```cpp
auto s1 = shuttle::subscribe<UartTx>("uart0.tx",
    [](const UartTx& tx, const shuttle::Meta& m) { /* blocking entry */ });

auto s2 = shuttle::subscribe<UartTx>("uart0.*",
    shuttle::nb([](const UartTx& tx, const shuttle::Meta& m) { /* nonblocking entry */ }));

auto s3 = shuttle::subscribe_bytes("uart0.>",
    [](const std::vector<std::byte>& bytes, const shuttle::Meta& m) { /* raw */ });

auto s4 = shuttle::subscribe_with_cleanup<UartTx>("uart0.tx",
    [](const UartTx&, const shuttle::Meta&) { /* may suspend */ },
    [](const UartTx&, const shuttle::Meta&) { /* cleanup: must not block */ });

shuttle::Publisher<UartTx> pub("uart0.tx");
auto h0 = pub.publish_now(msg);                    // NowPolicy::defer default
auto h1 = pub.publish_now(msg, shuttle::NowPolicy::skip);
auto h2 = pub.publish_serial(msg);                 // immediate trigger
auto h3 = pub.publish_serial(msg, shuttle::after(ev));
auto h4 = pub.publish_ordered(msg, shuttle::after(10_us));
auto h5 = pub.publish_unordered(msg, shuttle::after(10_us));

pub.set_retained(true);
if (pub.retained()) { /* latch enabled */ }

if (!h0.wait(1_ms)) { /* deadline */ }
if (!h0.failures().empty()) {
  for (const auto& f : h0.failures()) { /* f.subscriber, f.error */ }
}
if (h0.revoke()) { /* this call newly accepted revocation */ }

// Snapshot waits and quiescence
std::size_t n = shuttle::wait_topic("uart0.*"); // frames active at the call
if (!shuttle::wait_all(1_ms)) { /* still busy */ }
shuttle::quiesce_topic("uart0.*");

for (const auto& info : shuttle::broker::topics()) {
  if (info.retained) { /* ... */ }
}
if (auto info = shuttle::broker::topic_info("uart0.tx"); info.has_value()) {
  // counters and topic metadata
}
```
