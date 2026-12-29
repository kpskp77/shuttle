# Publishing and subscribing

The publishing surface has three handles and one read-only query namespace: a publisher creates
frames, a publication tracks one frame to completion, a subscription owns one registration, and
C++ `shuttle::broker` reports per-topic snapshots. Both languages share the same rules; the
declarations differ. One registration = one subscriber = one entry, fixed by the registering call:
`subscribe(fn)` vs `subscribe(nb(fn))`, `shuttle_subscriber #(T)::sub` vs `sub_nb` (or
`shuttle_subscribe_bytes` vs `shuttle_subscribe_bytes_nb`), bare `serve` vs `nb(handler)`. Do not
infer the entry from which interfaces a class implements or from the callback's body.

## At a glance

| Concept | C++ | SystemVerilog |
|---|---|---|
| Completion handle for one frame | `Publication` | `shuttle_publication` |
| Registration handle | `Subscription` | `shuttle_subscription` |
| Typed publisher | `Publisher<T, C>` | `shuttle_publisher #(T, C)` |
| Frame metadata | `Meta` | `shuttle_meta` |
| Subscribe (blocking / nonblocking / cleanup) | `subscribe`, `subscribe_bytes` (blocking / nonblocking / cleanup overloads) | `shuttle_subscriber #(T)::sub` / `sub_nb` / `sub_with_cleanup`; raw bytes `shuttle_subscribe_bytes` / `_nb` / `_with_cleanup` |
| Revocation and waiting | `revoke_topic`, `revoke_all`, `wait_topic`, `wait_all`, `quiesce_topic`, `quiesce_all` | `shuttle_revoke_*`, `shuttle_wait_*`, `shuttle_quiesce_*` |
| Introspection | `shuttle::broker::topics`, `topic_info` | — |

## Subscribing

### Registration, handles and lifetime

::: code-group

```cpp [C++]
class Subscription {
 public:
  Subscription() = default;
  ~Subscription();
  [[nodiscard]] bool valid() const;
  void unsubscribe();

  [[nodiscard]] std::uint64_t received() const;
  [[nodiscard]] std::uint64_t dropped() const;
  [[nodiscard]] std::uint64_t revoked() const;
};

template <typename T, typename C = Codec<T>, typename F>
Subscription subscribe(std::string pattern, F&& cb);
template <typename T, typename C = Codec<T>, typename F>
Subscription subscribe(std::string pattern, NonBlocking<F> cb);
template <typename T, typename C = Codec<T>, typename F, typename R>
Subscription subscribe(std::string pattern, F&& cb, R&& on_cleanup);
template <typename T, typename C = Codec<T>, typename F, typename R>
Subscription subscribe(std::string pattern, NonBlocking<F> cb, R&& on_cleanup) = delete;
template <typename F>
Subscription subscribe_bytes(std::string pattern, F&& cb);
template <typename F>
Subscription subscribe_bytes(std::string pattern, NonBlocking<F> cb);
template <typename F, typename R>
Subscription subscribe_bytes(std::string pattern, F&& cb, R&& on_cleanup);
template <typename F, typename R>
Subscription subscribe_bytes(std::string pattern, NonBlocking<F> cb, R&& on_cleanup) = delete;
```

```systemverilog [SystemVerilog]
class shuttle_subscription;
  function void unsubscribe();
  function longint received();
  function longint dropped();
  function longint revoked();
endclass

class shuttle_subscriber #(type T = int);
  static function shuttle_subscription sub(string pattern, shuttle_sink cb);
  static function shuttle_subscription sub_nb(string pattern, shuttle_sink_nb cb);
  static function shuttle_subscription sub_with_cleanup(string pattern, shuttle_sink_with_cleanup cb);
endclass

function automatic shuttle_subscription shuttle_subscribe_bytes(
    string pattern, shuttle_sink cb);
function automatic shuttle_subscription shuttle_subscribe_bytes_nb(
    string pattern, shuttle_sink_nb cb);
function automatic shuttle_subscription shuttle_subscribe_bytes_with_cleanup(
    string pattern, shuttle_sink_with_cleanup cb);
```

:::

`Subscription` owns a `shared_ptr<detail::Subscriber>`. Copies share one registration; the last destructor
unsubscribes. `unsubscribe()` is idempotent and explicitly ends the registration; `valid()` stays
true after `unsubscribe()` so the counters remain readable, while a default-constructed
handle has `valid() == false`. All member functions other than `valid()` require a valid handle;
the library does not check for an empty `Subscription`.

SV has no automatic unsubscribe when the handle is garbage-collected: call `unsubscribe()`
explicitly. A higher-level object that owns a subscription may do it for you;
`shuttle_mailbox::close()`, for example, unsubscribes its internal subscription.
`shuttle_subscription` has no `valid()` method; check for `null`. The three counters are queried
through the handle. The broker retains the external subscriber's state after `unsubscribe()`, so
the counters stay readable just as on the C++ side.

`unsubscribe()` takes effect immediately in both languages. A frame already snapshotted with this
subscriber, whose callback has not started, ends `retired`: it counts in `dropped`, never
`delivered`, and raises no `Failure`. A callback already running finishes normally unless the frame
is revoked separately. Removing a subscription does not remove earlier frames from their snapshots.

Pattern syntax, wildcard matching, and type binding are covered under
[Topic and type tag](../concepts.md#topic-and-type-tag). A malformed pattern is rejected before any
subscriber or type binding is created. Typed subscriptions are parameterized by their value type in both languages:
`subscribe<T, C>` and `shuttle_subscriber #(T)::sub` / `sub_nb` / `sub_with_cleanup` resolve the type
tag from `T`. The raw byte entries `subscribe_bytes` and `shuttle_subscribe_bytes*` carry no type filter. No user-facing
entry accepts an empty type tag; the DPI boundary rejects one.

### Callbacks and payloads

::: code-group

```cpp [C++]
// Typed callback: void cb(const T& msg, const Meta& meta);

template <typename F>
struct NonBlocking { F fn; };
template <typename F>
NonBlocking<std::decay_t<F>> nb(F&& f);

using ByteCallback = std::function<void(const std::vector<std::byte>&, const Meta&)>;
```

```systemverilog [SystemVerilog]
interface class shuttle_sink;
  pure virtual task shuttle_invoke(const ref byte payload[], input shuttle_meta meta);
endclass

interface class shuttle_sink_nb;
  pure virtual function void shuttle_invoke_nb(const ref byte payload[], input shuttle_meta meta);
endclass

interface class shuttle_sink_with_cleanup extends shuttle_sink;
  // Returns 0 on success; any nonzero value is a cleanup failure.
  pure virtual function int shuttle_cleanup(const ref byte payload[], input shuttle_meta meta);
endclass
```

:::

`subscribe<T, C>` requires `cb(const T&, const Meta&)`; the callable receives the frame's `const T&`
and `const Meta&`. `C` defaults to `Codec<T>` and controls only materialization from a byte stream:
a type with an available codec decodes frames arriving from SV or raw bytes automatically, while
a type without one still receives C++ typed frames. Pass another codec type as `C` to select a
different byte layout. A blocking
callback may consume simulation time; it runs in a background
delivery task and can be cancelled at its in-weave blocking points when the frame is revoked. A
nonblocking callback must not consume simulation time or reach a blocking point. It can run on the
publisher's own stack frame, only in `publish_now`'s synchronous section, or in a background
delivery task. `nb(cb)` registers the same callable signature as a nonblocking entry; `nb(f)` /
`NonBlocking<F>` makes overload resolution pick that entry, because the `NonBlocking<F>` overload is
more specialized than the unconstrained `F&&`. The "never blocks" promise is not checked at
compile time or at run time. If a nonblocking callback reaches a blocking point inside
`publish_now`, it suspends the publisher's own process; that is a contract violation.

`subscribe_bytes` takes `cb(const std::vector<std::byte>&, const Meta&)` and passes the frame's
encoded bytes; it never reinterprets them as `T`. `ByteCallback` is the stored form of a raw-byte
callback. The entry carries no type filter, so it receives frames of every type tag; a receiver
that accepts several tags selects the decoder arm from `meta.type_tag`. A byte subscriber sees the
frame's encoded view: delivering a typed frame to it (or to
an SV subscriber) requires the publisher type to have a codec. A type without a codec still
delivers directly to typed C++ subscribers, but delivery to a matching byte or SV subscriber throws
`PublishError` ("shuttle: type of topic ... is not encodable; cannot deliver to SV/byte
subscribers"); the target is recorded as a `Failure` and counted `failed`, and its callback does not
run. A wildcard byte
subscription therefore requires every matched typed publisher's type to have a codec.

`publish_now` invokes only nonblocking entries in its synchronous section: when a nonblocking byte
subscriber meets an unencodable type there, the failure is recorded and the exception is then
rethrown
to the publisher at the end of that section. Blocking targets are not in that section: the default
`NowPolicy::defer` hands them to the background chain, `publish_now` itself does not throw for
them, and the failure reaches the caller through `Publication::result()`. `publish_serial` /
`publish_ordered` / `publish_unordered` likewise record the failure on the `Publication`.
`NowPolicy::skip` skips blocking targets before any encoding is attempted.

In the opposite direction, a typed subscriber receiving a `raw_ops` frame throws `PublishError`
with the text "shuttle: frame of topic ... was not materialized as a C++ object (type unbound)".

SV supports neither closures nor function overloading. A subscriber therefore cannot register a
closure whose parameter type follows the published message type, and one `shuttle_sink` class cannot
overload `shuttle_invoke` for different payload types. A callback implements a fixed interface method
whose payload parameter is always the de-typed byte stream: a blocking callback implements
`task shuttle_invoke(payload, meta)`, may consume simulation time, and runs on the background
chain; a nonblocking callback implements `function void shuttle_invoke_nb(payload, meta)`, must not
consume time, and is also invoked inline by `publish_now`. To put two behaviours behind one entry, create two
objects; to give the same object both a blocking and a nonblocking entry, implement both interfaces
and register it twice (two handles, two entries). The broker hands an SV sink raw payload bytes and
`meta`, never a decoded object: a typed subscription (`shuttle_subscriber #(T)`) sets the filter from
`T`, while the callback still decodes the bytes itself. The raw byte entries `shuttle_subscribe_bytes*` have no
type filter and receive frames of every type tag; a receiver that accepts several tags selects the
decoder arm from `meta.type_tag` (see [Type tags](typetag.md)). Unpack with `shuttle_packer #(T)::unpack(payload)` (or name the codec, for example `shuttle_packer #(int, shuttle_codec_i32)::unpack(payload)`)
or handle the bytes directly. Inside a dispatch callback, `shuttle_frame_bytes_(output byte b[])`
pulls the current frame payload as a dynamic byte array; it is valid only during the dispatch body
under the single-active-process invariant, never from an arbitrary SV process.

### Cleanup hook {#cleanup-hook}

The three-argument overloads `subscribe<T, C>(pattern, cb, on_cleanup)`,
`subscribe_bytes(pattern, cb, on_cleanup)`, `shuttle_subscriber #(T)::sub_with_cleanup`, and
`shuttle_subscribe_bytes_with_cleanup` register a blocking
entry plus a cleanup hook. Passing `nb(cb)` together with `on_cleanup` is rejected by a `deleted`
overload. **The hook belongs to the registration and runs once when a frame targeting this subscriber
is revoked while the target is active**. It runs in the revoking process, synchronously, before the
callback task is cancelled at its next in-weave blocking point, with the same payload and metadata
the callback was handed: the typed hook receives `(const T&, const Meta&)` like its callback, the
byte hook receives `(const std::vector<std::byte>&, const Meta&)` with the same encoded byte stream
its callback got (typed frames are encoded, raw frames pass through as-is), and SV hooks receive
the raw payload bytes and metadata (valid only for the call's duration). It must not block, must be
idempotent, and must release whatever the callback acquired. It is only for blocking entries;
there is no nonblocking variant. In SV the hook returns `int`: `0` means success and any nonzero
value is a cleanup failure (reserved for future error codes).

The hook runs before cancellation, so the callback may still be running or holding its
resources: cancellation lets a callback run to the next in-weave blocking point, while a
`weave::shield` span or an out-of-weave blocking region runs to completion rather than unwinding.
Keep hook-owned state separate from state the callback still uses. A hook exception (C++) or a
nonzero SV return is recorded as that target's `Failure` and the target settles `failed`. Revocation does not depend on whether the target
has a cleanup hook: a target without one is revoked the same way, only with no cleanup to run; the
hook only says where cleanup runs. A nonblocking target has no in-weave blocking point,
so a running callback is not interrupted: one revoked before it starts never runs, and one revoked
while active still settles `revoked`.

### Callback lifetime and captures

The registration owns the callback and its captures. C++ erases the callback into a
`std::function`-like object; it must be callable with the stated signature, and captures are copied
or moved into the registration and live until the subscription is destroyed or unsubscribed.

### Counters

`Subscription` (C++) and `shuttle_subscription` (SV) expose three read-only counters:

- `received()` — frames whose outcome for this subscriber was `delivered`.
- `dropped()` — frames whose outcome was not `delivered`: `retired + skipped + failed + revoked`.
- `revoked()` — the `revoked` component of `dropped()`.

`received() + dropped()` counts every frame whose name ∩ type target set included this subscriber.
The counters stay readable after `unsubscribe()`, and reading a snapshot does not affect delivery.
The five terminal outcomes are defined in
[concepts](../concepts.md#publication-every-frame-is-accounted).

## Frame metadata {#frame-metadata}

::: code-group

```cpp [C++]
struct Meta {
  std::string_view topic_name;  // the concrete topic published to, never a pattern
  std::string_view type_tag;    // message type tag (SHUTTLE_REFLECT name / typeid name)
  std::uint64_t topic_seq = 0;  // per-topic sequence number, starts at 1
  std::uint32_t corr_id = 0;    // publisher-assigned correlation id, 0 = uncorrelated
  weave::time_point stamp{};    // weave::now() at publish
};
```

```systemverilog [SystemVerilog]
class shuttle_meta;
  string       topic_name;
  string       type_tag;
  longint      topic_seq;
  longint      stamp;      // simulation time at publish, femtoseconds
  int unsigned corr_id;    // publisher-assigned correlation id, 0 = uncorrelated

  function new(string topic_name, string type_tag, longint topic_seq, longint stamp,
               int unsigned corr_id = 0);
endclass
```

:::

| Field | Meaning |
|---|---|
| `topic_name` | The concrete topic name; a wildcard subscription still sees the real name, not its pattern. |
| `type_tag` | The type tag of the frame's publisher. Equals the type bound to the topic. |
| `topic_seq` | Starts at 1 for each topic and increments once per published frame. All publishers and both languages share one sequence; `(topic_name, topic_seq)` identifies a frame. |
| `corr_id` | `0` for an ordinary `publish_*`; assigned by `Requester`/`shuttle_requester` and echoed by `serve` and SV `shuttle_publisher::reply`. |
| `stamp` | `weave::now()` at publish time. In the frame it is the same instant in femtoseconds; `shuttle_meta::stamp` is that `longint` value. |

C++ `Meta` is a small copyable value; both string views point into broker-owned topic table and
type binding storage, which are stable for the process. `Meta` does not own either string; a caller
that needs an owned copy must copy it. SV subscriptions receive a copy of the `shuttle_meta`
object per delivery.

## Publishing

### Publisher and construction

::: code-group

```cpp [C++]
template <typename T, typename C = Codec<T>>
class Publisher {
 public:
  explicit Publisher(std::string topic);

  Publication publish_now(T msg, NowPolicy policy = NowPolicy::defer) const;
  Publication publish_serial(T msg, Trigger trig = {}) const;
  Publication publish_ordered(T msg, Trigger trig = {}) const;
  Publication publish_unordered(T msg, Trigger trig = {}) const;

  [[nodiscard]] const std::string& topic() const noexcept;
};
```

```systemverilog [SystemVerilog]
class shuttle_publisher #(type T = byte, type C = T);
  function new(string topic);

  function bit valid();
  function string last_error();

  function shuttle_publication publish_now(T msg, int policy = SHUTTLE_NOW_DEFER);
  function shuttle_publication publish_serial(T msg, shuttle_trigger trig = null);
  function shuttle_publication publish_ordered(T msg, shuttle_trigger trig = null);
  function shuttle_publication publish_unordered(T msg, shuttle_trigger trig = null);
  function shuttle_publication reply(T msg, shuttle_meta request);
endclass
```

:::

`Publisher<T, C>` / `shuttle_publisher #(T, C)` binds a concrete topic to value type `T` and
codec type `C`, then publishes frames of that type. In C++ `C` defaults to `Codec<T>`, so a type
with a built-in, reflected or custom codec reaches SV or byte subscribers without naming it,
while a type without one still delivers typed frames within C++. Pass another codec type as `C` to
select a different byte layout, for example `Publisher<std::int32_t, Little32>`. In SV `C` defaults to `T`, so a reflected message class carries its
own codec and a native
scalar names one explicitly, for example `shuttle_publisher #(int, shuttle_codec_i32)`. The type tag
belongs to the value type `T`: C++ resolves it through `TypeTag<T>`, SV through
`shuttle_type_tag #(T)::get()`, whose registry gives built-in scalars canonical names and
receives reflected class type tags automatically, falling back to `$typename(T)` for an unregistered
type (see [Type tags](typetag.md)). The resolved type tag is never empty. It owns no broker state beyond the topic name; the binding and counters live
in the broker. Construction validates the topic as a concrete name (non-empty, no wildcard, no
empty segment) through the broker's type declaration and binds it to the type tag. A topic already
bound to another type tag fails. On the SV side failed construction leaves an invalid handle:
`valid()` is false, `last_error()` holds the reason and publish methods return `null`. Each copy
refers to the same topic; constructing another publisher for
the same topic is allowed because it reuses the binding, and all publishers of a topic share its
sequence and chains.

`publish_*` takes `T msg` by value, then stores one `const T` copy in the frame. A prvalue is moved
into the parameter and then into the frame; an lvalue is copied. Subscribers receive the frame's
`const T&` and must copy if they need one past the callback. The publisher object may be destroyed
immediately after publishing; the frame holds its own `const T` payload and the broker owns the
rest of the frame state. Destroying a publisher does not remove the topic binding or sequence.

On the SV side `C` supplies the static `encode(ref byte q[$], input T o)` and
`decode(const ref byte b[], ref int pos, ref T o)` functions; the [reflection macros](reflection.md)
generate them on a message class, and the built-in scalar codecs supply them for native types. With the
default `C = T`, a reflected class carries its own codec; `shuttle_publisher #(int, shuttle_codec_i32)`
takes the codec from the second parameter instead. The framework packs through `C::encode`, so a
handle class can be null without dereferencing `this`. The resolved type tag is sent on every
publish; the empty type tag and `"*"` are rejected at the DPI boundary (wildcards belong to
subscriptions only).

### Publishing modes and ordering

`publish_now(msg, policy)` performs its synchronous section on the caller's stack. Only
nonblocking-entry targets are invoked there, in registration order. Blocking-entry targets are
partitioned out before the loop and handled per `policy`. The policy looks only at the entry; it
applies whether or not the same topic also has nonblocking subscribers. The nonblocking part is
complete when the call returns.

::: code-group

```cpp [C++]
enum class NowPolicy { reject = 0, skip = 1, defer = 2 };
```

```systemverilog [SystemVerilog]
localparam int SHUTTLE_NOW_REJECT = 0;  // fail: frame not published, error in last_error
localparam int SHUTTLE_NOW_SKIP   = 1;  // skip blocking targets; counted in skipped()
localparam int SHUTTLE_NOW_DEFER  = 2;  // default: hand to the topic's background serial chain
```

:::

- `reject` / `SHUTTLE_NOW_REJECT` — fail before the frame is published; type binding and topic
  sequence number stay untouched. C++ throws `CapabilityError`; SV returns
  `null` and logs only a debug line (a reject is an expected outcome).
- `skip` / `SHUTTLE_NOW_SKIP` — remove those targets from this frame's target set; they are not in
  `subscriber_count()`, are counted only in `skipped()` and in the `skipped` component of
  `dropped()`. The frame is still delivered to the remaining targets.
- `defer` / `SHUTTLE_NOW_DEFER` (the default) — hand those targets to the topic's background
  serial chain (shared with `publish_serial`); the returned handle covers their completion, and
  per-topic background order remains publish-call order. An SV handle is valid for the whole frame,
  including deferred targets.

`publish_now`'s synchronous section records every failing target, keeps attempting the remaining
targets and hands the defer section to the background chain before rethrowing the first exception
to the C++ publisher. No handle is returned to the caller, but the deferred targets still complete.
SV has no exceptions: synchronous targets do not run on blocking entries, and background target
failures are recorded on the returned `shuttle_publication` (`first_error()`, `failed` counters),
not returned by the publish call.

`publish_serial(msg, trig)` enqueues a background frame for the topic's single serial FIFO chain
and returns a handle immediately. The frame has one delivery unit; it waits for the previous
unit on the chain, then invokes this frame's target callbacks one after another in registration
order. Callbacks on the chain therefore never overlap, and frames are delivered in join order
(publish order when the trigger is immediate). Blocking and nonblocking entries are both
supported; a blocking callback runs in the delivery unit and may suspend. A trigger delays when
the frame joins the chain; frames wait without occupying the chain.

`publish_ordered(msg, trig)` starts one background delivery unit per target subscriber and
returns immediately. Units for different subscribers are independent and may overlap; callbacks
to different subscribers in one frame have no order guarantee. Units for the same
`(topic, subscriber)` join that subscriber's serial chain, so that subscriber's `ordered`
frames are delivered in chain order (publish order for immediate triggers). A blocking
callback's unit may suspend independently of other subscribers.

`publish_unordered(msg, trig)` starts one independent background delivery unit per target
subscriber and returns immediately. It joins no chain and records no self-wait dependency:
units from different frames for the same subscriber may overlap and finish in any order, and
callbacks to different subscribers in one frame also have no order guarantee. An `unordered`
unit may overtake or be overtaken by a `serial` / `ordered` frame on the same topic. A trigger
delays only these units' own start.

None of the four publish methods suspends. The only exception is a nonblocking subscriber
violating its contract by reaching a blocking point inside a `publish_now` callback: the
publisher's process then suspends, which is a user error to fix. A background frame with a
trigger waits for `trig` before its delivery unit starts; the publish call itself does not wait.
SV returns `null` and logs an error when the DPI call returns no
positive pub id; that error line carries the reason. Failures of background delivery (callback
exception, decode failure, trigger failure) are not exceptions of the C++ publish call either; they
are recorded on the returned `Publication` as `Failure` records and counted in `failed`. Records are
per target: one subscriber failure does not prevent the other targets from being attempted.

### Self-publish

Under `serial` or `ordered`, publishing to your own topic from a callback and waiting on that new
frame deadlocks by construction; use a different topic or a mailbox, or let the wait site's
self-wait diagnosis end the run. Under `unordered` the inner unit joins no chain and can complete
while the callback waits, so the diagnosis does not fire.

### Replies (SystemVerilog)

`shuttle_publisher::reply(msg, request)` publishes on the publisher's topic as the answer to
`request`: it uses `publish_now` with `SHUTTLE_NOW_SKIP` and writes `request.corr_id` into the
response frame's `Meta::corr_id`. It runs only nonblocking entries synchronously and returns after
that synchronous section. This is the only SV publish path that sets a correlation id;
`publish_now`, `publish_serial`, `publish_ordered` and `publish_unordered` leave it 0 so ordinary
publishers do not deal with correlation.

If the request frame has been revoked, `reply` withholds the answer: it publishes nothing, logs a
debug line, and returns `null`. A failed publish logs an error and returns `null`. Blocking entries
on the response topic are never reply targets and are counted `skipped()`. C++ answers through
`serve` (including its cleanup overload) instead; see [Request and response](requester.md).

## Publication

A handle returned by `publish_now`, `publish_serial`, `publish_ordered` and `publish_unordered`.
It carries the frame's target count and per-outcome counters, its failures and its revocation verb.

::: code-group

```cpp [C++]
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
```

```systemverilog [SystemVerilog]
class shuttle_publication;
  function int id();
  function bit valid();
  function bit done();
  task wait_done(longint timeout_fs = 0);
  function int subscriber_count();
  function int finished();
  function int skipped();
  function int deferred();
  function int retired();
  function int revoked();
  function bit revoke();
  function bit revoke_requested();
  function string first_error();
endclass
```

:::

### Outcomes and invariants

The five terminal outcomes, `deferred`, the counter meanings and the accounting invariants are
defined in [Publication: every frame is accounted](../concepts.md#publication-every-frame-is-accounted).
A type-disjoint subscriber is not a target and appears in no counter.

C++ `failures()` returns the recorded `Failure` records in completion order; each record carries
the subscriber label and the exception. `wait()` returning only means the counters have settled:
inspect `failures()` (or use `result()`) before concluding success. `result()` waits, then
rethows the first recorded exception with `std::rethrow_exception`, or returns if none; the
exception is rethrown as its original type. SV `first_error()` returns the text of the first
subscriber failure, or an empty string if none or on an invalid handle. Failure aggregation is per
handle: read `first_error()` / `failures()` from a handle you kept.

### Handles and waiting

C++ `Publication` owns a `shared_ptr<detail::PubState>`; copies share one frame, so a `revoke()` through a copy
affects the other copies. A default-constructed or moved-from handle is invalid: `valid()` is
false, queries return 0/false/empty, and `wait` / `result` throw
`std::logic_error("shuttle: empty Publication handle")`. SV `valid()` is false for a null or
unpublished handle and stays true after completion; `id()` returns the numeric frame id, or `0` for
an invalid handle; both `subscriber_count()` and `finished()` return 0 on an invalid handle.

C++ `wait()` and `wait(timeout)` first observe `done()`. An already-finished frame returns
immediately (`true` for the bounded form). Otherwise `wait()` blocks until all targets are
terminal, while `wait(timeout)` blocks at most `timeout` and returns `false` when the deadline
expires with targets still active. `timeout <= 0` does not park when the frame is already done; if
the frame is not done, a non-positive deadline times out immediately.

SV `wait_done(timeout_fs)` suspends until completion or the deadline; `0` waits forever. It has no
return status: on timeout or failure it logs an `error`-level line with `first_error()` (or the DPI
error channel when no subscriber text exists), and on a normal or cancelled completion it logs only
a `trace` line. Internally it receives `SHUTTLE_WAIT_OK` (all targets complete, possibly with
failures), `SHUTTLE_WAIT_TIMEOUT`, `SHUTTLE_WAIT_FAILED` (a subscriber failure or internal error)
or `SHUTTLE_WAIT_CANCELLED` (the frame was revoked while this wait was parked). A cancelled wait is
not an error and not a failure; the broker settles the target as revoked. To branch, call `done()`
after it returns and inspect `first_error()` or the counters.

In both languages waiting is a synchronization composite wait; when it parks it is an in-weave
blocking point where cancellation of the owning task by weave throws `weave::CancelledError`.
Outside a task context the wait is ownerless and simply cannot be cancelled. Waiting on a
frame whose completion depends on the waiting task is diagnosed before the first blocking point and
ends the run through `weave::fatal`. This covers the frame's synchronous `publish_now` section, a
frame queued behind the waiting frame's chain, and the waiting delivery task's own frame.

### Revocation

`revoke()` is nonblocking and idempotent. The first call on an active frame moves it into the
revoking state and returns `true` / `1`; once the frame is already terminal or revoking, every
later call returns `false` / `0`, whichever handle it goes through. An invalid SV handle returns
`0` without waiting. Accepted revocation settles every target that has not already reached a
terminal state as `revoked`: a not-started target is dropped immediately, and an active target
stays `revoked` whatever its callback then does — return normally, finish out-of-weave blocking,
or run inside a `weave::shield` span. Only a cleanup hook that fails (a C++ exception or a nonzero SV
return) settles its target `failed` instead. A target settled before acceptance keeps its state, for example `delivered`. Where the
callback is blocked changes only whether weave interrupts its code, not the settlement.

For a running target, the cleanup hook (if one is registered) runs first, then its delivery unit is
cancelled; see [Cleanup hook](#cleanup-hook) for the hook's arguments and constraints. An in-weave
blocking point is where the cancel lands; out-of-weave blocking (plain SV `#delay`, a foreign call)
is not interruptible, so the cancel stays armed until the callback's next in-weave blocking point or
its return. A `weave::shield` span is never cancelled: a callback awaiting its proxy is interrupted
at the await while the span finishes underneath. `revoke_requested()` latches true once revocation
was ever accepted, including after completion. Any answer a revoked SV callback produces is
withheld by `shuttle_publisher::reply`.

Revocation itself is not a delivery failure: a target that settles `revoked` records no `Failure`;
a failing cleanup hook is the exception, described under [Cleanup hook](#cleanup-hook). A callback
task parked in an in-weave wait is cancelled there: C++ unwinds the wait with
`weave::CancelledError`, while the SV bridge records the internal `SHUTTLE_WAIT_CANCELLED` status and
re-arms cancellation on the calling task. The public SV wait task logs only a `trace` line and
returns, and the callback is interrupted at its next in-weave blocking point. Callers read the
result through `revoked()` / `revoke_requested()` and the counters, not through a wait status code.

## Batch revocation, snapshot waits and quiescence waits

Every `*_topic` form in this section (`revoke_topic`, `wait_topic`, `quiesce_topic`) accepts the
same NATS-style topic patterns as a subscription: `*` matches one segment and `>` matches a
trailing tail; the `*_all` forms take no pattern. Pattern syntax and matching are covered under
[Topic and type tag](../concepts.md#topic-and-type-tag). A malformed pattern is rejected before
any frame is touched: C++ throws `TopicPatternError`; SV writes the reason to the error channel,
with `revoke_topic` returning 0 and the wait and quiesce tasks logging an error line and returning
without parking.

::: code-group

```cpp [C++]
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

```systemverilog [SystemVerilog]
function automatic int shuttle_revoke_topic(string pattern);
function automatic int shuttle_revoke_all();

task automatic shuttle_wait_topic(string pattern, longint timeout_fs = 0);
task automatic shuttle_wait_all(longint timeout_fs = 0);

task automatic shuttle_quiesce_topic(string pattern, longint timeout_fs = 0);
task automatic shuttle_quiesce_all(longint timeout_fs = 0);
```

:::

**Revocation**: `revoke_topic` and `revoke_all` snapshot the active frame set at the call and
return how many frames this call newly moved into revoking. Only frames in flight at the call are
affected: future publishes, topic sequence numbers and topic lifetimes are untouched. Neither function waits for cancelled deliveries to unwind. A second call over the same
frames returns 0.

**Snapshot waits**: `wait_topic` and `wait_all` each take one snapshot at the call — the active frames
matching the pattern for `wait_topic`, every active frame for `wait_all` — and wait only for that
snapshot; frames published after it is taken are not in it. `wait_topic` returns the snapshot
size (0 when nothing matches) on the C++ side; the timed forms return `true` when the snapshot
completes and `false` when the deadline expires first. The SV `shuttle_wait_topic` and
`shuttle_wait_all` tasks likewise suspend on the snapshot their own call took; `0` waits forever,
and timeout or failure logs an error. A revoked frame still completes and satisfies the wait.
Failures are not aggregated: read `failures()` / `first_error()` from a handle you kept.
`wait_all` from a delivery callback is fatal because the snapshot always includes the frame being
delivered; `wait_topic` is fatal only when its pattern covers the current frame's concrete topic.
Waiting for an unrelated topic from a callback is legal.

**Quiescence waits**: `quiesce_topic` and `quiesce_all` are not snapshot waits. A pass starts by taking
a fresh snapshot of the matching active frames; an empty snapshot returns the call. Otherwise
the pass waits until every frame in that snapshot completes, and the next pass starts immediately
when that wait returns. The first pass starts at the call, so a frame published while the caller
was parked is not in the current snapshot and is picked up by the next pass. If no new matching
frame is published between the call and the end of the first pass's wait, the first pass covers
exactly the call-time snapshot and the next pass finds no matching frame active, so the call waits
for the same set as a snapshot wait; for the `*_all` forms, every new frame is a matching frame.
The difference from a snapshot wait appears only when a frame is published while the caller is
parked: the next pass sees it and keeps waiting. The return forms do not change: the untimed C++ `wait_topic` returns
the snapshot size while `quiesce_topic` returns `void`. There is no blocking point between an
empty check and the return. The untimed C++ forms can wait forever in a system that keeps publishing; SV timed forms return after the deadline with an
error line. The timed forms return `false` if the deadline expires while a matching frame is
still active; if that last frame completes at the deadline, an empty re-check makes the call
quiet. Quiescence waits cancel and revoke nothing. Self-wait rules match the batch waits:
`quiesce_all` from a delivery callback, or `quiesce_topic` covering the current frame, is fatal
before the first blocking point; an unrelated pattern is legal.

## Introspection (C++)

**Header:** `<shuttle/broker.hpp>`

Read-only broker queries. They never suspend, never mutate state and never validate the topic name
(a malformed or unknown name simply yields no result).

```cpp
namespace shuttle::broker {

struct TopicInfo {
  std::string name;
  std::string type_tag;          // bound type tag (every known topic has one)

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

`topic_info(name)` returns the same snapshot for one known topic, or `std::nullopt` if no topic
with that name exists. A topic entry is created by a type binding, such as constructing a
publisher or registering a concrete typed subscription; it need not have published, and an
entry with no publications reports zero counters. `name` is the concrete topic; `type_tag` is
the type tag the topic is bound to, and every known topic has a binding. Wildcard subscriptions
and byte subscriptions do not create a topic entry.

`published` counts frames published on this topic; `delivered`, `failed`, `retired`, `skipped` and
`revoked` count target outcomes, so a frame with several targets adds once per target.
`dropped = retired + skipped + failed + revoked` holds. `deferred` is the cumulative number of
target deliveries handed to the background serial chain by `publish_now` under `defer`; it is a
routing count, not a terminal outcome, and the same delivery later also counts as one of the
terminal outcomes.

These queries read broker state directly; they are safe from callbacks and from any simulation
process. They do not affect tracing or counters.

## Exceptions

All shuttle-defined exception classes derive from `ShuttleError`, which derives from
`std::runtime_error`; the header is `<shuttle/exception.hpp>`. Every class has an out-of-line
destructor/key function so exceptions thrown in `libshuttle.so` can be caught across a DSO boundary
in `simv`.

Standard-library exceptions also appear: `std::logic_error` for an empty handle
(`Publication::wait`/`result`, `Mailbox::recv`/`try_recv`), `std::invalid_argument` for invalid
topic pairs (`Requester` constructor, `serve`). Weave's `CancelledError` is thrown at in-weave
blocking points when a task is cancelled; it is not a `ShuttleError`. Self-wait and unattachable
waits end the run through `weave::fatal`; no exception class is defined for them. Each topic page
lists the failure conditions and exceptions its API raises.

## Failures

C++ reports errors through exceptions; SV has no exceptions. An SV handle-returning constructor or
factory reports failure by returning `null` or an object whose `valid()` is false; the reason is
logged at error level on the owning simlog logger (`shuttle_requester` and `shuttle_publisher`
also expose it through `last_error()`), and waits report failure/timeout through an error log or an
`ok == 0` output. A successful SV registration is reported once by the broker's `register_sub`; the
SV wrapper adds no duplicate lifecycle line.

| Operation | Condition | C++ | SystemVerilog |
|---|---|---|---|
| Registration | malformed pattern (empty, empty segment, embedded wildcard, non-final `>`) | `TopicPatternError` before state creation | returns `null`, logs an error |
| Registration | empty type tag | — | returns `null`, logs an error; no silent wildcard |
| Typed subscription on a concrete topic | topic already bound to another type tag | `TypeMismatchError` | returns `null`, error logged by the C++ side |
| Callback registration | signature mismatch | compile-time `static_assert` | — |
| `wait`, `result` | invalid C++ handle | `std::logic_error` | — |
| `wait`, `result`, batch waits, quiesce | owning task cancelled while parked | `weave::CancelledError` | cancelled wait is not an error |
| `wait(d)`, `wait_topic(..., d)`, `wait_all(d)` | deadline expires first | `false` | `wait_done` logs an error; batch waits log an error |
| `quiesce_*` timed | deadline expires with a matching frame active | `false` | logs an error |
| `result()` | first recorded subscriber failure | original exception rethrown | — |
| `wait`, `result`, batch wait, quiesce | call can only be completed by its own caller | `weave::fatal` before the first blocking point | `weave::fatal` before the first blocking point |
| `revoke_topic`, `wait_topic`, `quiesce_topic` | malformed pattern | `TopicPatternError` before touching frames | revoke returns 0 with the reason on the error channel; waits log an error |
| `revoke()` | frame terminal or already revoking | returns `false` | returns `0` |
| callback at delivery | callback throws; frame cannot be decoded/materialized; byte subscriber on unencodable type | recorded `Failure`, counted `failed`; `publish_now` rethrows a synchronous nonblocking target's first exception after the section | failure recorded on the publication; SV has no throw |
| cleanup hook at revocation | C++ hook throws; SV hook returns nonzero | recorded `Failure`, target settles `failed` | recorded `Failure`, target settles `failed` |
| `unsubscribe()` | called on a running or in-flight frame | that target settles `retired`, no `Failure` | that target settles `retired`, no `Failure` |
| `Publisher<T, C>(topic)` | empty, malformed or wildcard topic name | `TopicPatternError` | `valid() == false`, error logged, reason in `last_error()` |
| `Publisher<T, C>(topic)` | topic already bound to another type tag | `TypeMismatchError` | `valid() == false`, error logged, reason in `last_error()` |
| `publish_now` | blocking target present with `reject` / `SHUTTLE_NOW_REJECT` | `CapabilityError` before frame publication | returns `null`, debug line |
| `publish_now` | synchronous callback throws; nested `publish_now` deeper than `kMaxNowDepth` (8) | `PublishError` for the depth bound; otherwise first subscriber exception rethrown after all targets and defer handoff | — |
| `publish_now` / background publish | payload cannot be encoded for a byte or SV subscriber | nonblocking target in `publish_now`: `PublishError` rethrown after the sync section; deferred/blocking and background targets: recorded `Failure`, rethrown by `result()` | failure recorded on the publication |
| `publish_serial` / `publish_ordered` / `publish_unordered` | DPI returns no positive pub id | — | returns `null`, logs an error |
| `reply` with a revoked request | request frame revoked | — | withholds the answer, logs a debug line, returns `null` |
| `wait_done` | timeout or failure | — | logs `error`; normal/cancelled completion logs `trace` |

Error-level lines mark failures the caller might otherwise miss: failed registration,
`publish_serial` / `publish_ordered` / `publish_unordered` failure, `wait_done` timeout/failure,
batch wait/quiesce timeout/failure, mailbox decode/free errors, `fire()` on a built-in trigger.
`debug`/`trace` lines cover lifecycle and hot-path events; enable them with
`SIMLOG_LEVEL="shuttle*=debug"`. Subscriber handles in diagnostics are `sv sid N`; C++ handles are
`cpp sub N`. A self-wait is diagnosed before the first blocking point and ends the run through
`weave::fatal`; no SV status represents it. `shuttle_sink_nb::shuttle_invoke_nb` reaching a blocking point
inside `publish_now` suspends the publisher's process, violating the nonblocking entry contract.

## Example

::: code-group

```cpp [C++]
auto s1 = shuttle::subscribe<UartTx>("uart0.tx",
    [](const UartTx& tx, const shuttle::Meta& m) { /* blocking entry */ });

auto s2 = shuttle::subscribe<UartTx>("uart0.*",
    shuttle::nb([](const UartTx& tx, const shuttle::Meta& m) { /* nonblocking entry */ }));

auto s3 = shuttle::subscribe_bytes("uart0.>",
    [](const std::vector<std::byte>& bytes, const shuttle::Meta& m) { /* raw */ });

auto s4 = shuttle::subscribe<UartTx>("uart0.tx",
    [](const UartTx&, const shuttle::Meta&) { /* may suspend */ },
    [](const UartTx&, const shuttle::Meta&) { /* cleanup: must not block */ });

auto s5 = shuttle::subscribe_bytes("uart0.>",
    [](const std::vector<std::byte>&, const shuttle::Meta&) { /* may suspend */ },
    [](const std::vector<std::byte>&, const shuttle::Meta&) { /* cleanup: must not block */ });

shuttle::Publisher<UartTx> pub("uart0.tx");
auto h0 = pub.publish_now(msg);                    // NowPolicy::defer default
auto h1 = pub.publish_now(msg, shuttle::NowPolicy::skip);
auto h2 = pub.publish_serial(msg);                 // immediate trigger
auto h3 = pub.publish_serial(msg, shuttle::after(ev));
auto h4 = pub.publish_ordered(msg, shuttle::after(10_us));
auto h5 = pub.publish_unordered(msg, shuttle::after(10_us));

if (!h0.wait(1_ms)) { /* deadline */ }
if (!h0.failures().empty()) {
  for (const auto& f : h0.failures()) { /* f.subscriber, f.error */ }
}
if (h0.revoke()) { /* this call moved the frame into revoking */ }

// Snapshot waits and quiescence
std::size_t n = shuttle::wait_topic("uart0.*"); // frames active at the call
if (!shuttle::wait_all(1_ms)) { /* still busy */ }
shuttle::quiesce_topic("uart0.*");

for (const auto& info : shuttle::broker::topics()) {
  // inspect each topic snapshot
}
if (auto info = shuttle::broker::topic_info("uart0.tx"); info.has_value()) {
  // counters and topic metadata
}
```

```systemverilog [SystemVerilog]
class TxSink implements shuttle_sink;
  virtual task shuttle_invoke(const ref byte payload[], input shuttle_meta meta);
    UartTx tx = shuttle_packer #(UartTx)::unpack(payload);
    // may consume simulation time
  endtask
endclass

shuttle_subscription s1 = shuttle_subscriber #(UartTx)::sub("uart0.tx", new TxSink());
if (s1 == null) $fatal(1, "shuttle_subscriber sub failed");

shuttle_publisher #(UartTx) pub = new ("uart0.tx");
shuttle_publication h0 = pub.publish_now(tx);       // SHUTTLE_NOW_DEFER default
shuttle_publication h1 = pub.publish_now(tx, SHUTTLE_NOW_SKIP);
shuttle_publication h2 = pub.publish_serial(tx);    // immediate trigger
shuttle_publication h3 = pub.publish_serial(tx, shuttle_trigger::after_delay(weave_us(2)));

if (h0 != null) begin
  h0.wait_done(weave_ms(1));
  if (h0.first_error() != "") begin
    // inspect first_error()
  end
  void'(h0.revoke());
end
```

:::
