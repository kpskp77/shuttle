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

## 语言标准与 ABI

公开头文件按 C++17 编译，不需要 C++20 特性。`Meta::topic_name` 和 `Meta::type_tag`
是指向 broker 自有存储的 `std::string_view`，在进程生命周期内有效；升级 `libshuttle.so`
后仍要用新头文件重新编译用户翻译单元。`include/shuttle/detail/abi.hpp` 是随包安装的第二层，
供公开模板使用，不是用户入口；改动它就是 ABI 变更。详见[快速开始：C++ 标准与 ABI](../getting-started.md#c-标准与-abi)。

## 按主题查阅

- [基础类型、元数据与异常](cpp/core.md)：`types.hpp`、`meta.hpp`、`exception.hpp`，涵盖共用词汇、帧元数据和异常类。
- [编解码](cpp/codec.md)：`codec.hpp` 中的 `Writer`、`Reader`、`Codec<T>`、编码辅助和反射宏。
- [发布、投递与内省](cpp/publish.md)：`publication.hpp`、`subscription.hpp`、`publisher.hpp`、`broker.hpp`，涵盖帧、订阅、发布方式、批量等待和 broker 查询。
- [延迟触发与 Gate](cpp/triggers.md)：`trigger.hpp`、`gate.hpp` 的延迟条件和手动放行。
- [Mailbox](cpp/mailbox.md)：`mailbox.hpp` 中带队列的订阅者，可设置队列上界。
- [请求与应答](cpp/requester.md)：`requester.hpp` 中的 `Requester`、`Call`、`serve` 和应答路由。
