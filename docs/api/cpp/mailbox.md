# Mailbox

**Header:** `<shuttle/mailbox.hpp>`

A `Mailbox<T>` is a subscriber with a queue: "wait for the next frame" instead of "run a callback
for every frame". It registers a nonblocking entry whose body only pushes into the queue, so it
is a normal subscriber for targeting, retained replay and counters, and its queue is independent
of broker state.

## At a glance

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

## Contracts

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

## Failures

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

## Example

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
