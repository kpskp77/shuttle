# API 参考

C++ 公开符号都声明在 `include/shuttle/` 下；`<shuttle/shuttle.hpp>` 一次包含全部声明。
SystemVerilog 侧只有包 `sv/shuttle/shuttle_pkg.sv`。两边共用 topic 名称、类型标签、顺序、帧元数据和
终态计数；跨语言帧由 `svdpi` 后端传送。

本页给出每个符号的契约：调用位置、是否到达阻塞点、取消和撤销能否到达、失败如何表示，以及失败后
计数器怎么读。示例说明预期用法；规则本身在[概念](../concepts.md)和[架构](../architecture.md)
两页。

## 表格怎么读

一个调用要么在同一仿真时刻返回，要么停在阻塞点上，让调用者整个进程挂起。各页表格的列含义如下：

| 列 | 含义 |
|---|---|
| **挂起** | `no` 表示不进入阻塞点就返回；`queued` 表示只有操作无法立即完成时才进入阻塞点；`yes` 表示条件尚未满足时一定进入阻塞点；`bounded` 表示这次等待另带截止时间。 |
| **可取消** | 等待期间所属任务被取消时，`weave::CancelledError` 能否在该调用处抛出。不进入阻塞点的调用无法取消，无主等待也不能取消。SV 侧没有异常；等待被取消时由 DPI 状态返回 `SHUTTLE_WAIT_CANCELLED`。 |
| **失败** | weave 内阻塞点上常见的 `CancelledError` 之外的结果：类型化异常、返回值（`false` / `null` / `std::nullopt`），或者 `weave::fatal`。具体条件列在各节的失败表里。 |

## C++ 头文件

依赖层次为 `types` → `exception` → `meta` → `codec` → `trigger` → `gate` → `publication` →
`subscription` → `publisher` → `mailbox` → `requester` → `broker`，依赖只向下。可以直接包含
单个头文件；推荐默认包含 `<shuttle/shuttle.hpp>`。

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

## SystemVerilog 包

| 单元 | 公开内容 | 参考 |
| --- | --- | --- |
| `shuttle_pkg` 核心 | `shuttle_meta`、常量、`shuttle_publisher #(T)`、`shuttle_publication`、`shuttle_subscription`、`shuttle_sink`、`shuttle_sink_nb`、`shuttle_cleanup_sink`、`shuttle_subscribe`、`shuttle_subscribe_nb`、`shuttle_subscribe_with_cleanup` | [发布与订阅](sv/publish.md) |
| 触发器 | `shuttle_trigger`、`shuttle_edge_watch_class` / `shuttle_posedge_watch_class` / `shuttle_negedge_watch_class`、`weave_edge`（来自 `weave_pkg`） | [延迟触发](sv/triggers.md) |
| mailbox | `shuttle_mailbox #(T)` / `shuttle_mailbox_bytes`、`shuttle_mailbox_item #(T)` | [Mailbox](sv/mailbox.md) |
| 请求 / 应答 | `shuttle_requester #(TReq, TResp)`、`shuttle_call #(TResp)`、`shuttle_publisher #(T)::reply` | [请求与应答](sv/requester.md) |
| 对象引用 | `` `shuttle_reflect_begin(T) `` + `` `shuttle_this(shuttle_ref #(T)) ``、`shuttle_ref #(T)::free` / `clear` | [对象引用](sv/codec-and-refs.md#object-references) |
| 编解码 | `shuttle_reflect_begin` / `shuttle_field` / `shuttle_reflect_end`、`shuttle_base`、`shuttle_u8` … `shuttle_vec_string` | [编解码](sv/codec-and-refs.md#codec) |

## 失败分级

失败分三级。各节的**失败**表只列出该节符号自己能产生的结果。

| 级别 | 类型 | 常见原因 |
|---|---|---|
| 可恢复的使用错误 | `std::logic_error`、`std::invalid_argument` | 空句柄（`Publication::wait`、`Mailbox::recv`、`Requester::send_*`）、有界 mailbox 选择 `OverflowPolicy::block`、请求和应答 topic 相同或为空。异常在任何状态改动之前抛出。 |
| 运行期失败 | `ShuttleError` 家族、`weave::CancelledError`、类似 `std::optional` 的返回值通道（`false`、`null`、`std::nullopt`） | `PublishError`（编码失败 / 长度上限 / `publish_now` 重入超过上限 / 帧无法按 `T` 解码）、`CapabilityError`（`NowPolicy::reject`）、`TypeMismatchError`（同一 topic 出现两个类型标签）、`TopicPatternError`（通配符或段语法错误）、`DecodeError`（字节截断或尾部多余）、`MailboxClosed`、`MailboxOverflowError`。超时用 `false` 或 `nullopt` 表示，不抛异常。 |
| 契约违反 | `weave::fatal`，本次运行终止 | 自等待；没有任务上下文时用 `Trigger::wait` 等待 `after(const Task&)`；`publish_now` 内 `nb(...)` / `shuttle_sink_nb` 到达阻塞点。核心打印诊断，再经 weave 的失败通道结束运行。 |

`ShuttleError` 继承 `std::runtime_error`；`weave::CancelledError` 是 weave 自己的类型，不继承
`ShuttleError`。订阅回调自己抛出的异常不会由 broker 转抛给其他订阅者；broker 把它记为该目标的
`Failure`，而 `Publication::result()` 会重抛第一个失败。

SystemVerilog 侧没有异常。返回句柄的入口用 `null` 或无效对象（`valid()` 为 false）表示失败，
并把原因记在所属 logger 的 `error` 级日志里。`shuttle_requester` 还通过 `last_error()` 暴露自身
构造和 `send_*` 失败的原因，`shuttle_publication::first_error()` 暴露一次投递失败。等待不抛
异常：有的用 `ok` 输出报告是否成功，没有输出参数的等待则把超时或失败写进 trace 日志。只有会令
解码无法继续的畸形长度才使用 `$fatal`。

## 相关页面

- [概念](../concepts.md)：执行模型、发布方式、终态和撤销规则。
- [配方](../recipes.md)：基于同一套 API 的任务导向示例。
- [架构](../architecture.md)：broker 和分发路径这样设计的原因。
- [后端](../backends.md)：DPI 协议和后端约束。
