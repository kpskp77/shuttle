# C++ API

The C++ public surface lives under `include/shuttle/`. Include `<shuttle/shuttle.hpp>` for the
whole surface, or one header directly. The headers are layered `types` → `exception` → `meta` →
`codec` → `trigger` → `gate` → `publication` → `subscription` → `publisher` → `mailbox` →
`requester` → `broker`; dependencies point downwards only.

This page is the reference for every public C++ symbol: signature, scheduling and cancellation
contract, failure modes and counters. The SystemVerilog twin is the [SV API](sv.md).

## Types

**Header:** `<shuttle/types.hpp>`

The small vocabulary shared by the rest of the API: callback entry kind, `publish_now` policy,
mailbox backlog options and the raw byte callback type.

### At a glance

| Symbol | Suspends | Cancellable | Failures |
|---|---|---|---|
| `enum class Capability` | no | — | — |
| `enum class NowPolicy` | no | — | — |
| `nb(F&&)` / `NonBlocking<F>` | no | — | — (contract violation if it reaches a blocking point inside `publish_now`) |
| `enum class OverflowPolicy` | no | — | — |
| `SubOptions` | no | — | — (invalid combinations are rejected by `mailbox<T>`) |
| `ByteCallback` | no | — | — |

```cpp
enum class Capability { blocking, nonblocking };
enum class NowPolicy { reject = 0, skip = 1, defer = 2 };
enum class OverflowPolicy { block, drop_oldest, drop_newest, reject };

template <typename F>
struct NonBlocking { F fn; };
template <typename F>
NonBlocking<std::decay_t<F>> nb(F&& f);

struct SubOptions {
  std::size_t max_pending = 0;                    // 0 = unbounded
  OverflowPolicy overflow = OverflowPolicy::block; // used only when max_pending > 0
};

using ByteCallback = std::function<void(const std::vector<std::byte>&, const Meta&)>;
```

**`Capability`** names the entry of one registration. `blocking` means the callback may consume
simulation time and runs only from a background delivery task (`publish_serial`,
`publish_ordered`, `publish_unordered`, or the defer leg of `publish_now`). `nonblocking` means
the callback is a plain function that must not suspend; it is invoked inline by `publish_now`'s
synchronous section and also by `publish_serial` / `publish_ordered` / `publish_unordered`. The
entry is fixed by the registering call, not stored in `SubOptions`.

**`NowPolicy`** describes what `publish_now` does with targets whose entry is `blocking` (they
cannot be called on the publisher's stack):

- `reject` — throw `CapabilityError` before the frame is published; type binding, topic sequence
  number and retained state stay untouched.
- `skip` — remove those targets from this frame's target set; they are not in
  `subscriber_count()`, are counted only in `skipped()` and in the `skipped` component of
  `dropped()`. The frame is still delivered to the remaining targets.
- `defer` (the default) — hand those targets to the topic's background serial chain (shared with
  `publish_serial`); the returned `Publication` covers their completion, and per-topic background
  order remains publish-call order.

The policy looks only at the entry; it applies whether or not the same topic also has
nonblocking subscribers.

**`nb(f)` / `NonBlocking<F>`** marks a callback as nonblocking for overload resolution: the
`NonBlocking<F>` overload is more specialized than the unconstrained `F&&` overload, so the entry
is carried by the argument's type. The "never blocks" promise is not checked at compile time or at
run time. If a nonblocking callback reaches a blocking point inside `publish_now`, it suspends the
publisher's own process; that is a contract violation.

**`OverflowPolicy`** is used only by mailboxes (plain subscriptions have no per-subscriber queue,
so `SubOptions` fields are ignored there). `block` is not expressible for a mailbox and is
rejected when a bounded mailbox is constructed; `drop_oldest` evicts the oldest queued item and
counts it; `drop_newest` discards the incoming item and counts it; `reject` throws
`MailboxOverflowError` from the delivery callback, which becomes that subscriber's `Failure` and
counts in the `failed` component of `dropped` (for `publish_now` the exception also reaches the
publisher).

**`SubOptions`** is passed to `subscribe*` and always accepted; only `mailbox` / `mailbox_bytes`
honour `max_pending` and `overflow`. `max_pending == 0` means unbounded. A bounded mailbox must
not use `OverflowPolicy::block`.

**`ByteCallback`** is the stored form of a raw-byte callback: `void(const std::vector<std::byte>&,
const Meta&)`.

### Failures

| Operation | Condition | Result |
|---|---|---|
| `subscribe<T>(topic, cb)` and friends | callback does not match the declared signature | compile-time `static_assert` |
| `subscribe<T>(topic, nb(cb))` / `shuttle_sink_nb` | callback reaches a blocking point inside `publish_now` | contract violation: the publisher's process suspends |
| `mailbox<T>(pattern, opts)` / `mailbox_bytes(pattern, opts)` | bounded mailbox with `OverflowPolicy::block` | `std::invalid_argument` (`shuttle: a bounded mailbox needs OverflowPolicy::drop_oldest, drop_newest or reject — the delivery callback must not block (OverflowPolicy::block)`) |
| `NowPolicy::reject` with a blocking target | `publish_now` | `CapabilityError` (`shuttle: publish_now met N subscriber(s) with a blocking entry ...`) |

## Metadata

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

| Field | Contract |
|---|---|
| `topic_name` | The concrete topic name; a wildcard subscription still sees the real name, not its pattern. |
| `type_tag` | The tag of the frame's publisher. Equals the type bound to the topic. |
| `topic_seq` | Starts at 1 for each topic and increments once per published frame. All publishers and both languages share one sequence; `(topic_name, topic_seq)` identifies a frame. |
| `corr_id` | `0` for an ordinary `publish_*`; assigned by `Requester`/`shuttle_requester` and echoed by `serve` and SV `shuttle_publisher::reply`. It lives in the frame header, not in the payload. |
| `stamp` | `weave::now()` at publish time. On the wire it is the same instant in femtoseconds; `shuttle_meta::stamp` is that `longint` value. |

**Lifetime and ABI:** both views point into the broker's topic table and type binding, which are
stable for the process. They are not owned by `Meta` and must not be stored past the callback if
the caller needs an owned copy. `include/shuttle/meta.hpp` is part of the ABI; an upgrade of
`libshuttle.so` still requires recompiling translation units against the new headers.

**Failures:** none. Accessing the fields never reaches a blocking point and cannot throw.

## Codec

**Header:** `<shuttle/codec.hpp>`

Every message that crosses a language boundary, is delivered to a byte subscriber, or is stored in
a mailbox must be encodable. The codec is the byte-for-byte contract between C++ and the SV
`sv/shuttle/codec.svh` classes.

### At a glance

| Symbol | Suspends | Cancellable | Failures |
|---|---|---|---|
| `Writer` | no | — | `PublishError` when `encode` hits a length limit |
| `Reader` | no | — | `DecodeError` on an out-of-bounds or malformed read |
| `Codec<T>` | no | — | `DecodeError` on decode; compile-time `has_codec_v` |
| `encode<T>(v)` | no | — | `PublishError` (length limit) |
| `decode<T>(bytes)` | no | — | `DecodeError` (truncated / trailing / malformed) |
| `type_tag_of<T>()` | no | — | never throws |
| `SHUTTLE_REFLECT` / `SHUTTLE_REFLECT_DERIVED` | no | — | compile-time field limit / invalid field type |

### Byte layout

Fields are encoded in declaration order with no names, tags or padding:

| Type | Encoding |
|---|---|
| `bool` | one byte, `0` or `1` |
| `u8` / `u16` / `u32` / `u64` | big-endian unsigned integer of that width |
| `i8` / `i16` / `i32` / `i64` | big-endian two's-complement integer |
| `float` / `double` | IEEE-754 bit pattern, big-endian |
| `std::string` | big-endian `u32` byte count followed by the bytes |
| `std::vector<T>` | big-endian `u32` element count followed by the encoded elements |
| `std::array<T, N>` | `N` elements inline, no length prefix |
| enum | encoded by `std::underlying_type_t<T>` |
| nested reflected struct | its fields recursively inline, no length prefix |

`SHUTTLE_REFLECT` supports at most 64 fields. `SHUTTLE_REFLECT_DERIVED` adds the base subobject
first through `Codec<Base>::encode`, then the derived fields; single public inheritance only. A
chain composes as `Base` → `Derived` → `Leaf`. For a pass-through type with no own fields or
multiple inheritance, write a `Codec` specialization by hand.

### Signatures

```cpp
class Writer {
 public:
  void u8(std::uint8_t v);
  void u16(std::uint16_t v);
  void u32(std::uint32_t v);
  void u64(std::uint64_t v);
  void raw(const std::byte* p, std::size_t n);
  void reserve(std::size_t n);
  [[nodiscard]] std::size_t size() const noexcept;
  [[nodiscard]] const std::vector<std::byte>& buf() const noexcept;
  [[nodiscard]] std::vector<std::byte> take();
};

class Reader {
 public:
  explicit Reader(const std::vector<std::byte>& bytes);
  Reader(const std::byte* p, std::size_t n);
  [[nodiscard]] std::uint8_t u8();
  [[nodiscard]] std::uint16_t u16();
  [[nodiscard]] std::uint32_t u32();
  [[nodiscard]] std::uint64_t u64();
  void raw(std::byte* dst, std::size_t n);
  [[nodiscard]] bool eof() const noexcept;
  [[nodiscard]] std::size_t remaining() const noexcept;
};

template <typename T, typename Enable = void>
struct Codec {
  static constexpr bool available = false;
};

template <typename T>
inline constexpr bool has_codec_v = Codec<T>::available;

template <typename T>
std::vector<std::byte> encode(const T& v);

template <typename T>
T decode(const std::vector<std::byte>& bytes);

template <typename T>
std::string type_tag_of();

#define SHUTTLE_REFLECT(Type, ...)
#define SHUTTLE_REFLECT_DERIVED(Type, BaseType, ...)
```

### Contracts

- **`Writer`** appends in big-endian order. `raw(p, n)` copies `n` bytes from `p`; `p` must point
  to a valid array of at least `n` bytes. `reserve` is a capacity hint only. `take()` moves the
  accumulated buffer out; the writer is then reusable for a new buffer.
- **`Reader`** holds a non-owning pointer to the caller's storage; the caller must keep that
  storage alive for every read. Each multi-byte read checks the remaining size before advancing
  and throws `DecodeError("shuttle: decode out of bounds (byte stream too short)")`; the cursor
  does not advance on a failed read. `raw(dst, n)` copies into `dst`. `eof()` is true when
  `remaining() == 0`.
- **`Codec<T>`** is the customization point. A specialization sets `available = true`,
  `encode(Writer&, const T&)` and `decode(Reader&)`. `has_codec_v<T>` is the compile-time check;
  `encode` / `decode` `static_assert` it. Built-in specializations cover `bool`, integral types,
  floating point, strings, enums, `std::vector`, `std::array` and registered structs.
- **`encode<T>(v)`** writes a fresh `std::vector<std::byte>`. A string longer than `UINT32_MAX`
  bytes or a vector with more than `UINT32_MAX` elements throws `PublishError` with the
  `shuttle: string length exceeds uint32 length limit` or `shuttle: vector element count exceeds
  uint32 length limit` message. Allocation failure is the usual `std::bad_alloc`.
- **`decode<T>(bytes)`** constructs a default `T`, decodes from a cursor at offset 0, then
  requires the cursor to be at the end: trailing bytes throw `DecodeError("shuttle: trailing extra
  bytes after decode")`. A truncated read, a vector count larger than the remaining bytes, an
  unknown enum value with no valid representation, and a malformed nested message throw
  `DecodeError`. For `std::string`, a declared length greater than `remaining()` throws
  `DecodeError("shuttle: string length exceeds remaining bytes")`.
- **`type_tag_of<T>()`** returns `Codec<T>::tag()` when the specialization defines a tag, else
  `typeid(T).name()`. Only the `SHUTTLE_REFLECT` / `SHUTTLE_REFLECT_DERIVED` tag is portable:
  it is the stringified struct name, and the SV `type_tag` must equal it for cross-language
  delivery. A type without reflection still works on pure-C++ topics through its `typeid` spelling,
  but that spelling is compiler-dependent and must not be used across a language boundary.
- **`SHUTTLE_REFLECT(Type, fields...)`** must appear at global scope after the complete definition
  of `Type`. It generates the `Codec<Type>` specialization with `available = true`,
  `tag = #Type`, `encode` in declaration order and `decode` producing a default-constructed
  `Type`. Up to 64 fields are supported. Each field type must itself have a codec (built-in or
  reflected).
- **`SHUTTLE_REFLECT_DERIVED(Type, BaseType, fields...)`** also appears at global scope after both
  definitions, with a single public base. It encodes `Codec<BaseType>::encode` first and then the
  listed fields, and decodes the base through `static_cast<BaseType&>(obj)` before the own fields.
  It requires at least one own field in the macro list; an empty list is not a valid invocation.
- A field's byte layout is fixed by its codec, not by its C++ declaration spelling. Using
  `SHUTTLE_REFLECT` on a field whose codec is missing fails at compile time.

### Example

```cpp
struct UartTx {
  std::uint32_t addr;
  std::uint32_t data;
};
SHUTTLE_REFLECT(UartTx, addr, data)

struct ExtendedTx : UartTx {
  std::string tag;
};
SHUTTLE_REFLECT_DERIVED(ExtendedTx, UartTx, tag)

// Type tag is "ExtendedTx"; default-constructible as required by decode.
std::vector<std::byte> wire = shuttle::encode(ExtendedTx{{0x1000, 0xdeadbeef}, "boot"});
ExtendedTx back = shuttle::decode<ExtendedTx>(wire);
```

### Failures

| Operation | Condition | Result |
|---|---|---|
| `Reader::*`, `decode<T>` | read past the end / truncated nested value | `DecodeError` |
| `decode<T>` | bytes remain after the value | `DecodeError("shuttle: trailing extra bytes after decode")` |
| `encode<T>` | string > `UINT32_MAX` bytes or vector > `UINT32_MAX` elements | `PublishError` |
| `decode<T>` | type has no codec | compile-time `static_assert` |
| `SHUTTLE_REFLECT` | more than 64 fields, missing field codec | compile time |
| `SHUTTLE_REFLECT_DERIVED` | no own fields, non-public/multiple base, base has no codec | compile time |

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

## Publication

**Header:** `<shuttle/publication.hpp>`

A `Publication` is the completion handle of one frame. Every `publish_now`, `publish_serial`,
`publish_ordered` and `publish_unordered` returns one. It carries the frame's target count and
per-outcome counters, its failures and its revocation verb.

### At a glance

| Symbol | Suspends | Cancellable | Failures |
|---|---|---|---|
| `Publication()` | no | — | — (invalid handle) |
| `Publication::valid()` | no | — | never throws |
| `Publication::wait()` | yes, until finished | yes | `std::logic_error` on invalid handle; `weave::fatal` on self-wait |
| `Publication::wait(duration)` | bounded | yes | `std::logic_error` on invalid handle; returns `false` on timeout |
| `Publication::done()` | no | — | never throws (invalid handle returns `false`) |
| `Publication::result()` | yes, until finished | yes | `std::logic_error` on invalid handle; rethrows first `Failure`; `weave::fatal` on self-wait |
| `Publication::subscriber_count()` | no | — | never throws (invalid handle returns 0) |
| `Publication::finished()` / `skipped()` / `deferred()` / `retired()` / `revoked()` | no | — | never throws (invalid handle returns 0) |
| `Publication::revoke()` | no | — | — (idempotent; false if terminal/already revoking) |
| `Publication::revoke_requested()` | no | — | never throws (invalid handle returns `false`) |
| `Publication::failures()` | no | — | never throws (copy of the recorded list) |
| `revoke_topic(pattern)` / `revoke_all()` | no | — | `TopicPatternError` for a malformed pattern |
| `wait_topic(pattern)` / `wait_all()` | yes, over the call-time snapshot | yes | `TopicPatternError`; `weave::fatal` on self-wait |
| `wait_topic(pattern, timeout)` / `wait_all(timeout)` | bounded | yes | same; returns `false` on timeout |
| `quiesce_topic(pattern)` / `quiesce_all()` | yes, loop over fresh snapshots | yes | `TopicPatternError`; `weave::fatal` on self-wait |
| `quiesce_topic(pattern, timeout)` / `quiesce_all(timeout)` | bounded | yes | same; returns `false` if still busy at deadline |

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

Invariants: `finished() <= subscriber_count()`, `done() == (finished() == subscriber_count())`,
and `subscriber_count() + skipped()` is the complete set of name ∩ type targets at snapshot.
`subscriber_count()` excludes `skipped()`; `finished()` counts every terminal outcome.
`delivered = finished - retired - revoked - failed`. Topic and subscriber counters obey
`dropped = retired + skipped + failed + revoked`.

`failures()` returns the recorded `Failure` records in completion order; each record carries the
subscriber label and the exception. A subscriber failure never prevents other subscribers from
being attempted. `wait()` returning only means the counters have settled: inspect `failures()` (or
use `result()`) before concluding success. `result()` waits, then rethrows the first recorded
exception (`std::rethrow_exception`), or returns if none. The exception is rethrown as its
original type.

### Contracts

- **Handle sharing.** `Publication` owns a `shared_ptr<Impl>`; copies share one frame, so a
  `revoke()` through a copy affects the other copies. A default-constructed or moved-from handle
  is invalid: `valid()` is false, queries return 0/false/empty, `wait`/`result` throw
  `std::logic_error("shuttle: empty Publication handle")`.
- **`wait()` vs `wait(timeout)`.** Both first observe `done()`: an already-finished frame returns
  immediately (`true` for the bounded form). Otherwise `wait()` blocks until all targets are
  terminal; `wait(timeout)` blocks at most `timeout` and returns `false` when the deadline expires
  with targets still active. Waiting is a synchronization composite wait; when it parks it is an
  in-weave blocking point and can throw `CancelledError` if the owning task is cancelled. Outside a
  task context the wait is ownerless and simply cannot be cancelled. `timeout <= 0` does not park
  when the frame is already done; if not done a non-positive deadline times out immediately.
- **Self-wait is fatal.** Waiting on a frame whose completion depends on the waiting task (the
  frame's synchronous `publish_now` section, a frame queued behind the waiting frame's chain, or
  the waiting delivery task's own frame) is diagnosed before the first blocking point and ends the
  run through `weave::fatal`.
- **Revocation.** `revoke()` is nonblocking and idempotent. It returns `true` only when this call
  newly accepted revocation; it returns `false` if the frame is already terminal or already
  revoking. Accepted revocation takes effect against every active target: not-started targets are
  dropped, running targets get their cleanup hook (if registered) and are cancelled at their next
  in-weave blocking point. In out-of-weave blocking (plain SV `#delay`, a foreign call) the cancel
  stays armed and lands at the callback's next in-weave blocking point, or the target settles
  `revoked` if the callback returns without another one; a `weave::shield` span is never cancelled
  — a callback awaiting its proxy is interrupted at the await while the span finishes underneath —
  and a callback that never enters another blocking point still settles `revoked`. Revocation
  outranks completion; a target already finished before acceptance stays `delivered`.
  `revoke_requested()` latches true once revocation was ever accepted, including after completion.
- **Cleanup hook and revocation.** The cleanup hook runs in the revoking process, synchronously,
  before `Task::cancel`; it must not block, must be idempotent, and receives the frame's payload
  and `Meta`. If the hook throws, that is recorded as the target's `Failure` and the target
  settles `failed`. The hook may run while a shielded callback span is still consuming resources;
  keep hook-owned state separate from shielded state.
- **Batch revocation** (`revoke_topic` / `revoke_all`) snapshots the active frame set at the call
  and returns how many frames this call newly moved into revoking. A pattern goes through the
  subscription-pattern validator; a malformed pattern throws `TopicPatternError` before any frame
  is touched. Only frames in flight at the call are affected: future publishes, retained values,
  topic sequence numbers and topic lifetimes are untouched. Neither function waits for cancelled
  deliveries to unwind.
- **Batch waits** (`wait_topic` / `wait_all`) take a snapshot of the active frames at the call and
  wait only for that snapshot; frames published after the snapshot is taken are not in it.
  `wait_topic` returns the snapshot size (0 when nothing matches); the timed forms return `true`
  when the snapshot completes and `false` when the deadline expires first. A revoked frame still
  completes and satisfies the wait. Failures are not aggregated: read `failures()` from a handle
  you kept. `wait_all` from a delivery callback is fatal because the snapshot always includes the
  frame being delivered; `wait_topic` is fatal only when its pattern covers the current frame's
  concrete topic. Waiting for an unrelated topic from a callback is legal.
- **Quiescence** (`quiesce_topic` / `quiesce_all`) is not a snapshot wait. Each pass takes a fresh
  snapshot and waits for it; a new frame published while the caller was parked is picked up by
  the next pass. It returns when a pass sees an empty matching set; there is no blocking point
  between that check and the return. The untimed form returns `void` and can wait forever in a system that
  keeps publishing; the timed form returns `false` if the deadline expires while a matching frame
  is still active (even if the last frame completes in the same instant, an empty re-check makes
  it quiet). Quiescence cancels and revokes nothing. Self-wait rules match the batch waits:
  `quiesce_all` from a delivery callback, or `quiesce_topic` covering the current frame, is fatal
  before the first blocking point; an unrelated pattern is legal.
- **Failure composition.** `publish_now`'s synchronous section records every failing target, keeps
  attempting the remaining targets and hands the defer section to the background chain before
  rethrowing the first exception to the publisher; no handle is returned to the caller, but the
  deferred targets still complete. `publish_serial` / `publish_ordered` / `publish_unordered`
  never throw a subscriber failure to the caller; it is recorded in `failures()` and counted in
  `failed`.
  `result()` rethrows only the first record; the rest remain visible in `failures()` and the
  counters.

### Failures

| Operation | Condition | Result |
|---|---|---|
| `wait()`, `wait(d)`, `result()` | invalid handle | `std::logic_error` |
| `wait()`, `wait(d)`, `result()`, batch waits, quiesce | owning task cancelled while parked | `weave::CancelledError` |
| `wait(d)`, `wait_topic(..., d)`, `wait_all(d)` | deadline expires first | `false` |
| `quiesce_topic(..., d)`, `quiesce_all(d)` | deadline expires with a matching frame active | `false` |
| `result()` | first recorded subscriber failure | original exception rethrown |
| `wait` / `result` / batch wait / quiesce | call can only be completed by its own caller | `weave::fatal` before the first blocking point |
| `revoke_topic`, `wait_topic`, `quiesce_topic` | malformed pattern | `TopicPatternError` before touching frames |
| `revoke()` | frame terminal or already revoking | returns `false` (not an error) |

### Example

```cpp
auto h = pub.publish_serial(msg);         // or publish_now / publish_ordered / publish_unordered
if (!h.wait(1_ms)) { /* deadline */ }
if (!h.failures().empty()) {
  for (const auto& f : h.failures()) { /* f.subscriber, f.error */ }
}
if (h.revoke()) { /* this call newly accepted revocation */ }

// Snapshot waits
std::size_t n = shuttle::wait_topic("uart0.*"); // frames active at the call
if (!shuttle::wait_all(1_ms)) { /* still busy */ }

// Quiescence: loops over fresh snapshots
shuttle::quiesce_topic("uart0.*");
```

## Subscription

**Header:** `<shuttle/subscription.hpp>`

`Subscription` is the handle of one registered callback; the free functions create it. One
registration is one subscriber and fixes one callback entry.

### At a glance

| Symbol | Suspends | Cancellable | Failures |
|---|---|---|---|
| `Subscription()` | no | — | — (invalid handle) |
| `Subscription::~Subscription()` | no | — | — (last handle auto-unsubscribes) |
| `Subscription::valid()` | no | — | never throws |
| `Subscription::unsubscribe()` | no | — | — (idempotent; safe on invalid handle) |
| `Subscription::topic()` / `capability()` / `received()` / `dropped()` / `revoked()` | no | — | require a valid handle |
| `subscribe<T>(topic, cb, opts)` | no | — | `TopicPatternError`; `TypeMismatchError`; `PublishError` only at delivery |
| `subscribe<T>(topic, nb(cb), opts)` | no | — | same (entry is nonblocking) |
| `subscribe_bytes(topic, cb, opts)` | no | — | `TopicPatternError`; `PublishError` at delivery for unencodable frames |
| `subscribe_with_cleanup<T>(topic, cb, on_cleanup, opts)` | no | — | `TopicPatternError`; `TypeMismatchError`; hook failure recorded at revocation |

```cpp
class Subscription {
 public:
  Subscription() = default;
  ~Subscription();
  [[nodiscard]] bool valid() const;
  void unsubscribe();

  [[nodiscard]] const std::string& topic() const;
  [[nodiscard]] Capability capability() const;
  [[nodiscard]] std::uint64_t received() const;
  [[nodiscard]] std::uint64_t dropped() const;
  [[nodiscard]] std::uint64_t revoked() const;
};

template <typename T, typename F>
Subscription subscribe(std::string topic, F&& cb, SubOptions opts = {});
template <typename T, typename F>
Subscription subscribe(std::string topic, NonBlocking<F> cb, SubOptions opts = {});
template <typename F>
Subscription subscribe_bytes(std::string topic, F&& cb, SubOptions opts = {});
template <typename F>
Subscription subscribe_bytes(std::string topic, NonBlocking<F> cb, SubOptions opts = {});
template <typename T, typename F, typename R>
Subscription subscribe_with_cleanup(std::string topic, F&& cb, R&& on_cleanup,
                                    SubOptions opts = {});
```

### Contracts

- **Handle sharing and lifetime.** `Subscription` owns a `shared_ptr<Impl>`. Copies share the
  registration; the last destructor unsubscribes. `unsubscribe()` is idempotent and explicitly
  ends the registration; `valid()` stays true after `unsubscribe()` so the counters and `topic()`
  remain readable, while a default-constructed handle has `valid() == false`. All member
  functions other than `valid()` require a valid handle (the library does not guard against an
  empty `Subscription`).
- **No deliveries after unsubscribe.** `unsubscribe()` takes effect immediately: a frame already
  snapshotted with this subscriber, whose callback has not started, ends `retired` (counted in
  `dropped`, never `delivered`, no `Failure`). A callback already running finishes normally unless
  the frame is revoked separately. Removing a subscription does not remove earlier frames from
  their snapshots.
- **Patterns.** `subscribe*` accepts a subscription pattern: `*` matches exactly one segment, `>`
  is the terminal segment and matches one or more trailing segments. A malformed pattern (empty,
  empty segment, embedded wildcard, non-terminal `>`) throws `TopicPatternError` before any
  subscriber or type binding is created. `topic()` returns the pattern verbatim.
- **Type binding.** A typed subscription to a concrete topic also declares that topic's type
  binding (exactly like constructing `Publisher<T>`), so a mismatch with an existing binding
  throws `TypeMismatchError`. A wildcard typed subscription is not checked early: type filtering
  is per frame at target-set snapshot, and a type-disjoint frame never targets it. A raw-byte
  subscription has an empty filter tag, matches every type tag and never declares a type binding.
- **Typed callback.** `subscribe<T>` requires `cb(const T&, const Meta&)`; the callable is invoked
  with the frame's `const T&` and `Meta`. It does not copy `T`. A blocking callback may consume
  time; it runs in a background delivery task and can be cancelled at its in-weave blocking
  points when the frame is revoked. The nonblocking overload via `nb(cb)` stores the same signature
  but invokes it synchronously inside `publish_now`'s synchronous section; the callback must not
  reach a blocking point.
- **Byte callback.** `subscribe_bytes` takes `cb(const std::vector<std::byte>&, const Meta&)` and
  passes the frame's encoded bytes; it never reinterprets them as `T`. Delivering a typed frame to
  a byte subscriber requires the publisher type to have a codec. A type without a codec still
  delivers directly to typed C++ subscribers, but delivering it to a byte subscriber or an SV
  subscriber throws `PublishError` ("frame ... was not materialized as a C++ object"). For
  `publish_now` this reaches the publisher; for background publishing it is recorded as that
  target's `Failure` and counted `failed`.
- **Cleanup hook.** `subscribe_with_cleanup<T>` registers a blocking entry plus the hook
  `on_cleanup(const T&, const Meta&)`. The hook is a property of the registration, runs once when
  a frame targeting this subscriber is revoked while the target is active, in the revoking process
  before the callback task is cancelled at its next in-weave blocking point, with the same payload
  and metadata the callback was handed. It must not block, must be idempotent, and must release
  whatever the callback acquired. It is only for blocking entries; there is no nonblocking
  variant. The hook runs before cancellation, so it may race with state a shielded callback span
  still uses; keep those resources separate or treat the release as a hint. A hook exception is
  recorded as that target's `Failure` and the target settles `failed`.
- **SubOptions on plain subscriptions.** The broker stores no per-subscriber queue for
  `subscribe*`; `max_pending` and `overflow` are accepted for interface uniformity and currently
  ignored. `Mailbox` / `mailbox_bytes` is the API that honours them. Invalid options are therefore
  not diagnosed by `subscribe`; they are diagnosed when a mailbox is constructed.
- **Callback storage.** The callback is type-erased into `std::function`-like storage; it must be
  callable with the stated signature. Captures are copied/moved into the registration and live
  until the subscription is destroyed or unsubscribed.
- **Counters.** `received()` is the number of frames this subscriber received as `delivered`;
  `dropped()` is `retired + skipped + failed + revoked` for this subscriber;
  `received() + dropped()` counts every frame whose name ∩ type target set included this
  subscriber. `revoked()` is the `revoked` component of `dropped()`. A counter snapshot is
  read-only and does not affect delivery.

### Failures

| Operation | Condition | Result |
|---|---|---|
| `subscribe*` | malformed pattern (empty, empty segment, embedded wildcard, non-final `>`) | `TopicPatternError` before state creation |
| `subscribe<T>` on a concrete topic, `subscribe_with_cleanup<T>` | topic already bound to another type tag | `TypeMismatchError` |
| `subscribe<T>(topic, cb)` / `nb(cb)` | callback signature mismatch | compile-time `static_assert` |
| `subscribe_bytes` | callback signature mismatch | compile-time `static_assert` |
| callback at delivery | callback throws; frame cannot be decoded/materialized; byte subscriber on unencodable type | recorded `Failure`, counted `failed`; `publish_now` rethrows first exception to publisher |
| cleanup hook at revocation | hook throws | recorded `Failure`, target settles `failed` |
| `subscribe*` | `unsubscribe()` called on a running/in-flight frame | that target settles `retired`, no `Failure` |

### Example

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
```

## Publisher

**Header:** `<shuttle/publisher.hpp>`

`Publisher<T>` binds a concrete topic to message type `T` and publishes frames of that type. It
owns no broker state beyond the topic name; the binding and counters live in the broker.

### At a glance

| Symbol | Suspends | Cancellable | Failures |
|---|---|---|---|
| `Publisher<T>(topic)` | no | — | `TopicPatternError`; `TypeMismatchError` |
| `publish_now(msg, policy)` | no in the synchronous section; blocking targets deferred by policy | — | `CapabilityError` (`reject`), `PublishError` (encode/depth), first callback exception rethrown |
| `publish_serial(msg, trig)` | no (returns immediately) | — | background failures recorded on the handle |
| `publish_ordered(msg, trig)` | no (returns immediately) | — | background failures recorded on the handle |
| `publish_unordered(msg, trig)` | no (returns immediately) | — | background failures recorded on the handle |
| `set_retained(bool)` | no | — | `TopicPatternError` for an invalid topic name |
| `retained()` | no | — | never throws |
| `topic()` | no | — | never throws |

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

### Contracts

- **Construction** validates the topic as a concrete name (non-empty, no wildcard, no empty
  segment) through the broker's type declaration and binds it to `type_tag_of<T>()`. A malformed
  name throws `TopicPatternError`; a topic already bound to another tag throws
  `TypeMismatchError`. Every `Publisher` copy refers to the same topic; constructing another
  `Publisher<T>` for the same topic is allowed (it reuses the binding). A `Publisher` is a value;
  copies share nothing except the topic name, and all publishers of a topic share its sequence
  and chains.
- **Pass-by-value.** `publish_*` takes `T msg` by value, then stores one `const T` copy in the
  frame. A prvalue (`publish_serial(Tx{...})`) is moved into the parameter and then into the
  frame; an lvalue is copied. Subscribers receive the frame's `const T&`; they do not own a copy
  and must copy if they need one past the callback.
- **`publish_now(msg, policy)`** performs its synchronous section on the caller's stack. Only
  nonblocking-entry targets are invoked there, in registration order. Blocking-entry targets are
  partitioned out before the loop and handled per `policy`: `defer` hands them to the topic's
  background serial chain and the returned handle covers them; `skip` removes them from this
  frame's target set and counts them in `skipped()`; `reject` throws `CapabilityError` before
  publishing (type binding, seq and retained untouched). The nonblocking part is complete when
  the call returns. If synchronous targets fail, the broker records every failure, continues
  attempting the remaining targets and hands the defer section to the background chain; only then
  is the first exception rethrown to the publisher, and no handle is returned.
- **`publish_serial(msg, trig)`** enqueues a background frame on the topic's single serial chain
  and returns a handle immediately. Callbacks run one at a time per topic, in join order (publish
  order when the trigger is immediate). Blocking and nonblocking entries are both supported; a
  blocking callback runs in the delivery task and may suspend. A trigger delays when the frame
  joins the chain; frames wait without occupying the chain.
- **`publish_ordered(msg, trig)`** starts one background delivery task per target subscriber and
  returns immediately. Targets run concurrently with respect to each other; per `(topic,
  subscriber)` order is the chain order (publish order for immediate triggers). A blocking
  subscriber task may suspend independently of other subscribers.
- **`publish_unordered(msg, trig)`** starts one independent background delivery task per target
  and returns immediately. It joins no chain and records no self-wait dependency: units for the
  same subscriber may overlap and finish in any order, and an `unordered` unit may overtake or be
  overtaken by `serial`/`ordered` frames on the same topic. A trigger delays only these units'
  own start.
- **Ordering.** `serial` is FIFO per topic; `ordered` is FIFO per `(topic, subscriber)`;
  `unordered` promises no order. Across flavors (`now` / `serial` / `ordered` / `unordered`) no
  ordering is promised: an `ordered` frame may overtake a `serial` frame of the same topic, and
  `unordered` units may overlap or be overtaken by either. Subscriber callback invocation order
  for `publish_now` is registration order; for `serial` it is target join order; for `ordered`
  each subscriber has its own task; for `unordered` it is unspecified.
- **Retained.** `set_retained(true)` enables latching for the topic: once enabled, each published
  frame is stored as the topic's latest frame; new matching subscribers receive that frame on
  registration (C++ and nonblocking entries complete the replay inside the registration call; the
  SV blocking entry is replayed asynchronously through a background simulation process).
  `set_retained(false)` clears the latch and drops the cached frame. The replay obeys normal
  name ∩ type targeting; retained state is not affected by topic sequence numbers or by
  `revoke_*`. `retained()` reports whether the latch is enabled (false for an unknown topic).
- **Lifetime.** The publisher object may be destroyed immediately after publishing; the frame
  holds its own `const T` payload and the broker owns the rest of the frame state. Destroying a
  publisher does not remove the topic binding, retained frame or sequence.
- **Failures of background delivery** (callback exception, decode failure, trigger failure) are
  not exceptions of `publish_serial` / `publish_ordered` / `publish_unordered`; they are recorded
  on the returned `Publication` as `Failures` and counted in `failed`. `publish_now` rethrows the
  first synchronous exception to the caller after finishing all targets, as described above.
- **No self-publish from a callback and wait on the result.** Under `serial` or `ordered`,
  publishing to your own topic from a callback and waiting on that new frame deadlocks by
  construction; use a different topic or a mailbox, or let the wait site's self-wait diagnosis
  end the run. Under `unordered` the inner unit joins no chain and can complete while the
  callback waits, so the diagnosis does not fire.

### Failures

| Operation | Condition | Result |
|---|---|---|
| `Publisher<T>(topic)` | empty / malformed / wildcard topic name | `TopicPatternError` |
| `Publisher<T>(topic)` | topic already bound to another type tag | `TypeMismatchError` |
| `publish_now` | blocking target present with `NowPolicy::reject` | `CapabilityError` before frame publication |
| `publish_now` | synchronous callback throws; nested `publish_now` deeper than `kMaxNowDepth` (8) | `PublishError` for the depth bound; otherwise first subscriber exception rethrown after all targets and defer handoff |
| `publish_now` / `publish_serial` / `publish_ordered` / `publish_unordered` | payload cannot be encoded for a byte/SV subscriber | `PublishError` (directly for `now`; recorded `Failure` for background delivery) |
| `set_retained` | malformed/ wildcard topic name | `TopicPatternError` |
| any publish | frame revoked / target fails in background | counters on `Publication`; no throw to publisher |

### Example

```cpp
shuttle::Publisher<UartTx> pub("uart0.tx");
auto h0 = pub.publish_now(msg);                    // NowPolicy::defer default
auto h1 = pub.publish_now(msg, shuttle::NowPolicy::skip);
auto h2 = pub.publish_serial(msg);                 // immediate trigger
auto h3 = pub.publish_serial(msg, shuttle::after(ev));
auto h4 = pub.publish_ordered(msg, shuttle::after(10_us));
auto h5 = pub.publish_unordered(msg, shuttle::after(10_us));

pub.set_retained(true);
if (pub.retained()) { /* latch enabled */ }
```

## Mailbox

**Header:** `<shuttle/mailbox.hpp>`

A `Mailbox<T>` is a subscriber with a queue: "wait for the next frame" instead of "run a callback
for every frame". It registers a nonblocking entry whose body only pushes into the queue, so it
is a normal subscriber for targeting, retained replay and counters, and its queue is independent
of broker state.

### At a glance

| Symbol | Suspends | Cancellable | Failures |
|---|---|---|---|
| `MailboxItem<T>{value, meta}` | no | — | copyable value semantics |
| `Mailbox<T>()` | no | — | — (invalid handle) |
| `mailbox<T>(pattern, opts)` | no | — | `TopicPatternError`; `TypeMismatchError`; `std::invalid_argument` for bounded+block |
| `mailbox_bytes(pattern, opts)` | no | — | `TopicPatternError`; `std::invalid_argument` for bounded+block |
| `Mailbox::valid()` | no | — | never throws |
| `Mailbox::recv()` | yes, until an item or close+drained | yes | `std::logic_error` on invalid handle; `MailboxClosed` when closed and drained |
| `Mailbox::recv(timeout)` | bounded | yes | `std::logic_error`; `MailboxClosed`; `std::nullopt` on timeout |
| `Mailbox::try_recv()` | no | — | `std::logic_error` on invalid handle; `std::nullopt` when empty |
| `Mailbox::size()` / `closed()` / `received()` / `overflowed()` / `pattern()` / `subscription()` | no | — | never throws on invalid handle (safe defaults/empty) |
| `Mailbox::close()` | no | — | — (idempotent; safe on invalid handle) |

```cpp
template <typename T>
struct MailboxItem {
  T value;
  Meta meta;
};

template <typename T>
class Mailbox {
 public:
  Mailbox() = default;
  [[nodiscard]] bool valid() const;

  MailboxItem<T> recv();
  std::optional<MailboxItem<T>> recv(weave::duration timeout);
  [[nodiscard]] std::optional<MailboxItem<T>> try_recv();

  [[nodiscard]] std::size_t size() const;
  [[nodiscard]] bool closed() const;
  [[nodiscard]] std::uint64_t received() const;
  [[nodiscard]] std::uint64_t overflowed() const;
  [[nodiscard]] std::string pattern() const;
  [[nodiscard]] Subscription subscription() const;
  void close();
};

template <typename T>
Mailbox<T> mailbox(std::string pattern, SubOptions opts = {});
inline Mailbox<std::vector<std::byte>> mailbox_bytes(std::string pattern, SubOptions opts = {});
```

### Contracts

- **Construction.** `mailbox<T>` is the only way to create a handle; the constructor is private.
  It `static_assert`s that `T` is copy-constructible (use `mailbox_bytes` for byte-only payloads),
  validates the options, then registers a nonblocking typed subscriber with entry
  `subscribe<T>`-equivalent, so it joins the target set and receives retained replay like any
  other subscription. `mailbox_bytes` registers a raw-byte nonblocking subscriber (empty filter
  tag: matches every type tag). Both validate the pattern through subscription registration;
  `TopicPatternError` propagates. A bounded mailbox with `OverflowPolicy::block` throws
  `std::invalid_argument` before any registration.
- **Ordering.** Queue order equals callback invocation order. For `publish_serial` it is join
  order; for `publish_ordered` it is this subscriber's chain order (publish order); for
  `publish_now` it is registration order among nonblocking entries; `publish_unordered` offers
  no ordering. Cross-flavor ordering is not promised.
- **Capacity and overflow.** `max_pending == 0` is unbounded. With `max_pending > 0`:
  `drop_oldest` pops the front before enqueueing the new item, increments `overflowed()`;
  `drop_newest` discards the incoming item, increments `overflowed()`, and leaves the queue
  untouched; `reject` throws `MailboxOverflowError` inside the delivery callback, which becomes
  that subscriber's `Failure` and counts in the `failed` component of `dropped` (for `publish_now`
  the exception also reaches the publisher). `block` is rejected at construction. `received()`
  counts frames pushed into the queue, including items later evicted by `drop_oldest`; it is not
  `size() + overflowed()`. A closed mailbox ignores incoming pushes (no `received` / `overflowed`
  increment).
- **`recv()`** blocks until the queue is non-empty and returns the front item by move. If the
  mailbox is closed and empty it throws `MailboxClosed("shuttle: receiving from a closed mailbox
  (queue drained)")`. Waiting is a synchronization composite wait; when it parks it is an
  in-weave blocking point and can throw `CancelledError` if the owning task is cancelled (an
  ownerless wait cannot be cancelled). Queued items are still drained by `recv()` / `recv(timeout)` / `try_recv()`
  after `close()`.
- **`recv(timeout)`** waits at most `timeout` for an item. It returns the item if one is queued
  before the deadline (the queue is checked before the deadline, so an already-delivered frame is
  never converted into a timeout); returns `std::nullopt` when the deadline expires with the queue
  empty; throws `MailboxClosed` when the mailbox is closed and drained (same as `recv()`).
  `timeout <= 0` is an immediate query.
- **`try_recv()`** never blocks and never throws on a closed mailbox: it returns `std::nullopt`
  when the queue is empty and the front item otherwise. It throws `std::logic_error("shuttle:
  empty Mailbox handle")` on an invalid handle. A polling loop can keep calling it after
  `close()` to drain remaining items.
- **`close()`** is idempotent. It unsubscribes the underlying subscription (so no new frames
  target it; already-snapshotted deliveries that have not started retire at delivery) and wakes
  every blocked `recv`; queued items remain readable until drained. `closed()` is true afterwards.
  `valid()` reports whether the handle is non-empty, not whether the mailbox is open: it stays
  true after `close()`. `close()` on an invalid handle is a no-op.
- **Diagnostics.** `pattern()` returns the subscription pattern (empty for an invalid handle);
  `subscription()` returns the underlying `Subscription` handle, whose `received()` / `dropped()`
  / `revoked()` count at the delivery level, complementing the queue-level `received()` /
  `overflowed()`. `received()` / `overflowed()` are queue counters, `size()` the current queue
  length, `closed()` the close flag. `Mailbox` copies share the queue and subscription; destroying
  all copies unsubscribes (the last `Subscription` destructor).
- **Self-wait.** Receiving from the mailbox inside a callback that is itself needed to fill the
  mailbox is a deadlock by construction; the wait-site diagnosis applies only to frame waits, so
  avoid waiting on a mailbox fed by your own frame. Publishing into a mailbox from a nonblocking
  callback is fine (push never blocks).

### Failures

| Operation | Condition | Result |
|---|---|---|
| `mailbox<T>` / `mailbox_bytes` | malformed pattern | `TopicPatternError` |
| `mailbox<T>` | topic already bound to another tag | `TypeMismatchError` |
| `mailbox<T>` / `mailbox_bytes` | `max_pending > 0` with `OverflowPolicy::block` | `std::invalid_argument` |
| `mailbox<T>` | `T` not copy-constructible | compile-time `static_assert` |
| `recv()` / `recv(timeout)` / `try_recv()` | invalid handle | `std::logic_error` |
| `recv()` | closed and queue drained | `MailboxClosed` |
| `recv(timeout)` | deadline expires first | `std::nullopt` |
| `try_recv()` | queue empty | `std::nullopt` |
| delivery into bounded mailbox with `reject` | queue full | `MailboxOverflowError` inside delivery → `Failure` / `failed` |
| delivery of unencodable typed frame to `mailbox_bytes` | no codec | `PublishError` recorded as `Failure` / `failed` |

### Example

```cpp
auto mb = shuttle::mailbox<Resp>("dev.resp",
                                 {16, shuttle::OverflowPolicy::drop_oldest});
if (!mb.valid()) { /* factory would have thrown; defensive */ }

auto item = mb.recv();                 // blocks; throws MailboxClosed if closed+drained
auto maybe = mb.recv(1_ms);            // nullopt on timeout
auto now = mb.try_recv();              // nonblocking, nullopt if empty
mb.size();
mb.received();
mb.overflowed();
mb.subscription();                     // delivery-level counters
mb.close();                            // idempotent; queued items remain readable
```

## Requester

**Header:** `<shuttle/requester.hpp>`

`Requester<TReq, TResp>` is the requester's half of request/response; `Call<TResp>` is one
outstanding request; `serve` / `serve_with_cleanup` are the responder's half. Both are sugar over
the ordinary publish/subscribe primitives plus the frame's `corr_id`: `Requester` allocates the
id, subscribes a nonblocking response entry and routes replies by id; `serve` subscribes the
request pattern and publishes the handler's answer through `publish_now` with
`NowPolicy::skip`, echoing `corr_id`.

### At a glance

| Symbol | Suspends | Cancellable | Failures |
|---|---|---|---|
| `Requester<TReq, TResp>(req_topic, resp_topic)` | no | — | `std::invalid_argument` (empty/identical topics); `TopicPatternError`; `TypeMismatchError` |
| `Requester::valid()` / `req_topic()` / `resp_topic()` / `next_corr_id()` / `inflight()` / `stale_responses()` | no | — | never throw (valid handle) |
| `Requester::send_serial(req, trig)` / `send_ordered(req, trig)` / `send_unordered(req, trig)` / `send_now(req, policy)` | no (returns a `Call`; `send_now` runs the synchronous section) | — | `std::logic_error` on invalid handle; publish errors propagate for `send_now`; background failures on the call's publication |
| `Call<TResp>()` | no | — | invalid handle (queries safe) |
| `Call::valid()` / `corr_id()` / `publication()` / `queued()` / `cancelled()` | no | — | never throw |
| `Call::recv()` | yes, until a reply / cancel | yes | `std::logic_error`? no — invalid returns `nullopt`; `weave::CancelledError` if task cancelled |
| `Call::recv(timeout)` | bounded | yes | `std::nullopt` on timeout/cancel; `weave::CancelledError` |
| `Call::wait_for(n, timeout)` / `wait_all(timeout)` | bounded | yes | returns fewer replies on timeout/cancel; `weave::CancelledError` |
| `Call::cancel()` | no | — | idempotent; safe on invalid handle |
| `Call::revoke()` | no | — | returns `false` if frame terminal/already revoking; idempotent |
| `serve<TReq, TResp>(pattern, resp_topic, handler, opts)` | no | — | `std::invalid_argument`; `TopicPatternError`; `TypeMismatchError` |
| `serve<TReq, TResp>(..., nb(handler), opts)` | no | — | same (nonblocking registration) |
| `serve_with_cleanup<TReq, TResp>(..., handler, on_cleanup, opts)` | no | — | same; hook failure recorded at revocation |

```cpp
template <typename TReq, typename TResp>
class Requester {
 public:
  Requester(std::string req_topic, std::string resp_topic);

  [[nodiscard]] bool valid() const;
  [[nodiscard]] const std::string& req_topic() const;
  [[nodiscard]] const std::string& resp_topic() const;
  [[nodiscard]] std::uint32_t next_corr_id() const;
  [[nodiscard]] std::size_t inflight() const;
  [[nodiscard]] std::uint64_t stale_responses() const;

  Call<TResp> send_serial(TReq req, Trigger trig = {}) const;
  Call<TResp> send_ordered(TReq req, Trigger trig = {}) const;
  Call<TResp> send_unordered(TReq req, Trigger trig = {}) const;
  Call<TResp> send_now(TReq req, NowPolicy policy = NowPolicy::defer) const;
};

template <typename TResp>
class Call {
 public:
  Call() = default;
  [[nodiscard]] bool valid() const;
  [[nodiscard]] std::uint32_t corr_id() const;
  [[nodiscard]] Publication publication() const;
  [[nodiscard]] std::size_t queued() const;
  [[nodiscard]] bool cancelled() const;

  [[nodiscard]] std::optional<TResp> recv();
  [[nodiscard]] std::optional<TResp> recv(weave::duration timeout);
  std::vector<TResp> wait_for(std::size_t n, weave::duration timeout);
  std::vector<TResp> wait_all(weave::duration timeout);

  bool revoke();
  void cancel();
};

template <typename TReq, typename TResp, typename F>
Subscription serve(std::string req_pattern, std::string resp_topic, F&& handler,
                   SubOptions opts = {});
template <typename TReq, typename TResp, typename F>
Subscription serve(std::string req_pattern, std::string resp_topic,
                   NonBlocking<F> handler, SubOptions opts = {});
template <typename TReq, typename TResp, typename F, typename R>
Subscription serve_with_cleanup(std::string req_pattern, std::string resp_topic,
                                F&& handler, R&& on_cleanup, SubOptions opts = {});
```

### Contracts

#### Requester

- **Construction.** Both topic names are required and must differ; otherwise
  `std::invalid_argument` is thrown before any state is created (`shuttle: request/response needs
  two non-empty topic names`, `shuttle: request/response topics must differ`). The request topic
  is validated as a concrete topic and bound to `TReq` through the internal request publisher;
  the response topic is subscribed as a nonblocking typed subscription of `TResp` (and a concrete
  response topic is type-bound to `TResp`). Malformed names throw `TopicPatternError`; tag
  conflicts throw `TypeMismatchError`. Construction has no meaningful "invalid handle" state; a
  successful construction leaves `valid() == true`.
- **Correlation.** `corr_id` is allocated from a process-global broker counter, skipping 0
  (`next_corr_id()` reports the next value). The same sequence serves C++ and SV requesters, so a
  shared response topic cannot hand one id to two live calls. The id is written into the request
  frame's `Meta::corr_id`; `serve` echoes it into the response frame. `send_*` returns a `Call`
  whose `corr_id()` is the allocated id.
- **Sending.** `send_serial` / `send_ordered` / `send_unordered` publish through the matching
  background flavor and return immediately; `send_now` runs `publish_now` with the given policy
  (default `defer`) on the caller's stack. In all four, the call slot is registered before the
  frame is published, so
  a nonblocking responder answering inside `publish_now` already finds its call and queues the
  reply; after `send_now` returns, `queued()` is already 1 for such a reply. The returned call's
  `publication()` is the request frame handle (covers completion, failures and `subscriber_count()`).
  If publishing throws (for example `send_now` under `NowPolicy::reject` or a callback
  exception), the exception propagates to the caller and no usable call is returned.
- **Reply routing.** The response subscription is a nonblocking entry with type `TResp`. A reply
  frame is unpacked to `TResp` and routed by `corr_id` to the matching call's queue. Frames whose
  id has no live call (timed-out/erased/cancelled or published after cancellation) are counted in
  `stale_responses()`, never silently dropped; the receive path never throws for them. A response
  with a wrong type never reaches this requester (type-disjoint target). `inflight()` reports the
  number of live call slots (expired slots are pruned on send). `stale_responses()` counts every
  reply that found no live, non-cancelled call.
- **Lifetime.** A `Call` keeps its slot alive through the requester's table; a response subscription
  stays registered as long as the requester/table is alive. Dropping a `Call` without cancelling
  leaves its slot to expire; subsequent replies are counted stale once the slot is pruned. Call
  `cancel()` or `revoke()` explicitly when a call is no longer waited for.

#### Call

- **Queries.** `valid()` is false for a default-constructed call; `corr_id()` is 0, `publication()`
  invalid, `queued()` 0, `cancelled()` true for an invalid call. `recv()` / `wait_for()` /
  `wait_all()` on an invalid call return `std::nullopt` / an empty vector without blocking.
  `queued()` is the number of unread replies queued for this call. `cancelled()` is the sticky
  cancellation flag.
- **`recv()`** blocks until a reply is queued or the call is cancelled, then returns the oldest
  reply (FIFO). It never converts an already-queued reply into a timeout or cancellation error: the
  queue and cancellation flag are checked before any blocking point. Cancellation of the owning
  task throws `CancelledError`; `cancel()` on the call makes it return `std::nullopt`.
- **`recv(timeout)`** checks the queue first, then waits at most `timeout`; returns `std::nullopt`
  on timeout or if the call was cancelled. `timeout <= 0` is an immediate query.
- **`wait_for(n, timeout)`** collects up to `n` replies within one deadline shared by the whole
  call, not a deadline per reply. It returns as soon as `n` replies are collected, or earlier when
  the call is cancelled or the deadline expires (then fewer than `n`, with a debug log). The
  queue is checked before the wait; already delivered replies are never lost to a deadline.
- **`wait_all(timeout)`** is `wait_for(subscriber_count(), timeout)`: the expected count is the
  request frame's `subscriber_count()` (0 if no publication handle), fixed at publish time. It
  assumes every target answers exactly once; a responder that may not answer needs `recv` or
  `wait_for`. A revoked frame still has its fixed snapshot count; missing answers surface as
  timeout rather than an endless wait.
- **`cancel()`** is nonblocking and idempotent. It sets the cancelled flag, clears queued replies,
  wakes any parked `recv`/wait (which return empty), and erases the call slot from the requester
  table; replies arriving later count `stale_responses()`. It does not revoke the request frame.
- **`revoke()`** is the composition `publication().revoke()` + `cancel()`: it tries to revoke the
  request frame (returning the frame's `revoke()` answer: `true` only if this call newly accepted
  revocation; `false` if already terminal/revoking or no publication), then cancels the call
  regardless. It is nonblocking and idempotent; calling `cancel()` first and `revoke()` later still
  attempts the frame revocation (C++ does not short-circuit on the call's cancelled flag; SV does
  — see [SV API](sv.md#request-and-response)). A revoked request is settled by the broker and its
  later replies, if any, are discarded/stale.
- **`publication()`** returns the request frame's `Publication`; use it for `failures()`,
  `subscriber_count()` and `revoke_requested()`. Once the request frame is done, `done()` is true.

#### serve

- **Topics.** Request `req_pattern` may be a subscription pattern (wildcards allowed); response
  `resp_topic` is a concrete topic. Both must be non-empty and must differ as strings; otherwise
  `std::invalid_argument` is thrown before any subscription or publisher is created. A response
  topic equal to the request pattern deadlocks the serial chain, hence the rejection.
- **Handler shape.** `serve<TReq, TResp>(req_pattern, resp_topic, handler)` requires
  `handler(const TReq&, const Meta&) -> TResp` (a blocking handler: it may suspend). The
  nonblocking overload takes `nb(handler)` and invokes it synchronously on the publisher's stack;
  the handler must not block. `serve_with_cleanup` requires both
  `handler(const TReq&, const Meta&) -> TResp` and
  `on_cleanup(const TReq&, const Meta&) -> void`; it registers the blocking entry plus the cleanup
  hook, mirroring `subscribe_with_cleanup`.
- **Registration and reply.** The returned `Subscription` is the request registration; the
  response publisher is created for `TResp` on `resp_topic` (validating the concrete name and
  binding `TResp`, throwing `TopicPatternError` / `TypeMismatchError` on failure). Each request
  invokes the handler with the unpacked `TReq` and metadata; the returned `TResp` is published on
  `resp_topic` through `publish_now` with `NowPolicy::skip` and the request's `corr_id`, so
  blocking subscribers on the response topic are never reply targets (`skipped()`). Responses to
  a revoked request follow the revocation rules: the broker settles the request target, and a
  response computed after revocation is not delivered as a reply (the request frame's terminal
  state is authoritative). Handler exceptions follow normal delivery failure rules: they become
  that request target's `Failure` and are not thrown to the requester.
- **Cleanup hook.** `serve_with_cleanup` carries `on_cleanup(const TReq&, const Meta&)`, called in
  the revoking process before the handler task is cancelled at its next in-weave blocking point,
  with the decoded request and metadata; it must not block, must be idempotent, and releases what
  the handler acquired. There is no nonblocking cleanup variant. A hook exception is recorded as
  that target's `Failure`.
- **No requester side.** `serve` never waits for request completion or manages `Call` objects;
  requesters own their calls. The responder's response frame's own counters are internal (its
  `Publication` is not exposed); failures of response delivery are logged/recorded on that internal
  frame, while the request target itself settles normally unless the handler throws.

### Failures

| Operation | Condition | Result |
|---|---|---|
| `Requester` ctor | empty or identical request/response topics | `std::invalid_argument` |
| `Requester` ctor | malformed request topic / response pattern; type binding conflict | `TopicPatternError` / `TypeMismatchError` |
| `send_now` | blocking target with `NowPolicy::reject`, callback exception, encode error | `CapabilityError` / original exception / `PublishError` propagates |
| `Call::recv`, `recv(d)`, `wait_for`, `wait_all` | owning task cancelled while parked | `weave::CancelledError` |
| `Call::recv(d)` / `wait_for(d)` / `wait_all(d)` | deadline expires first | `std::nullopt` / fewer replies (no exception) |
| `Call::revoke` | frame terminal or already revoking | returns `false`; call is still cancelled |
| `serve` | empty or identical topics | `std::invalid_argument` |
| `serve` | malformed pattern/topic; type conflict | `TopicPatternError` / `TypeMismatchError` |
| `serve` | handler throws | request target `failed`, recorded on the requester's call publication; no throw to requester |
| `serve_with_cleanup` | hook throws on revocation | target `failed`; recorded as `Failure` |

### Example

```cpp
// Responder: blocking entry (may suspend), optional cleanup hook
auto svc = shuttle::serve<Req, Resp>("dev.req", "dev.resp",
    [](const Req& r, const shuttle::Meta&) { return Resp{r.op * 2}; });
auto svc_nb = shuttle::serve<Req, Resp>("dev.rq2", "dev.rs2",
    shuttle::nb([](const Req& r, const shuttle::Meta&) { return Resp{r.op}; }));
auto svc_clean = shuttle::serve_with_cleanup<Req, Resp>("dev.rq3", "dev.rs3",
    [](const Req& r, const shuttle::Meta&) { return Resp{r.op}; },
    [](const Req&, const shuttle::Meta&) { /* cleanup: no blocking */ });

// Requester
shuttle::Requester<Req, Resp> client("dev.req", "dev.resp");
auto call = client.send_serial(Req{21});       // or send_now / send_ordered / send_unordered
auto rsps = call.wait_all(1_ms);               // n = request subscriber_count()
auto one = call.recv(1_ms);                    // optional
auto two = call.wait_for(2, 1_ms);
call.cancel();                                 // stop accepting replies
call.revoke();                                 // cancel + revoke the request frame
call.corr_id(); call.publication(); call.queued(); call.cancelled();
client.inflight(); client.stale_responses();
```

## Introspection

**Header:** `<shuttle/broker.hpp>`

Read-only broker queries. They never suspend, never mutate state and never validate the topic
name (a malformed or unknown name simply yields no result).

### At a glance

| Symbol | Suspends | Cancellable | Failures |
|---|---|---|---|
| `broker::TopicInfo` | no | — | — (value struct) |
| `broker::topics()` | no | — | never throws |
| `broker::topic_info(name)` | no | — | never throws; `std::nullopt` for an unknown topic |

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

### Contracts

- **`topics()`** lists topics that have published at least one frame (a topic merely declared by
  a publisher or subscribed to with no publication is not included), sorted by topic name. Each
  entry is a snapshot of the topic's counters at the call; later publishes do not update a copy.
- **`topic_info(name)`** returns the same snapshot for one topic or `std::nullopt` if the topic has
  never published. `topic_name` is the concrete topic; `type_tag` is empty until a type binding is
  formed (for example a pure wildcard subscriber without a publish). `retained` mirrors the
  latent state.
- **Counters.** `published` counts frames published on this topic; `delivered` / `failed` /
  `retired` / `skipped` / `revoked` count target outcomes (a frame with several targets adds once
  per target). `dropped = retired + skipped + failed + revoked` holds. `deferred` is the cumulative
  number of target deliveries that were handed to the background serial chain by `publish_now`
  under `defer`; it is a routing count, not a terminal outcome (the same delivery later also
  counts as one of the terminal outcomes). `subscriber_count` is the number of subscriptions whose
  pattern matches the topic name, **without** type filtering; use the frame's
  `Publication::subscriber_count()` when the type-tagged target count matters.
- These queries read broker state directly; they are safe from callbacks and from any simulation
  process. They do not affect tracing or counters.

### Example

```cpp
for (const auto& info : shuttle::broker::topics()) {
  if (info.retained) { /* ... */ }
}
if (auto info = shuttle::broker::topic_info("uart0.tx"); info.has_value()) {
  // info->published, delivered, dropped, retired, skipped, failed, revoked,
  // deferred, subscriber_count, type_tag, retained
}
```

## Exceptions

**Header:** `<shuttle/exception.hpp>`

All shuttle-defined exception classes derive from `ShuttleError`, which derives from
`std::runtime_error`. Every class has an out-of-line destructor/key function so exceptions thrown
in `libshuttle.so` can be caught across a DSO boundary in `simv`.

```cpp
class ShuttleError : public std::runtime_error { ... };
class PublishError : public ShuttleError { ... };
class CapabilityError : public ShuttleError { ... };
class TypeMismatchError : public ShuttleError { ... };
class TopicPatternError : public ShuttleError { ... };
class DecodeError : public ShuttleError { ... };
class MailboxClosed : public ShuttleError { ... };
class MailboxOverflowError : public ShuttleError { ... };
```

### Summary

| Exception | Raised when | Typical surface |
|---|---|---|
| `ShuttleError` | base class; catch it for any shuttle-defined failure | — |
| `PublishError` | encoding fails or exceeds a length/count limit; a frame with no materialized `T` reaches a C++ typed or byte subscriber; `publish_now` nesting exceeds `kMaxNowDepth` (8) | `publish_now` throws; `publish_serial` / `publish_ordered` / `publish_unordered` record a `Failure`; byte/SV delivery records `Failure` |
| `CapabilityError` | `publish_now` meets blocking-entry targets under `NowPolicy::reject` | `publish_now` throws before publication; frame not created |
| `TypeMismatchError` | a topic is declared/subscribed with a tag different from its existing binding | `Publisher` / `Requester` constructor, `subscribe<T>`, `mailbox<T>`, `serve` |
| `TopicPatternError` | malformed topic/pattern: empty, empty segment, wildcard in a concrete name, embedded wildcard in a pattern segment, `>` not last | subscribe/publisher/requester/serve/retained/setup and batch validation before state creation |
| `DecodeError` | a `Reader` read or `decode<T>` runs past the input, a string/vector length exceeds the remaining bytes, trailing bytes remain, or a malformed nested value | `decode<T>`, typed delivery from SV/bytes |
| `MailboxClosed` | a blocking `Mailbox::recv` finds the mailbox closed and its queue drained | `Mailbox::recv()` / `recv(timeout)` |
| `MailboxOverflowError` | a bounded mailbox with `OverflowPolicy::reject` overflows | delivery callback → `Failure` / `failed` (and propagates out of synchronous `publish_now`) |

Standard-library exceptions also appear: `std::logic_error` for an empty handle
(`Publication::wait`/`result`, `Mailbox::recv`/`try_recv`), `std::invalid_argument` for invalid
topic pairs (`Requester` constructor, `serve`) or bounded+`block` mailbox options. Weave's
`CancelledError` is thrown at in-weave blocking points when a task is cancelled; it is not a
`ShuttleError`. Self-wait and unattachable waits end the run through `weave::fatal`; no exception
class is defined for them.

### Failure records

`Publication::failures()` returns records of the form:

```cpp
struct Failure {
  std::string subscriber;    // "cpp sub N" or "sv sid N"
  std::exception_ptr error;  // original exception thrown by the target
};
```

`result()` rethrows the first record; the others remain in `failures()`. An SV callback failure
arrives as an exception raised across the DPI boundary and is wrapped/recorded in the same list;
an SV-side cancelled wait (`SHUTTLE_WAIT_CANCELLED`) is a revocation observation, not a `Failure`.

### Related

- [Concepts: terminal states and revocation](../concepts.md) — the rules the counters and failure
  records implement.
- [SystemVerilog API](sv.md) — the same surface without exceptions.
- [Backends: diagnostics and error channel](../backends.md) — DPI error reporting and trace
  behaviour.
