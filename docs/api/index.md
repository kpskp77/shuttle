# API reference

Every C++ public symbol is declared under `include/shuttle/`; `<shuttle/shuttle.hpp>` includes
the whole surface. The SystemVerilog half is the package `sv/shuttle/shuttle_pkg.sv`. Both halves share
topic names, type tags, ordering, frame metadata and terminal-state accounting, and the `svdpi`
backend carries frames across the language boundary.

This reference documents the contract of each symbol: where it may be called from, whether it
suspends, whether a cancellation or revocation can reach it, which failures it raises, and how the
counters then read. The examples pin the intended use; the rules behind them are in
[Concepts](../concepts.md) and [Architecture](../architecture.md).

## How to read a page

A call either returns in the same simulation instant or suspends the caller's whole process. The
tables use these columns:

| Column | Meaning |
|---|---|
| **Suspends** | `no` — returns without reaching a blocking point; `queued` — parks only when the operation cannot complete immediately; `yes` — parks whenever the stated condition is not already satisfied; `bounded` — the wait also has a deadline leg. |
| **Cancellable** | Whether `weave::CancelledError` can be injected at that call when the owning task is cancelled while it waits. Calls that do not park are never cancellable, and neither is an ownerless wait (one made outside a task context). On the SV side there are no exceptions: a cancelled wait returns `SHUTTLE_WAIT_CANCELLED` from the DPI status. |
| **Failures** | Outcomes other than the omnipresent `CancelledError` at an in-weave blocking point: a typed exception, a return value (`false` / `null` / `std::nullopt`), or `weave::fatal`. The exact conditions are listed under each section's **Failures** table. |

A table shows the symbol and its contract; the full signature, including default arguments, is in
the section below the table. A cancelled **wait** and a revoked **frame** are different things:
cancellation is weave cancelling the waiting task, revocation is a publisher withdrawing a frame
(`Publication::revoke()` / `shuttle_publication::revoke()`). A revoked frame settles its targets
`revoked`; a wait on it wakes immediately (C++ throws `CancelledError` only if the waiting task
itself is cancelled; SV observes `SHUTTLE_WAIT_CANCELLED`).

## C++ headers

The layering is `types` → `exception` → `meta` → `codec` → `trigger` → `gate` → `publication` →
`subscription` → `publisher` → `mailbox` → `requester` → `broker`; dependencies point downwards
only. Including one header directly is supported; including `<shuttle/shuttle.hpp>` is the
recommended default.

| Header | Public surface | Reference |
| --- | --- | --- |
| `<shuttle/types.hpp>` | `Capability`, `NowPolicy`, `NonBlocking` / `nb`, `OverflowPolicy`, `SubOptions`, `ByteCallback` | [Types](cpp.md#types) |
| `<shuttle/meta.hpp>` | `Meta` — `topic_name`, `type_tag`, `topic_seq`, `corr_id`, `stamp` | [Metadata](cpp.md#metadata) |
| `<shuttle/codec.hpp>` | `Writer`, `Reader`, `Codec<T>`, `has_codec_v`, `encode` / `decode`, `type_tag_of`, `SHUTTLE_REFLECT`, `SHUTTLE_REFLECT_DERIVED` | [Codec](cpp.md#codec) |
| `<shuttle/trigger.hpp>` | `Trigger`, `after(...)`, `after_all`, `after_any` | [Triggers](cpp.md#triggers) |
| `<shuttle/gate.hpp>` | `Gate` — a trigger plus a manual release | [Gate](cpp.md#gate) |
| `<shuttle/publication.hpp>` | `Publication`, `Publication::Failure`, `revoke_topic`, `revoke_all`, `wait_topic`, `wait_all`, `quiesce_topic`, `quiesce_all` | [Publication](cpp.md#publication) |
| `<shuttle/subscription.hpp>` | `Subscription`, `subscribe`, `subscribe_bytes`, `subscribe_with_cleanup` | [Subscription](cpp.md#subscription) |
| `<shuttle/publisher.hpp>` | `Publisher<T>` — `publish_now`, `publish_serial`, `publish_ordered`, `publish_unordered`, retained | [Publisher](cpp.md#publisher) |
| `<shuttle/mailbox.hpp>` | `Mailbox<T>`, `MailboxItem<T>`, `mailbox`, `mailbox_bytes` | [Mailbox](cpp.md#mailbox) |
| `<shuttle/requester.hpp>` | `Requester<TReq, TResp>`, `Call<TResp>`, `serve`, `serve_with_cleanup` | [Requester](cpp.md#requester) |
| `<shuttle/broker.hpp>` | `broker::TopicInfo`, `broker::topics()`, `broker::topic_info()` | [Introspection](cpp.md#introspection) |
| `<shuttle/exception.hpp>` | `ShuttleError`, `PublishError`, `CapabilityError`, `TypeMismatchError`, `TopicPatternError`, `DecodeError`, `MailboxClosed`, `MailboxOverflowError` | [Exceptions](cpp.md#exceptions) |
| `<shuttle/detail/abi.hpp>` | Stable second layer used by the public templates; not part of the user API | — |
| `<shuttle/detail/trace.hpp>` | The simlog module loggers | — |
| `<shuttle/detail/wait.hpp>` | `detail::wait_wake`, shared by mailbox, requester and `Publication::wait` | — |

## SystemVerilog package

| Unit | Public surface | Reference |
| --- | --- | --- |
| `shuttle_pkg` core | `shuttle_meta`, constants, `shuttle_publisher #(T)`, `shuttle_publication`, `shuttle_subscription`, `shuttle_sink`, `shuttle_sink_nb`, `shuttle_cleanup_sink`, `shuttle_subscribe`, `shuttle_subscribe_nb`, `shuttle_subscribe_with_cleanup` | [Publishing and subscribing](sv.md#publishing-and-subscribing) |
| triggers | `shuttle_trigger`, `shuttle_edge_watch_class` / `shuttle_posedge_watch_class` / `shuttle_negedge_watch_class`, `weave_edge` (from `weave_pkg`) | [Triggers](sv.md#triggers) |
| mailbox | `shuttle_mailbox`, `shuttle_mailbox_item` | [Mailbox](sv.md#mailbox) |
| request / response | `shuttle_requester #(TReq, TResp)`, `shuttle_call #(TResp)`, `shuttle_serve #(TReq, TResp)`, `shuttle_responder`, `shuttle_responder_nb`, `shuttle_cleanup_responder` | [Request and response](sv.md#request-and-response) |
| references | `shuttle_ref_publisher #(T)`, `shuttle_ref_subscription #(T)`, `shuttle_ref_mailbox #(T)`, `shuttle_ref_mailbox_item #(T)`, `shuttle_ref_sink` / `shuttle_ref_sink_nb` / `shuttle_ref_cleanup_sink`, `shuttle_ref_msg`, `shuttle_ref_codec`, `free`, `clear` | [Object references](sv.md#object-references) |
| codec | `shuttle_reflect_begin` / `shuttle_field` / `shuttle_reflect_end`, `shuttle_base`, `shuttle_u8` … `shuttle_vec_string` | [Codec](sv.md#codec) |

## Blocking points and task context

A **task context** is a process running a weave task body. Shuttle's waits use weave's
classification unchanged:

| Weave wait kind | Shuttle members | Outside a task context |
|---|---|---|
| Leaf wait | `Event::wait`, `Pulse::wait`, `Edge::wait`, `weave::sleep`, `weave::wait_until` (`Trigger::wait` reaches the first three and `sleep` over `after(Event/Pulse/Edge/duration)` on the dispatch task) | Legal. It is an **ownerless wait**, with no cancellation leg. |
| Synchronization composite wait | `Publication::wait` / `result`, batch `wait_*` and `quiesce_*`, `Mailbox::recv` / `recv(timeout)`, `Call::recv` / `wait_for` / `wait_all`, and `Trigger::wait` over those triggers | Legal; it parks through a leaf wait. An ownerless call is simply not cancellable. |
| Task-lifecycle composite wait | `Trigger::wait` over `after(const weave::Task&)` (`Task::await`) | **Fatal** — this wait holds task state and has no ownerless form. |
| Calls that do not enter a blocking point (C++) | `publish_now`'s synchronous section, `publish_serial` / `publish_ordered` / `publish_unordered` (return immediately), `revoke*`, `cancel`, `unsubscribe`, `close`, `try_recv`, counters, `set_retained`, `subscribe*`, `after(duration/Event/Pulse/Edge/Task)`, `after_all`, `after_any` with zero or one trigger | Legal. |
| SV waits | `shuttle_publication::wait_done`, `shuttle_wait_topic`, `shuttle_wait_all`, `shuttle_quiesce_topic`, `shuttle_quiesce_all`, `shuttle_mailbox::recv`, `shuttle_call::recv` / `wait_for` / `wait_all` | Synchronization composite waits across DPI. In a plain SV process they are ownerless; inside an SV subscriber or responder task they run in that task's context and cancellation arrives as `SHUTTLE_WAIT_CANCELLED`. |
| Calls that do not enter a blocking point (SV) | `publish_now` / `publish_serial` / `publish_ordered` / `publish_unordered` / `reply` (return immediately except `publish_now`'s synchronous callbacks), `revoke`, `cancel`, `unsubscribe`, `close`, `try_recv`, `fire`, counters, `set_retained`, `shuttle_subscribe*` | Legal. A `shuttle_sink` `invoke` task runs in a background delivery task and may consume time; `shuttle_sink_nb::invoke_nb` is a function and must not reach a blocking point. |

A blocking subscriber entry is invoked by a background delivery task, so its waits are in a task
context. `after_any` with two or more triggers and `Gate` over a non-immediate condition are not
waits themselves: they schedule racing tasks at construction, so call them from a task context and
never from a nonblocking callback.

Self-wait diagnosis runs at the wait site, before the first blocking point: a wait that can only be
completed by its own caller ends the run through `weave::fatal`, and no exception type exists for
it. That includes `Publication::wait` on a frame queued behind the waiting task's chain,
`wait_all` / `quiesce_all` from inside a delivery callback, and `wait_topic` / `quiesce_topic`
whose pattern covers the frame being delivered. Waiting for an unrelated topic from a callback is
legal.

## Failures

Failures have three grades. A section's **Failures** table lists the entries its own symbols can
produce.

| Grade | Types | Typical cause |
|---|---|---|
| Recoverable misuse | `std::logic_error`, `std::invalid_argument` | Empty handle (`Publication::wait`, `Mailbox::recv`, `Requester::send_*`), bounded mailbox with `OverflowPolicy::block`, identical/empty request and response topics. Thrown before any state is mutated. |
| Operational failure | `ShuttleError` family, `weave::CancelledError`, `std::optional`-like return channels (`false`, `null`, `std::nullopt`) | `PublishError` (encode failure / length limit / `publish_now` nesting past the reentrancy bound / frame not materialized as `T`), `CapabilityError` (`NowPolicy::reject`), `TypeMismatchError` (two type tags on one topic), `TopicPatternError` (wildcard or segment syntax), `DecodeError` (truncated/trailing bytes), `MailboxClosed`, `MailboxOverflowError`. A timeout is a `false` or `nullopt`, not an exception. |
| Contract violation | `weave::fatal` — the run ends | A self-wait, `Trigger::wait` over `after(const Task&)` without a task context, or `nb(...)` / `shuttle_sink_nb` reaching a blocking point inside `publish_now`. The core prints the diagnosis and terminates through weave's failure channel. |

`ShuttleError` derives from `std::runtime_error`; `weave::CancelledError` is weave's type and does
not derive from `ShuttleError`. A subscriber callback's own exception is not rethrown by the
broker to other subscribers: it is recorded as that target's `Failure`, and `Publication::result()`
rethrows the first one.

On the SystemVerilog side there are no exceptions. Handle-returning entry points return `null` or
an invalid object (`valid()` false) and record the reason in `last_error()` / the DPI error channel
`shuttle_c_last_error_()`; value-returning waits use an `ok` output or a status trace. `$fatal`
is reserved for a malformed codec length that would make decoding impossible.

## Contracts shared by both sides

- **Topics.** Names use NATS syntax: each wildcard occupies a whole segment; `*` may appear in
  any segment, while `>` must be the last segment and matches one or more trailing segments.
  Wildcards belong to subscription patterns only; publishers pass concrete names. Malformed names
  and patterns throw `TopicPatternError` before any broker state is created. Read-only
  introspection queries are not validated.
- **Type tags.** A target set is the intersection of topic name and type tag, fixed when the
  publish call takes its snapshot. A type-disjoint subscriber is not a target and never affects a
  counter. The tag is the string given to `SHUTTLE_REFLECT` / the SV `type_tag`; a type without
  reflection falls back to `typeid(T).name()` on C++ and is fit only for pure-C++ topics. An SV
  subscription requires its tag explicitly (`"*"` matches every tag; `""` is rejected) except
  `shuttle_ref_*`, which defaults to `$typename(T)`.
- **Time.** Simulation time is always weave's. C++ reads `weave::now()` and `Meta::stamp` is a
  `weave::time_point`; SV reads `weave_now()` and builds durations with `weave_ns` / `weave_us` /
  `weave_ms` / `weave_s`. Every SV timeout argument is `longint ..._fs`, with `0` meaning forever.
  The wire carries the femtosecond count in `shuttle_meta::stamp`.
- **Handles share.** `Publication`, `Subscription`, `Mailbox`, `Call`, `Trigger` and `Gate` are
  value handles over shared state: copying one copies the reference. `Subscription` and
  `Mailbox` unsubscribe when the last handle is destroyed; a `Publication` stays usable after
  completion; a `Trigger` / `Gate` copy shares its condition.
- **One registration = one subscriber = one entry.** The callback entry is fixed by the
  registering call: a blocking callback may consume simulation time and runs only from background
  delivery; a nonblocking callback is invoked synchronously by `publish_now` and also by
  `serial` / `ordered`. Register twice to have both behaviours.
- **Terminal states.** `delivered`, `failed`, `retired`, `revoked` and `skipped` are the ways one
  target's delivery can end; `deferred` is transient routing. `dropped = retired + skipped +
  failed + revoked` holds at topic and subscriber level, and `finished() == delivered + retired +
  failed + revoked`.
- **Snapshots.** The message copy and the subscriber set of a frame are fixed at publish time.
  Late subscribe/unsubscribe does not change the target set; a snapshotted subscriber that
  unsubscribes before its callback runs ends `retired`, not `delivered`.
- **No threads.** The model has one active simulation process per instant; broker state has no
  locks and no atomics, and no public object is meant to be touched from an OS thread.
- **State is consistent before you suspend.** Once a call reaches a blocking point, another process
  may run and inspect everything the caller has written. Leave shared state consistent before that
  blocking point.
- **C++17 is the floor.** No public header requires a C++20 feature.
- **ABI.** `Meta::topic_name` and `Meta::type_tag` are `std::string_view`s into broker-owned
  storage (the topic-table key and the type binding's tag). They remain valid for the process;
  upgrading `libshuttle.so` still requires recompiling user translation units against the new
  headers. `include/shuttle/detail/abi.hpp` is an installed second layer, not a user entry point:
  changing it is an ABI change.
- **Diagnostics.** The eight simlog loggers in `detail/trace.hpp` and `sv/shuttle/trace.svh` are
  one module per concern (`shuttle.broker`, `shuttle.sub`, `shuttle.dispatch`, `shuttle.pub`,
  `shuttle.trigger`, `shuttle.svdpi`, `shuttle.mailbox`, `shuttle.requester`). Set
  `SIMLOG_LEVEL="shuttle*=debug"` to see lifecycle and failure-diagnosis lines; an `error`-level
  line marks a failure the caller would otherwise swallow.

## Related

- [Concepts](../concepts.md) — the execution model, publish flavors, terminal states and
  revocation rules these APIs implement.
- [Recipes](../recipes.md) — task-oriented examples built on the same surface.
- [Architecture](../architecture.md) — why the broker and dispatch paths behave this way.
- [Backends](../backends.md) — the DPI protocol and backend obligations.
