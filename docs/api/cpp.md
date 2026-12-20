# C++ API

The C++ public surface lives under `include/shuttle/`. Include `<shuttle/shuttle.hpp>` for the
whole surface, or one header directly. The headers are layered `types` → `exception` → `meta` →
`codec` → `trigger` → `gate` → `publication` → `subscription` → `publisher` → `mailbox` →
`requester` → `broker`; dependencies point downwards only.

The pages below together reference every public C++ symbol: signature, scheduling and cancellation
contract, failure modes and counters.

## Headers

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
