# API 参考

shuttle 的公开接口分两边：`include/shuttle/` 下的 C++ 头文件，以及 `sv/shuttle_pkg.sv` 里的 SystemVerilog 包。两边共用 topic 名、类型标签、顺序、帧元信息和终态记账；跨边界传输由 `svdpi` 后端负责。

## C++ 头文件

可以只包含总头 `<shuttle/shuttle.hpp>`，也可以单独包含某个头文件。分层顺序是 `types` → `exception` → `meta` → `codec` → `trigger` → `gate` → `publication` → `subscription` → `publisher` → `mailbox` → `requester` → `broker`，依赖只允许指向下层。

| 头文件 | 公开内容 | 参考 |
| --- | --- | --- |
| `types.hpp` | `NowPolicy`、`Capability`、`NonBlocking` / `nb`、`OverflowPolicy`、`SubOptions`、`ByteCallback` | [C++ API](cpp.md#声明消息) |
| `meta.hpp` | `Meta`：`topic_name`、`type_tag`、`topic_seq`、`corr_id`、`stamp` | [C++ API](cpp.md#声明消息) |
| `codec.hpp` | `Writer`、`Reader`、`Codec<T>`、`encode` / `decode`、`SHUTTLE_REFLECT`、`SHUTTLE_REFLECT_DERIVED` | [C++ API](cpp.md#声明消息) |
| `publisher.hpp` | `Publisher<T>`：`publish_now`、`publish_serial`、`publish_concurrent`、retained | [C++ API](cpp.md#发布) |
| `subscription.hpp` | `Subscription`、`subscribe`、`subscribe_bytes`、`subscribe_with_cleanup` | [C++ API](cpp.md#订阅) |
| `publication.hpp` | `Publication`、`wait_topic`、`wait_all`、`quiesce_topic`、`quiesce_all`、`revoke_topic`、`revoke_all` | [C++ API](cpp.md#等待发布完成)、[撤销](cpp.md#撤销一帧) |
| `trigger.hpp` | `Trigger`、`after(...)`、`after_all`、`after_any` | [C++ API](cpp.md#触发器) |
| `gate.hpp` | `Gate`：触发器共享的开合条件 | [C++ API](cpp.md#触发器) |
| `mailbox.hpp` | `Mailbox<T>`、`MailboxItem<T>`、`mailbox`、`mailbox_bytes` | [C++ API](cpp.md#mailbox) |
| `requester.hpp` | `Requester<T>`、`Call<T>`、`serve`、`serve_with_cleanup` | [C++ API](cpp.md#请求-应答) |
| `broker.hpp` | `TopicInfo`、`broker::topics()`、`broker::topic_info()` | [C++ API](cpp.md#内省) |
| `exception.hpp` | `ShuttleError`、`PublishError`、`CapabilityError`、`TypeMismatchError`、`TopicPatternError`、`DecodeError`、`MailboxClosed`、`MailboxOverflowError` | [C++ API](cpp.md#异常) |
| `detail/abi.hpp` | 模板依赖的稳定第二层，不属于用户 API | — |
| `detail/trace.hpp` | simlog 模块 logger | — |
| `detail/wait.hpp` | `detail::wait_wake`，mailbox、requester 与 `Publication::wait` 共用 | — |

## SystemVerilog 包

| 单元 | 公开内容 | 参考 |
| --- | --- | --- |
| `shuttle_pkg` | `shuttle_publisher`、`shuttle_subscription`、`shuttle_publication`、`shuttle_subscribe`、`shuttle_subscribe_nb`、`shuttle_subscribe_with_cleanup` | [SV API](sv.md#发布) |
| 触发器 | `shuttle_trigger`、`shuttle_after`、`shuttle_after_all`、`shuttle_after_any`、`weave_edge`、`weave_pulse`、`shuttle_trigger_after_edge` | [SV API](sv.md#等待与触发器) |
| mailbox | `shuttle_mailbox`、`shuttle_mailbox_item` | [SV API](sv.md#mailbox) |
| requester | `shuttle_requester`、`shuttle_call`、`shuttle_serve`、`shuttle_responder` | [SV API](sv.md#请求-应答) |
| 对象引用 | `shuttle_ref_publisher`、`shuttle_ref_subscription`、`shuttle_ref_mailbox`、`shuttle_ref_mailbox_item`、`free`、`clear` | [SV API](sv.md#对象引用) |

## 两边共用的约定

- **topic。** 名字遵循 NATS 语法：两种通配符都必须独占一段；`*` 可以出现在任意段，`>` 只能放在最后一段，匹配末尾的剩余段。通配符只出现在订阅 pattern 里，发布方写具体名字。
- **类型标签。** 目标集合取 topic 名和类型标签的交集，在发布时拍快照，之后固定。类型不匹配的订阅者不算目标，也不出现在任何计数器里。
- **时间。** 仿真时间始终来自 weave。C++ 读 `weave::now()`；SV 读 `weave_now()`，时长用 `weave_ns` / `weave_us` / `weave_ms` / `weave_s` 构造。SV 的超时实参都是 `longint ..._fs`，`0` 表示永不超时。
- **终态。** 一个目标的投递可能以 `delivered`、`failed`、`retired`、`revoked` 或 `skipped` 结束。topic 和订阅者两级都满足 `dropped = retired + skipped + failed + revoked`。
- **阻塞点。** blocking 入口、`wait`、`recv` 和 trigger 等待需要 weave 任务上下文。nonblocking 入口、`publish_now` 的同步段和 `revoke()` 不会挂起。

## 失败

`Publication::failures()` 按失败目标列出 `{subscriber, error}`。`shuttle::last_error()` / `shuttle_c_last_error_()` 返回最近一次立即调用失败。SV 侧被撤销的等待表现为 `SHUTTLE_WAIT_CANCELLED`。只能由调用者自己完成的等待会在等待处诊断，并经 `weave::fatal` 结束运行；也不为它定义异常类型。

## 语言级别与 ABI

C++ 公开接口按 C++17 提供。`Meta::topic_name` 和 `Meta::type_tag` 是指向 broker 自有存储的 `std::string_view`，因此升级 `libshuttle.so` 后，用户翻译单元要用新头文件重新编译。
