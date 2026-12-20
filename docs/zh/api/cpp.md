# C++ API

C++ 公开接口都在 `include/shuttle/` 下。包含 `<shuttle/shuttle.hpp>` 可以拿到全部声明，也可以单独包含某个头文件。头文件层次为 `types` → `exception` → `meta` → `codec` → `trigger` → `gate` → `publication` → `subscription` → `publisher` → `mailbox` → `requester` → `broker`，依赖只向下。

下面各页合起来给出每个 C++ 公开符号的签名、调度与取消契约、失败模式和计数器。

## 头文件

| 头文件 | 公开内容 | 参考 |
| --- | --- | --- |
| `<shuttle/types.hpp>` | `Capability`、`NowPolicy`、`NonBlocking` / `nb`、`OverflowPolicy`、`SubOptions`、`ByteCallback` | [基础类型与策略](cpp/core.md#types) |
| `<shuttle/meta.hpp>` | `Meta`：`topic_name`、`type_tag`、`topic_seq`、`corr_id`、`stamp` | [元数据](cpp/core.md#metadata) |
| `<shuttle/codec.hpp>` | `Writer`、`Reader`、`Codec<T>`、`has_codec_v`、`encode` / `decode`、`type_tag_of`、`SHUTTLE_REFLECT`、`SHUTTLE_REFLECT_DERIVED` | [编解码](cpp/codec.md) |
| `<shuttle/trigger.hpp>` | `Trigger`、`after(...)`、`after_all`、`after_any` | [延迟触发](cpp/triggers.md#triggers) |
| `<shuttle/gate.hpp>` | `Gate`：一个触发器加一个手动释放口 | [Gate](cpp/triggers.md#gate) |
| `<shuttle/publication.hpp>` | `Publication`、`Publication::Failure`、`revoke_topic`、`revoke_all`、`wait_topic`、`wait_all`、`quiesce_topic`、`quiesce_all` | [发布句柄与批量操作](cpp/publish.md#publication) |
| `<shuttle/subscription.hpp>` | `Subscription`、`subscribe`、`subscribe_bytes`、`subscribe_with_cleanup` | [订阅](cpp/publish.md#subscription) |
| `<shuttle/publisher.hpp>` | `Publisher<T>`：`publish_now`、`publish_serial`、`publish_ordered`、`publish_unordered`、retained | [发布者](cpp/publish.md#publisher) |
| `<shuttle/mailbox.hpp>` | `Mailbox<T>`、`MailboxItem<T>`、`mailbox`、`mailbox_bytes` | [Mailbox](cpp/mailbox.md) |
| `<shuttle/requester.hpp>` | `Requester<TReq, TResp>`、`Call<TResp>`、`serve`、`serve_with_cleanup` | [请求与应答](cpp/requester.md) |
| `<shuttle/broker.hpp>` | `broker::TopicInfo`、`broker::topics()`、`broker::topic_info()` | [内省](cpp/publish.md#introspection) |
| `<shuttle/exception.hpp>` | `ShuttleError`、`PublishError`、`CapabilityError`、`TypeMismatchError`、`TopicPatternError`、`DecodeError`、`MailboxClosed`、`MailboxOverflowError` | [异常](cpp/core.md#exceptions) |
| `<shuttle/detail/abi.hpp>` | 公开模板依赖的稳定第二层；不属于用户 API | — |
| `<shuttle/detail/trace.hpp>` | simlog 模块日志器 | — |
| `<shuttle/detail/wait.hpp>` | `detail::wait_wake`，由 mailbox、requester 和 `Publication::wait` 共用 | — |
