# C++ API

C++ 公开接口都在 `include/shuttle/` 下。包含 `<shuttle/shuttle.hpp>` 可以拿到全部声明，也可以单独包含某个头文件。头文件层次为 `types` → `exception` → `meta` → `codec` → `trigger` → `gate` → `publication` → `subscription` → `publisher` → `mailbox` → `requester` → `broker`，依赖只向下。

各主题页合起来给出每个 C++ 公开符号的签名、调度与取消契约、失败模式和计数器，同时并列展示对应的 SystemVerilog 声明。C++ 与 SV 共用的类型映射和二进制布局见[编解码](codec.md)，反射宏见[反射宏](reflection.md)，类型标识见[类型标签](typetag.md)。

## 头文件

| 头文件 | 公开内容 | 参考 |
| --- | --- | --- |
| `<shuttle/types.hpp>` | `NowPolicy`、`NonBlocking` / `nb`、`ByteCallback` | [发布与订阅](publish.md) |
| `<shuttle/meta.hpp>` | `Meta`：`topic_name`、`type_tag`、`topic_seq`、`corr_id`、`stamp` | [帧元数据](publish.md#frame-metadata) |
| `<shuttle/trigger.hpp>` | `Trigger`、`after(...)`、`after_all`、`after_any` | [C++ 触发器](triggers.md#cpp-triggers) |
| `<shuttle/gate.hpp>` | `Gate`：一个触发器加一个手动释放口 | [Gate](triggers.md#cpp-gate) |
| `<shuttle/publication.hpp>` | `Publication`、`Publication::Failure`、`revoke_topic`、`revoke_all`、`wait_topic`、`wait_all`、`quiesce_topic`、`quiesce_all` | [发布句柄](publish.md#publication)、[批量撤销、快照等待与静止等待](publish.md#batch-revocation-and-waits) |
| `<shuttle/subscription.hpp>` | `Subscription`、`subscribe`、`subscribe_bytes`（各含 blocking / nonblocking / 清理钩子重载） | [订阅](publish.md#subscription) |
| `<shuttle/publisher.hpp>` | `Publisher<T, C>`：`publish_now`、`publish_serial`、`publish_ordered`、`publish_unordered` | [发布](publish.md#publisher) |
| `<shuttle/mailbox.hpp>` | `OverflowPolicy`、`Mailbox<T>`、`MailboxItem<T>`、`mailbox`、`mailbox_bytes` | [Mailbox](mailbox.md) |
| `<shuttle/requester.hpp>` | `Requester<TReq, TResp, CReq, CResp>`、`RequestHandle<TResp>`、`serve`（各含 blocking / nonblocking / 清理钩子重载） | [请求与应答](requester.md) |
| `<shuttle/broker.hpp>` | `broker::TopicInfo`、`broker::topics()`、`broker::topic_info()` | [内省](publish.md#introspection) |
| `<shuttle/codec.hpp>` | `Writer`、`Reader`、`Codec<T>`、`FieldsCodec<T>`、`VectorCodec<T, C>`、`ArrayCodec<T, N, C>`、`has_codec_v`、`encode` / `decode`、`TypeTag<T>`、`type_tag_of`、`SHUTTLE_REFLECT_BEGIN` / `SHUTTLE_FIELD` / `SHUTTLE_FIELD_AS` / `SHUTTLE_BASE` / `SHUTTLE_BASE_AS` / `SHUTTLE_REFLECT_END`、`SHUTTLE_REFLECT`、`SHUTTLE_REFLECT_DERIVED` | [反射宏](reflection.md)、[类型标签](typetag.md)、[编解码](codec.md) |
| `<shuttle/exception.hpp>` | `ShuttleError`、`PublishError`、`CapabilityError`、`TypeMismatchError`、`TopicPatternError`、`DecodeError`、`MailboxClosed`、`MailboxOverflowError` | [异常](cpp.md#exceptions) |
| `<shuttle/detail/interface.hpp>` | 公开模板用到的内部接口；不属于用户 API | — |
| `<shuttle/detail/trace.hpp>` | simlog 模块日志器 | — |
| `<shuttle/detail/wait.hpp>` | `detail::wait_wake`，由 mailbox、requester 和 `Publication::wait` 共用 | — |

## 异常 {#exceptions}

**头文件：** `<shuttle/exception.hpp>`

shuttle 定义的异常类都继承 `ShuttleError`，`ShuttleError` 继承 `std::runtime_error`。每个类都有一个非内联的析构函数 / 关键函数，保证 `libshuttle.so` 抛出的异常在 `simv` 里可以跨 DSO 边界捕获。

标准库异常也会出现：`std::logic_error` 对应空句柄（`Publication::wait`/`result`、`Mailbox::recv`/`try_recv`），`std::invalid_argument` 对应非法的 topic 组合（`Requester` 构造、`serve`）。任务被取消时，weave 在 weave 内阻塞点抛出 `CancelledError`；它不是 `ShuttleError`。自等待和无法挂载的等待用 `weave::fatal` 结束运行，没有对应的异常类。各主题页会在自己的失败表里列出可能抛出的异常。
