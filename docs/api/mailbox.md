# Mailbox

**C++ header:** `<shuttle/mailbox.hpp>` ·
**SV package:** `shuttle_pkg` (`shuttle_mailbox`, `shuttle_mailbox_bytes`, `shuttle_mailbox_item`)

A mailbox is a subscriber with a queue, used to separate frame arrival from frame processing.
Matching frames still arrive through an ordinary subscriber: its nonblocking entry only pushes
each frame into the queue, and targeting, wildcard matching and subscription counters behave like
any other subscription. The difference is how frames are consumed. An ordinary subscriber runs
its handler for every frame at delivery time; a mailbox leaves processing to the caller, who
calls `recv()` for the next frame, `recv(timeout)` to wait with a deadline, or `try_recv()` to
poll. The mailbox never waits in the background; blocking happens only when the caller invokes
`recv` or `recv(timeout)`. Use a mailbox when the consumer should decide when to process frames,
when arrivals can outpace processing and a bounded backlog with an overflow policy is needed, or
when queued frames should still be drainable after `close()`. It adds no delivery path and no
broker state; because the internal entry is nonblocking, `publish_now` also fills the queue
synchronously on the publisher's stack. C++ provides the `Mailbox<T>` class and two factory
functions, `mailbox<T, C>()` and `mailbox_bytes()`. SystemVerilog provides the
`shuttle_mailbox #(T, C)` and `shuttle_mailbox_bytes` classes, implemented as pure-SV queues over
`shuttle_subscribe_nb` (no DPI mailbox entry).

## At a glance

| Concept | C++ | SystemVerilog |
|---|---|---|
| Typed mailbox | `Mailbox<T>` | `shuttle_mailbox #(T, C)` |
| Raw mailbox | `mailbox_bytes` | `shuttle_mailbox_bytes` |
| Mailbox item | `MailboxItem<T>` | `shuttle_mailbox_item #(T)` |
| Overflow policy | `OverflowPolicy::{drop_oldest,drop_newest,reject}` | `SHUTTLE_OVERFLOW_DROP_OLDEST`, `SHUTTLE_OVERFLOW_DROP_NEWEST` |
| Receiving | `recv`, `recv(timeout)`, `try_recv` | `recv(ok, item, timeout_fs)`, `try_recv(item)` |
| Close and queries | `close`, `valid`, `closed`, `size`, `received`, `overflowed` | `close`, `valid`, `closed`, `size`, `received`, `overflowed` |

## Mailbox

::: code-group

```cpp [C++]
enum class OverflowPolicy { drop_oldest, drop_newest, reject };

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

template <typename T, typename C = Codec<T>>
Mailbox<T> mailbox(std::string pattern, std::size_t capacity = 0,
                   OverflowPolicy overflow = OverflowPolicy::drop_oldest);
inline Mailbox<std::vector<std::byte>> mailbox_bytes(
    std::string pattern, std::size_t capacity = 0,
    OverflowPolicy overflow = OverflowPolicy::drop_oldest);
```

```systemverilog [SystemVerilog]
typedef byte shuttle_bytes_t[];

localparam int SHUTTLE_OVERFLOW_DROP_OLDEST = 0;
localparam int SHUTTLE_OVERFLOW_DROP_NEWEST = 1;

class shuttle_mailbox_item #(type T = shuttle_bytes_t);
  T            value;
  shuttle_meta meta;
  function new(input T d, input shuttle_meta m);
endclass

class shuttle_mailbox #(type T, type C = T);
  function new(string pattern, int capacity = 0,
               int overflow = SHUTTLE_OVERFLOW_DROP_OLDEST);

  function bit valid();
  function bit try_recv(output shuttle_mailbox_item #(T) item);
  task automatic recv(output bit ok, output shuttle_mailbox_item #(T) item,
                      input longint timeout_fs = 0);

  function int size();
  function longint received();
  function longint overflowed();
  function bit closed();
  function void close();
endclass

class shuttle_mailbox_bytes;
  function new(string pattern, int capacity = 0,
               int overflow = SHUTTLE_OVERFLOW_DROP_OLDEST);
  function bit valid();
  function bit try_recv(output shuttle_mailbox_item item);
  task automatic recv(output bit ok, output shuttle_mailbox_item item,
                      input longint timeout_fs = 0);

  function int size();
  function longint received();
  function longint overflowed();
  function bit closed();
  function void close();
endclass
```

:::

### Construction and capacity

The C++ factory is the only way to create a mailbox; the constructor is private. `mailbox<T, C>`
`static_assert`s that `T` is copy-constructible (use `mailbox_bytes` for byte-only payloads), takes
the queue capacity and overflow policy as arguments, then registers a nonblocking typed subscriber
with `subscribe<T, C>`-equivalent entry, so it joins the target set like any other subscription.
`C` defaults to `Codec<T>`: a type with an available codec decodes frames arriving as bytes
automatically, while a type without one still receives C++ typed frames. Pass another codec type
as `C` to select a different byte layout; it never changes the type tag. The subscription's type
tag is `type_tag_of<T>()`. `mailbox_bytes` registers a raw-byte nonblocking subscriber with an
empty type tag (matching every type tag). Both validate the pattern through subscription
registration; `TopicPatternError` propagates. In SV the constructor registers through
`shuttle_subscribe_nb`: `shuttle_mailbox #(T, C)` uses `shuttle_type_tag #(T)::get()` as its type
tag and decodes with `shuttle_packer #(T, C)`, while `shuttle_mailbox_bytes` uses `"*"` to match
every type tag.
Pattern or type failures leave the SV mailbox unusable; DPI logs the reason.

`capacity == 0` is unbounded. With `capacity > 0`:

| Policy | Effect |
|---|---|
| `drop_oldest` / `SHUTTLE_OVERFLOW_DROP_OLDEST` (default) | Pops the front before enqueueing the new item and increments `overflowed()`. |
| `drop_newest` / `SHUTTLE_OVERFLOW_DROP_NEWEST` | Discards the incoming item, increments `overflowed()`, and leaves the queue untouched. |
| `reject` (C++ only) | Throws `MailboxOverflowError` inside the delivery callback. |

The overflow policy has no blocking variant: the callback may run on the publisher's stack inside
`publish_now`, and blocking there would deadlock the publisher. `reject` has no SV counterpart
because SV has no exception to reject with. For `reject`, the exception becomes that subscriber's
`Failure` and counts in the `failed` component of `dropped` (for `publish_now` the exception also
reaches the publisher). `received()` counts frames pushed into the queue, including items later
evicted by `drop_oldest`; it is not `size() + overflowed()`. A closed mailbox ignores incoming
pushes (no `received` / `overflowed` increment).

### Ordering

Queue order equals callback invocation order. For `publish_serial` it is join order; for
`publish_ordered` it is this subscriber's chain order (publish order); for `publish_now` it is
registration order among nonblocking entries; `publish_unordered` offers no ordering. Cross-flavor
ordering is not promised.

### Receiving

C++ `recv()` blocks until the queue is non-empty and returns the front item by move. If the mailbox
is closed and empty it throws `MailboxClosed("shuttle: receiving from a closed mailbox (queue
drained)")`. Waiting is a synchronization composite wait; when it parks it is an in-weave blocking
point and can throw `CancelledError` if the owning task is cancelled (an ownerless wait cannot be
cancelled). Queued items are still drained by `recv()` / `recv(timeout)` / `try_recv()` after
`close()`.

`recv(timeout)` waits at most `timeout` for an item. It returns the item if one is queued before
the deadline (the queue is checked before the deadline, so an already-delivered frame is never
converted into a timeout); it returns `std::nullopt` when the deadline expires with the queue
empty; it throws `MailboxClosed` when the mailbox is closed and drained (same as `recv()`).
`timeout <= 0` is an immediate query.

`try_recv()` never blocks and never throws on a closed mailbox: it returns `std::nullopt` when the
queue is empty and the front item otherwise. It throws `std::logic_error("shuttle: empty Mailbox
handle")` on an invalid handle. A polling loop can keep calling it after `close()` to drain
remaining items.

In SV, `try_recv(item)` returns `1` and pops the front item, or returns `0` with `item = null` when
the queue is empty; it does not block and works on a closed mailbox to drain queued items.
`recv(ok, item, timeout_fs)` blocks until an item is available, the deadline expires, or the
mailbox is closed and drained. On success `ok = 1` and `item` is the front item; on timeout or
closed-plus-drained it sets `ok = 0` and `item = null`. `timeout_fs = 0` waits forever. The queue is
checked before the deadline, so an already-delivered frame never turns into a timeout.

### Closing, queries and lifetime

`close()` is idempotent. It unsubscribes the underlying subscription (so no new frames target it;
already-snapshotted deliveries that have not started retire at delivery) and wakes every blocked
`recv`; queued items remain readable until drained. `closed()` is true afterwards. `valid()`
reports whether the handle is non-empty (or construction registered successfully), not whether the
mailbox is open: it stays true after `close()`. `close()` on an invalid handle is a no-op in C++
and does nothing on an already-closed SV mailbox.

`pattern()` returns the subscription pattern (empty for an invalid handle); `subscription()`
returns the underlying `Subscription` handle, whose `received()` / `dropped()` / `revoked()` count
at the delivery level, complementing the queue-level `received()` / `overflowed()`. `received()` /
`overflowed()` are queue counters, `size()` the current queue length, `closed()` the close flag.
`Mailbox` copies share the queue and subscription; destroying all copies unsubscribes (the last
`Subscription` destructor). SV has no `pattern()` or `subscription()` accessors; its queue-level
counters are separate from the subscription's delivery-level `dropped` counters.

### Mailbox item

C++ `Mailbox<T>` returns `MailboxItem<T>`: the value and the frame's `Meta`. SV
`shuttle_mailbox_item #(T)` carries `value` of type `T` and the frame's `shuttle_meta`; it mirrors
`shuttle::MailboxItem<T>`. A typed mailbox decodes each frame with its codec inside its nonblocking delivery callback
(`decode` through the C++ codec, or `shuttle_packer #(T, C)::unpack(payload)` in SV), so
`try_recv` / `recv` hand back the decoded value (for a reflected class, the object handle)
directly. `shuttle_mailbox_bytes` uses the default
`shuttle_mailbox_item` (`T = shuttle_bytes_t`): its `value` is the raw encoded payload bytes.

### Self-wait

Receiving from the mailbox inside a callback that is itself needed to fill the mailbox is a
deadlock by construction; the wait-site diagnosis applies only to frame waits, so avoid waiting on
a mailbox fed by your own frame. Publishing into a mailbox from a nonblocking callback is fine
(push never blocks).

## Failures

C++ reports errors with exceptions; SV has no exceptions, so registration errors log through the
subscription path, overflow under `drop_*` counts `overflowed()`, and an empty `recv` after close
is reported by `ok == 0`. A `recv` on a `null` SV mailbox handle is a null object dereference;
check `valid()` after construction. `try_recv` / `recv` move items out of the queue; `close()`
does not erase them.

| Operation | Condition | C++ | SystemVerilog |
|---|---|---|---|
| `mailbox<T, C>` / `mailbox_bytes` / mailbox constructors | malformed pattern | `TopicPatternError` | unusable handle; DPI logs the reason |
| `mailbox<T, C>` / typed mailbox | topic already bound to another type tag | `TypeMismatchError` | unusable handle; DPI logs the reason |
| `mailbox<T, C>` | `T` not copy-constructible | compile-time `static_assert` | — |
| `recv()` / `recv(timeout)` / `try_recv()` | invalid handle | `std::logic_error` | `recv` on a `null` handle is a null object dereference |
| `recv()` | closed and queue drained | `MailboxClosed` | `ok == 0`, `item = null` |
| `recv(timeout)` / `recv(ok, item, timeout_fs)` | deadline expires first | `std::nullopt` | `ok == 0`, `item = null` |
| `try_recv()` / `try_recv(item)` | queue empty | `std::nullopt` | returns `0`, `item = null` |
| delivery into bounded mailbox with `reject` | queue full | `MailboxOverflowError` inside delivery → `Failure` / `failed` | — |
| delivery of unencodable typed frame to `mailbox_bytes` | no available codec | `PublishError` recorded as `Failure` / `failed` | `PublishError` recorded as `Failure` / `failed` |

## Example

::: code-group

```cpp [C++]
auto mb = shuttle::mailbox<Resp>(
    "dev.resp", 16, shuttle::OverflowPolicy::drop_oldest);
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

```systemverilog [SystemVerilog]
shuttle_mailbox #(Resp) mb;  // C defaults to Resp; type tag resolved from Resp
shuttle_mailbox_item #(Resp) item;
bit ok;

mb = new ("dev.resp", 16, SHUTTLE_OVERFLOW_DROP_OLDEST);
if (!mb.valid()) $fatal(1, "mailbox construction failed");

mb.try_recv(item);                     // 0 and item=null if empty
mb.recv(ok, item, weave_ms(1));        // ok=0 on timeout or closed+drained
mb.recv(ok, item);                     // timeout_fs=0 waits forever
mb.size();
mb.received();
mb.overflowed();
mb.close();                            // idempotent; queued items remain readable
```

:::
