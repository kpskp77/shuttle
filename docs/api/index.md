# API reference

shuttle exposes one C++ surface under `include/shuttle/` and one SystemVerilog package under
`sv/shuttle_pkg.sv`. The two sides share topic names, type tags, ordering, frame metadata and
terminal-state accounting; the `svdpi` backend carries frames between them.

## C++ headers

Include the umbrella `<shuttle/shuttle.hpp>`, or one header at a time. The layering is
`types` → `exception` → `meta` → `codec` → `trigger` → `gate` → `publication` → `subscription` →
`publisher` → `mailbox` → `requester` → `broker`; dependencies point downwards only.

| Header | Public surface | Reference |
| --- | --- | --- |
| `types.hpp` | `NowPolicy`, `Capability`, `NonBlocking` / `nb`, `OverflowPolicy`, `SubOptions`, `ByteCallback` | [C++ API](cpp.md#message-declaration) |
| `meta.hpp` | `Meta` — `topic_name`, `type_tag`, `topic_seq`, `corr_id`, `stamp` | [C++ API](cpp.md#message-declaration) |
| `codec.hpp` | `Writer`, `Reader`, `Codec<T>`, `encode` / `decode`, `SHUTTLE_REFLECT`, `SHUTTLE_REFLECT_DERIVED` | [C++ API](cpp.md#message-declaration) |
| `publisher.hpp` | `Publisher<T>` — `publish_now`, `publish_serial`, `publish_concurrent`, retained | [C++ API](cpp.md#publishing) |
| `subscription.hpp` | `Subscription`, `subscribe`, `subscribe_bytes`, `subscribe_with_cleanup` | [C++ API](cpp.md#subscribing) |
| `publication.hpp` | `Publication`, `wait_topic`, `wait_all`, `quiesce_topic`, `quiesce_all`, `revoke_topic`, `revoke_all` | [C++ API](cpp.md#waiting-on-a-publication), [revoking](cpp.md#revoking-a-frame) |
| `trigger.hpp` | `Trigger`, `after(...)`, `after_all`, `after_any` | [C++ API](cpp.md#triggers) |
| `gate.hpp` | `Gate` — an open/close condition shared by triggers | [C++ API](cpp.md#triggers) |
| `mailbox.hpp` | `Mailbox<T>`, `MailboxItem<T>`, `mailbox`, `mailbox_bytes` | [C++ API](cpp.md#mailbox) |
| `requester.hpp` | `Requester<T>`, `Call<T>`, `serve`, `serve_with_cleanup` | [C++ API](cpp.md#request-response) |
| `broker.hpp` | `TopicInfo`, `broker::topics()`, `broker::topic_info()` | [C++ API](cpp.md#introspection) |
| `exception.hpp` | `ShuttleError`, `PublishError`, `CapabilityError`, `TypeMismatchError`, `TopicPatternError`, `DecodeError`, `MailboxClosed`, `MailboxOverflowError` | [C++ API](cpp.md#exceptions) |
| `detail/abi.hpp` | Stable second layer used by the templates; not part of the user API | — |
| `detail/trace.hpp` | The simlog module loggers | — |
| `detail/wait.hpp` | `detail::wait_wake`, shared by mailbox, requester and `Publication::wait` | — |

## SystemVerilog package

| Unit | Public surface | Reference |
| --- | --- | --- |
| `shuttle_pkg` | `shuttle_publisher`, `shuttle_subscription`, `shuttle_publication`, `shuttle_subscribe`, `shuttle_subscribe_nb`, `shuttle_subscribe_with_cleanup` | [SV API](sv.md#publishing) |
| triggers | `shuttle_trigger`, `shuttle_after`, `shuttle_after_all`, `shuttle_after_any`, `weave_edge`, `weave_pulse`, `shuttle_trigger_after_edge` | [SV API](sv.md#waiting-triggers) |
| mailbox | `shuttle_mailbox`, `shuttle_mailbox_item` | [SV API](sv.md#mailbox) |
| requester | `shuttle_requester`, `shuttle_call`, `shuttle_serve`, `shuttle_responder` | [SV API](sv.md#request-response) |
| references | `shuttle_ref_publisher`, `shuttle_ref_subscription`, `shuttle_ref_mailbox`, `shuttle_ref_mailbox_item`, `free`, `clear` | [SV API](sv.md#object-references) |

## Contracts both sides share

- **Topics.** Names use NATS syntax: each wildcard occupies a whole segment; `*` may appear
  in any segment, while `>` must be the last segment and matches the trailing tail. Wildcards
  belong to subscription patterns only; publishers pass concrete names.
- **Type tags.** A target set is the intersection of topic name and type tag, fixed when the
  publish call takes its snapshot. A type-disjoint subscriber is not a target and never affects a
  counter.
- **Time.** Simulation time is always weave's. C++ reads `weave::now()`; SV reads `weave_now()` and
  builds durations with `weave_ns` / `weave_us` / `weave_ms` / `weave_s`. Every SV timeout argument
  is `longint ..._fs`, with `0` meaning forever.
- **Terminal states.** `delivered`, `failed`, `retired`, `revoked` and `skipped` are the ways one
  target's delivery can end. `dropped = retired + skipped + failed + revoked` holds at topic and
  subscriber level.
- **Blocking points.** A blocking entry, `wait`, `recv` and a trigger wait need a weave task
  context. A nonblocking entry, `publish_now`'s synchronous segment and `revoke()` never suspend.

## Failures

`Publication::failures()` lists `{subscriber, error}` per failed target.
`shuttle::last_error()` / `shuttle_c_last_error_()` returns the latest immediate-call failure.
On the SV side, a revoked wait surfaces as `SHUTTLE_WAIT_CANCELLED`. A wait that can only be
completed by its own caller is diagnosed at the wait site and ends the run through
`weave::fatal`; no exception type is thrown for it.

## Language level and ABI

The C++ surface is C++17. `Meta::topic_name` and `Meta::type_tag` are `std::string_view`s into
broker-owned storage, so upgrading `libshuttle.so` requires recompiling user translation units
against the new headers.
