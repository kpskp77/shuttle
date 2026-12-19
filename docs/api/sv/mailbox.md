# Mailbox

An SV mailbox is a pure-SV subscription queue: it registers through `shuttle_subscribe_nb` (its
push never blocks), owns an SV queue and a `weave_notify` wakeup, and needs no DPI mailbox entry.
The typed and raw classes mirror C++ `Mailbox<T>` and `mailbox_bytes`:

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

| Member | Suspends | Contract |
|---|---|---|
| `new(pattern, capacity, overflow)` | no | Registers a nonblocking subscriber: `shuttle_mailbox #(T)` uses `T::type_tag`, while `shuttle_mailbox_bytes` uses `"*"` (every tag). `capacity == 0` is unbounded. `overflow` is `SHUTTLE_OVERFLOW_DROP_OLDEST` (default) or `SHUTTLE_OVERFLOW_DROP_NEWEST`. Pattern/type failures leave the mailbox unusable; DPI logs the reason. |
| `valid()` | no | True when construction registered successfully; it is a handle check, not an "open" check — after `close()` it remains true. Check `closed()` for open state. |
| `try_recv(item)` | no | Returns `1` and pops the oldest item, or `0` with `item = null` when empty. Does not block and works on a closed mailbox to drain queued items. |
| `recv(ok, item, timeout_fs)` | queued, at most `timeout_fs` | Blocks until an item is available, the deadline expires, or the mailbox is closed and drained. On success `ok = 1` and `item` is the oldest item; `ok = 0`, `item = null` on timeout or closed+drained. `timeout_fs = 0` waits forever. The queue is checked before the deadline, so an already-delivered frame never turns into a timeout. |
| `size()` | no | Current queued item count. |
| `received()` | no | Frames pushed into the queue (including items later evicted by `drop_oldest`). A closed mailbox ignores new pushes. |
| `overflowed()` | no | Items dropped due to a bounded queue: `drop_oldest` pops the front and counts; `drop_newest` discards the incoming item and counts. |
| `closed()` | no | True after `close()`. |
| `close()` | no | Idempotent: unsubscribes (no new frames targeted; snapshotted not-yet-started deliveries retire) and wakes every blocked `recv`; queued frames stay readable until drained. `close()` on an already-closed mailbox does nothing. |

- **Ordering.** Queue order = callback invocation order: `publish_serial` join order,
  `publish_ordered` per-subscriber chain order (publish order), `publish_now` registration
  order among nonblocking entries; `publish_unordered` promises no ordering. Cross-flavor
  ordering is not promised.
- **Counters.** Queue-level `received()` / `overflowed()` / `size()` are separate from the
  subscription's delivery-level `dropped` counters (a mailbox is a normal subscriber and receives
  retained replay like any other). `try_recv` / `recv`/ `recv(timeout)` move items out of the
  queue; `close()` does not erase them.
- **Mailbox item.** `shuttle_mailbox_item #(T)` carries `value` of type `T` and the frame's
  `shuttle_meta`; it mirrors `shuttle::MailboxItem<T>`. A typed mailbox decodes each frame with
  `T::unpack(payload)` inside its nonblocking delivery callback, so `try_recv` / `recv` hand back
  the decoded value (for a reflected class, the object handle) directly. `shuttle_mailbox_bytes`
  uses the default `shuttle_mailbox_item` (`T = shuttle_bytes_t`): its `value` is the raw encoded
  payload bytes.
- **Failure reporting.** No SV exceptions: pattern/type registration errors log through the
  subscription path; queue overflow under `drop_*` counts `overflowed`; an empty `recv` after close
  is reported by `ok == 0` (not an exception). A `recv` on a `null` mailbox handle is a null object
  dereference; check `valid()` after construction.
