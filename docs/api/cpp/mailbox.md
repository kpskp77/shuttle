# Mailbox

**Header:** `<shuttle/mailbox.hpp>`

A `Mailbox<T>` is a subscriber with a queue: "wait for the next frame" instead of "run a callback
for every frame". It registers a nonblocking entry whose body only pushes into the queue, so it
is a normal subscriber for targeting, retained replay and counters, and its queue is independent
of broker state.

## At a glance

- `OverflowPolicy` — what a bounded queue does when a frame arrives while it is full.
- `Mailbox<T>` / `MailboxItem<T>` — a queued subscription handle and the `{value, meta}` item it
  returns.
- `mailbox<T>` / `mailbox_bytes` — register and return a mailbox.
- `recv()` / `recv(timeout)` / `try_recv()` — take the next item, with optional wait or none at all.

## Mailbox

```cpp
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

template <typename T>
Mailbox<T> mailbox(std::string pattern, std::size_t capacity = 0,
                   OverflowPolicy overflow = OverflowPolicy::drop_oldest);
inline Mailbox<std::vector<std::byte>> mailbox_bytes(
    std::string pattern, std::size_t capacity = 0,
    OverflowPolicy overflow = OverflowPolicy::drop_oldest);
```

### Construction

`mailbox<T>` is the only way to create a handle; the constructor is private. It `static_assert`s
that `T` is copy-constructible (use `mailbox_bytes` for byte-only payloads), takes the queue
capacity and overflow policy as arguments, then registers a nonblocking typed subscriber with
entry `subscribe<T>`-equivalent, so it joins the target set and receives retained replay like any
other subscription. `mailbox_bytes` registers a raw-byte nonblocking subscriber (empty filter tag:
matches every type tag). Both validate the pattern through subscription registration;
`TopicPatternError` propagates.

### Ordering

Queue order equals callback invocation order. For `publish_serial` it is join order; for
`publish_ordered` it is this subscriber's chain order (publish order); for `publish_now` it is
registration order among nonblocking entries; `publish_unordered` offers no ordering. Cross-flavor
ordering is not promised.

### Capacity and overflow

`capacity == 0` is unbounded. With `capacity > 0`: `drop_oldest` pops the front before
enqueueing the new item and increments `overflowed()`; `drop_newest` discards the incoming item,
increments `overflowed()`, and leaves the queue untouched; `reject` throws
`MailboxOverflowError` inside the delivery callback, which becomes that subscriber's `Failure`
and counts in the `failed` component of `dropped` (for `publish_now` the exception also reaches
the publisher). The overflow policy has no blocking variant: the callback may run on the
publisher's stack inside `publish_now`, and blocking there would deadlock the publisher.
`received()` counts frames pushed into the queue, including items later evicted by `drop_oldest`;
it is not `size() + overflowed()`. A closed mailbox ignores incoming pushes (no `received` /
`overflowed` increment).

### Receiving

`recv()` blocks until the queue is non-empty and returns the front item by move. If the mailbox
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

### Closing, queries and lifetime

`close()` is idempotent. It unsubscribes the underlying subscription (so no new frames target it;
already-snapshotted deliveries that have not started retire at delivery) and wakes every blocked
`recv`; queued items remain readable until drained. `closed()` is true afterwards. `valid()`
reports whether the handle is non-empty, not whether the mailbox is open: it stays true after
`close()`. `close()` on an invalid handle is a no-op.

`pattern()` returns the subscription pattern (empty for an invalid handle); `subscription()`
returns the underlying `Subscription` handle, whose `received()` / `dropped()` / `revoked()` count
at the delivery level, complementing the queue-level `received()` / `overflowed()`. `received()` /
`overflowed()` are queue counters, `size()` the current queue length, `closed()` the close flag.
`Mailbox` copies share the queue and subscription; destroying all copies unsubscribes (the last
`Subscription` destructor).

### Self-wait

Receiving from the mailbox inside a callback that is itself needed to fill the mailbox is a
deadlock by construction; the wait-site diagnosis applies only to frame waits, so avoid waiting on
a mailbox fed by your own frame. Publishing into a mailbox from a nonblocking callback is fine
(push never blocks).

## Example

```cpp
auto mb = shuttle::mailbox<Resp>("dev.resp", 16, shuttle::OverflowPolicy::drop_oldest);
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

## Failures

| Operation | Condition | Result |
|---|---|---|
| `mailbox<T>` / `mailbox_bytes` | malformed pattern | `TopicPatternError` |
| `mailbox<T>` | topic already bound to another tag | `TypeMismatchError` |
| `mailbox<T>` | `T` not copy-constructible | compile-time `static_assert` |
| `recv()` / `recv(timeout)` / `try_recv()` | invalid handle | `std::logic_error` |
| `recv()` | closed and queue drained | `MailboxClosed` |
| `recv(timeout)` | deadline expires first | `std::nullopt` |
| `try_recv()` | queue empty | `std::nullopt` |
| delivery into bounded mailbox with `reject` | queue full | `MailboxOverflowError` inside delivery → `Failure` / `failed` |
| delivery of unencodable typed frame to `mailbox_bytes` | no codec | `PublishError` recorded as `Failure` / `failed` |
