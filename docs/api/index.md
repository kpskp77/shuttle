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

## C++ headers

The layering is `types` → `exception` → `meta` → `codec` → `trigger` → `gate` → `publication` →
`subscription` → `publisher` → `mailbox` → `requester` → `broker`; dependencies point downwards
only. Including one header directly is supported; including `<shuttle/shuttle.hpp>` is the
recommended default.

| Header | Public surface | Reference |
| --- | --- | --- |
| `<shuttle/types.hpp>` | `Capability`, `NowPolicy`, `NonBlocking` / `nb`, `OverflowPolicy`, `SubOptions`, `ByteCallback` | [Types](cpp/core.md#types) |
| `<shuttle/meta.hpp>` | `Meta` — `topic_name`, `type_tag`, `topic_seq`, `corr_id`, `stamp` | [Metadata](cpp/core.md#metadata) |
| `<shuttle/codec.hpp>` | `Writer`, `Reader`, `Codec<T>`, `has_codec_v`, `encode` / `decode`, `type_tag_of`, `SHUTTLE_REFLECT`, `SHUTTLE_REFLECT_DERIVED` | [Codec](cpp/codec.md) |
| `<shuttle/trigger.hpp>` | `Trigger`, `after(...)`, `after_all`, `after_any` | [Triggers](cpp/triggers.md#triggers) |
| `<shuttle/gate.hpp>` | `Gate` — a trigger plus a manual release | [Gate](cpp/triggers.md#gate) |
| `<shuttle/publication.hpp>` | `Publication`, `Publication::Failure`, `revoke_topic`, `revoke_all`, `wait_topic`, `wait_all`, `quiesce_topic`, `quiesce_all` | [Publication](cpp/publish.md#publication) |
| `<shuttle/subscription.hpp>` | `Subscription`, `subscribe`, `subscribe_bytes`, `subscribe_with_cleanup` | [Subscription](cpp/publish.md#subscription) |
| `<shuttle/publisher.hpp>` | `Publisher<T>` — `publish_now`, `publish_serial`, `publish_ordered`, `publish_unordered`, retained | [Publisher](cpp/publish.md#publisher) |
| `<shuttle/mailbox.hpp>` | `Mailbox<T>`, `MailboxItem<T>`, `mailbox`, `mailbox_bytes` | [Mailbox](cpp/mailbox.md) |
| `<shuttle/requester.hpp>` | `Requester<TReq, TResp>`, `Call<TResp>`, `serve`, `serve_with_cleanup` | [Requester](cpp/requester.md) |
| `<shuttle/broker.hpp>` | `broker::TopicInfo`, `broker::topics()`, `broker::topic_info()` | [Introspection](cpp/publish.md#introspection) |
| `<shuttle/exception.hpp>` | `ShuttleError`, `PublishError`, `CapabilityError`, `TypeMismatchError`, `TopicPatternError`, `DecodeError`, `MailboxClosed`, `MailboxOverflowError` | [Exceptions](cpp/core.md#exceptions) |
| `<shuttle/detail/abi.hpp>` | Stable second layer used by the public templates; not part of the user API | — |
| `<shuttle/detail/trace.hpp>` | The simlog module loggers | — |
| `<shuttle/detail/wait.hpp>` | `detail::wait_wake`, shared by mailbox, requester and `Publication::wait` | — |

## SystemVerilog package

| Unit | Public surface | Reference |
| --- | --- | --- |
| `shuttle_pkg` core | `shuttle_meta`, constants, `shuttle_publisher #(T)`, `shuttle_publication`, `shuttle_subscription`, `shuttle_sink`, `shuttle_sink_nb`, `shuttle_cleanup_sink`, `shuttle_subscribe`, `shuttle_subscribe_nb`, `shuttle_subscribe_with_cleanup` | [Publishing and subscribing](sv/publish.md) |
| triggers | `shuttle_trigger`, `shuttle_edge_watch_class` / `shuttle_posedge_watch_class` / `shuttle_negedge_watch_class`, `weave_edge` (from `weave_pkg`) | [Triggers](sv/triggers.md) |
| mailbox | `shuttle_mailbox #(T)` / `shuttle_mailbox_bytes`, `shuttle_mailbox_item #(T)` | [Mailbox](sv/mailbox.md) |
| request / response | `shuttle_requester #(TReq, TResp)`, `shuttle_call #(TResp)`, `shuttle_publisher #(T)::reply` | [Request and response](sv/requester.md) |
| references | `` `shuttle_reflect_begin(T) `` + `` `shuttle_this(shuttle_ref #(T)) ``, `shuttle_ref #(T)::free` / `clear` | [Object references](sv/codec-and-refs.md#object-references) |
| codec | `shuttle_reflect_begin` / `shuttle_field` / `shuttle_reflect_end`, `shuttle_base`, `shuttle_u8` … `shuttle_vec_string` | [Codec](sv/codec-and-refs.md#codec) |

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
an invalid object (`valid()` false) and log the reason at error level on the owning logger.
`shuttle_requester` also exposes `last_error()` for its own construction and `send_*` failures, and
`shuttle_publication::first_error()` exposes a delivery failure. Waits do not throw: some report
success through an `ok` output, while the rest return nothing and log timeout or failure through
the trace. `$fatal` is reserved for a malformed codec length that would make decoding impossible.

## Related

- [Concepts](../concepts.md) — the execution model, publish flavors, terminal states and
  revocation rules these APIs implement.
- [Recipes](../recipes.md) — task-oriented examples built on the same surface.
- [Architecture](../architecture.md) — why the broker and dispatch paths behave this way.
- [Backends](../backends.md) — the DPI protocol and backend obligations.
