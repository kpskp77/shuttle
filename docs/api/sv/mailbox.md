# Mailbox

An SV mailbox is a pure-SV subscription queue: it registers through `shuttle_subscribe_nb` (its
push never blocks), owns an SV queue and a `weave_notify` wakeup, and needs no DPI mailbox entry.
The typed and raw classes mirror C++ `Mailbox<T>` and `mailbox_bytes`.

## At a glance

- `shuttle_mailbox_item #(T)` — queue item holding a decoded value of type `T` and the frame's
  `shuttle_meta`.
- `shuttle_mailbox #(T)` — typed mailbox using `T::type_tag`.
- `shuttle_mailbox_bytes` — raw mailbox using the `"*"` filter; its item value is the encoded
  payload bytes.

## Overflow policy constants

```systemverilog
localparam int SHUTTLE_OVERFLOW_DROP_OLDEST = 0;
localparam int SHUTTLE_OVERFLOW_DROP_NEWEST = 1;
```

`SHUTTLE_OVERFLOW_REJECT` has no SV counterpart: SV has no exception to reject with.

## Classes

```systemverilog
typedef byte shuttle_bytes_t[];

class shuttle_mailbox_item #(type T = shuttle_bytes_t);
  T            value;
  shuttle_meta meta;
  function new(input T d, input shuttle_meta m);
endclass

class shuttle_mailbox #(type T);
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

### Construction and capacity

The constructor registers a nonblocking subscriber: `shuttle_mailbox #(T)` uses `T::type_tag`,
while `shuttle_mailbox_bytes` uses `"*"` for every tag. `capacity == 0` is unbounded; a bounded
mailbox uses `SHUTTLE_OVERFLOW_DROP_OLDEST` (default) or `SHUTTLE_OVERFLOW_DROP_NEWEST`.
Pattern or type failures leave the mailbox unusable; DPI logs the reason. `valid()` is true when
construction registered successfully; it is a handle check, not an open-state check, so it remains
true after `close()`. Check `closed()` for open state.

### Receiving and closing

`try_recv(item)` returns `1` and pops the oldest item, or returns `0` with `item = null` when the
queue is empty. It does not block and works on a closed mailbox to drain queued items.

`recv(ok, item, timeout_fs)` blocks until an item is available, the deadline expires, or the
mailbox is closed and drained. On success `ok = 1` and `item` is the oldest item; on timeout or
closed-plus-drained it sets `ok = 0` and `item = null`. `timeout_fs = 0` waits forever. The queue
is checked before the deadline, so an already-delivered frame never turns into a timeout.

`close()` is idempotent: it unsubscribes (no new frames are targeted; snapshotted not-yet-started
deliveries retire) and wakes every blocked `recv`; queued frames stay readable until drained.
Calling `close()` on an already-closed mailbox does nothing. `closed()` is true after `close()`.

### Counters and ordering

`size()` is the current queued item count. `received()` counts frames pushed into the queue,
including items later evicted by `drop_oldest`; a closed mailbox ignores new pushes.
`overflowed()` counts items dropped due to a bounded queue: `drop_oldest` pops the front and
counts; `drop_newest` discards the incoming item and counts. Queue-level `received()` /
`overflowed()` / `size()` are separate from the subscription's delivery-level `dropped` counters.
A mailbox is a normal subscriber and receives retained replay like any other.

Queue order equals callback invocation order: `publish_serial` uses join order, `publish_ordered`
uses per-subscriber chain order (publish order), and `publish_now` uses registration order among
nonblocking entries; `publish_unordered` promises no ordering. Cross-flavor ordering is not
promised.

### Mailbox item

`shuttle_mailbox_item #(T)` carries `value` of type `T` and the frame's `shuttle_meta`; it mirrors
`shuttle::MailboxItem<T>`. A typed mailbox decodes each frame with `T::unpack(payload)` inside its
nonblocking delivery callback, so `try_recv` / `recv` hand back the decoded value (for a reflected
class, the object handle) directly. `shuttle_mailbox_bytes` uses the default
`shuttle_mailbox_item` (`T = shuttle_bytes_t`): its `value` is the raw encoded payload bytes.

### Failure reporting

SV has no exceptions: pattern/type registration errors log through the subscription path; queue
overflow under `drop_*` counts `overflowed`; an empty `recv` after close is reported by
`ok == 0`, not an exception. A `recv` on a `null` mailbox handle is a null object dereference;
check `valid()` after construction. `try_recv` / `recv` move items out of the queue; `close()`
does not erase them.
