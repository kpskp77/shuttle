# C++ API

The C++ public surface lives under `include/shuttle/`. Include `<shuttle/shuttle.hpp>` for the
whole surface, or one header directly. The headers are layered `types` → `exception` → `meta` →
`codec` → `trigger` → `gate` → `publication` → `subscription` → `publisher` → `mailbox` →
`requester` → `broker`; dependencies point downwards only.

The topic pages together reference every public C++ symbol: signature, scheduling and cancellation
contract, failure modes and counters. Each page also shows the matching SystemVerilog declarations.
The type mapping and binary layout shared with SV are in
[Codecs and binary layout](codec.md), reflection macros are in [Reflection macros](reflection.md),
and type identity is in [Type tags](typetag.md).

## Headers

| Header | Public surface | Reference |
| --- | --- | --- |
| `<shuttle/types.hpp>` | `NowPolicy`, `NonBlocking` / `nb`, `ByteCallback` | [Publishing and subscribing](publish.md) |
| `<shuttle/meta.hpp>` | `Meta` — `topic_name`, `type_tag`, `topic_seq`, `corr_id`, `stamp` | [Frame metadata](publish.md#frame-metadata) |
| `<shuttle/trigger.hpp>` | `Trigger`, `after(...)`, `after_all`, `after_any` | [C++ triggers](triggers.md#cpp-triggers) |
| `<shuttle/gate.hpp>` | `Gate` — a trigger plus a manual release | [Gate](triggers.md#cpp-gate) |
| `<shuttle/publication.hpp>` | `Publication`, `Publication::Failure`, `revoke_topic`, `revoke_all`, `wait_topic`, `wait_all`, `quiesce_topic`, `quiesce_all` | [Publication](publish.md#publication), [Batch revocation and waits](publish.md#batch-revocation-and-waits) |
| `<shuttle/subscription.hpp>` | `Subscription`, `subscribe`, `subscribe_bytes` (blocking / nonblocking / cleanup overloads) | [Subscription](publish.md#subscription) |
| `<shuttle/publisher.hpp>` | `Publisher<T, C>` — `publish_now`, `publish_serial`, `publish_ordered`, `publish_unordered` | [Publisher](publish.md#publisher) |
| `<shuttle/mailbox.hpp>` | `OverflowPolicy`, `Mailbox<T>`, `MailboxItem<T>`, `mailbox`, `mailbox_bytes` | [Mailbox](mailbox.md) |
| `<shuttle/requester.hpp>` | `Requester<TReq, TResp, CReq, CResp>`, `RequestHandle<TResp>`, `serve` (blocking / nonblocking / cleanup overloads) | [Request and response](requester.md) |
| `<shuttle/broker.hpp>` | `broker::TopicInfo`, `broker::topics()`, `broker::topic_info()` | [Introspection](publish.md#introspection) |
| `<shuttle/codec.hpp>` | `Writer`, `Reader`, `Codec<T>`, `FieldsCodec<T>`, `VectorCodec<T, C>`, `ArrayCodec<T, N, C>`, `has_codec_v`, `encode` / `decode`, `TypeTag<T>`, `type_tag_of`, `SHUTTLE_REFLECT_BEGIN` / `SHUTTLE_FIELD` / `SHUTTLE_FIELD_AS` / `SHUTTLE_BASE` / `SHUTTLE_REFLECT_END`, `SHUTTLE_REFLECT`, `SHUTTLE_REFLECT_DERIVED` | [Reflection macros](reflection.md), [Type tags](typetag.md), [Codecs and binary layout](codec.md) |
| `<shuttle/exception.hpp>` | `ShuttleError`, `PublishError`, `CapabilityError`, `TypeMismatchError`, `TopicPatternError`, `DecodeError`, `MailboxClosed`, `MailboxOverflowError` | [Exceptions](cpp.md#exceptions) |
| `<shuttle/detail/interface.hpp>` | Internal interfaces used by the public templates; not part of the user API | — |
| `<shuttle/detail/trace.hpp>` | The simlog module loggers | — |
| `<shuttle/detail/wait.hpp>` | `detail::wait_wake`, shared by mailbox, requester and `Publication::wait` | — |

## Exceptions {#exceptions}

**Header:** `<shuttle/exception.hpp>`

All shuttle-defined exception classes derive from `ShuttleError`, which derives from
`std::runtime_error`. Every class has an out-of-line destructor/key function so exceptions thrown in
`libshuttle.so` can be caught across a DSO boundary in `simv`.

Standard-library exceptions also appear: `std::logic_error` for an empty handle
(`Publication::wait`/`result`, `Mailbox::recv`/`try_recv`), `std::invalid_argument` for invalid
topic pairs (`Requester` constructor, `serve`). Weave's `CancelledError` is thrown at in-weave
blocking points when a task is cancelled; it is not a `ShuttleError`. Self-wait and unattachable
waits end the run through `weave::fatal`; no exception class is defined for them. Each topic page
lists the failure conditions and exceptions its API raises.
