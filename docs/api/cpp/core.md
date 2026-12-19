# Core types, metadata and exceptions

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

- [Concepts: terminal states and revocation](../../concepts.md) — the rules the counters and failure
  records implement.
- [SystemVerilog API](../sv.md) — the same surface without exceptions.
- [Backends: diagnostics and error channel](../../backends.md) — DPI error reporting and trace
  behaviour.
