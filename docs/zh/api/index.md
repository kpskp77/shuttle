# API 参考

C++ 公开符号都声明在 `include/shuttle/` 下；`<shuttle/shuttle.hpp>` 一次包含全部声明。
SystemVerilog 侧只有包 `sv/shuttle_pkg.sv`。两边共用 topic 名称、类型标签、顺序、帧元数据和
终态计数；跨语言帧由 `svdpi` 后端传送。

本页给出每个符号的契约：调用位置、是否挂起、取消和撤销能否到达、失败如何表示，以及失败后
计数器怎么读。示例说明预期用法；规则本身在[概念](../concepts.md)和[架构](../architecture.md)
两页。

## 表格怎么读

一个调用要么在同一仿真时刻返回，要么挂起调用者整个进程。各页表格的列含义如下：

| 列 | 含义 |
|---|---|
| **挂起** | `no` 表示不进入 weave 阻塞点就返回；`queued` 表示只有操作无法立即完成时才挂起；`yes` 表示条件尚未满足时一定挂起；`bounded` 表示挂起同时带截止时间。 |
| **可取消** | 等待期间所属任务被取消时，`weave::CancelledError` 能否在该调用处抛出。不挂起的调用无法被取消。SV 侧没有异常；等待被取消时由 DPI 状态返回 `SHUTTLE_WAIT_CANCELLED`。 |
| **失败** | 挂起点常见的 `CancelledError` 之外的结果：类型化异常、返回值（`false` / `null` / `std::nullopt`），或者 `weave::fatal`。具体条件列在各节的失败表里。 |

表格给出符号和契约；完整签名（含默认参数）写在该节表格下方。等待的取消和帧的撤销是两件事：
取消由 weave 发起，作用在等待任务上；撤销由发布方发起，撤回的是一个帧
（`Publication::revoke()` / `shuttle_publication::revoke()`）。目标以 `revoked` 终止；等待该帧的
任务立刻醒来。等待任务本身被取消时，C++ 抛 `CancelledError`，SV 在框架接管的等待上观察到
`SHUTTLE_WAIT_CANCELLED`。

## C++ 头文件

依赖层次为 `types` → `exception` → `meta` → `codec` → `trigger` → `gate` → `publication` →
`subscription` → `publisher` → `mailbox` → `requester` → `broker`，依赖只向下。可以直接包含
单个头文件；推荐默认包含 `<shuttle/shuttle.hpp>`。

| 头文件 | 公开内容 | 参考 |
| --- | --- | --- |
| `<shuttle/types.hpp>` | `Capability`、`NowPolicy`、`NonBlocking` / `nb`、`OverflowPolicy`、`SubOptions`、`ByteCallback` | [基础类型与策略](cpp.md#types) |
| `<shuttle/meta.hpp>` | `Meta`：`topic_name`、`type_tag`、`topic_seq`、`corr_id`、`stamp` | [元数据](cpp.md#metadata) |
| `<shuttle/codec.hpp>` | `Writer`、`Reader`、`Codec<T>`、`has_codec_v`、`encode` / `decode`、`type_tag_of`、`SHUTTLE_REFLECT`、`SHUTTLE_REFLECT_DERIVED` | [编解码](cpp.md#codec) |
| `<shuttle/trigger.hpp>` | `Trigger`、`after(...)`、`after_all`、`after_any` | [延迟触发](cpp.md#triggers) |
| `<shuttle/gate.hpp>` | `Gate`：一个触发器加一个手动释放口 | [Gate](cpp.md#gate) |
| `<shuttle/publication.hpp>` | `Publication`、`Publication::Failure`、`revoke_topic`、`revoke_all`、`wait_topic`、`wait_all`、`quiesce_topic`、`quiesce_all` | [发布句柄与批量操作](cpp.md#publication) |
| `<shuttle/subscription.hpp>` | `Subscription`、`subscribe`、`subscribe_bytes`、`subscribe_with_cleanup` | [订阅](cpp.md#subscription) |
| `<shuttle/publisher.hpp>` | `Publisher<T>`：`publish_now`、`publish_serial`、`publish_concurrent`、retained | [发布者](cpp.md#publisher) |
| `<shuttle/mailbox.hpp>` | `Mailbox<T>`、`MailboxItem<T>`、`mailbox`、`mailbox_bytes` | [Mailbox](cpp.md#mailbox) |
| `<shuttle/requester.hpp>` | `Requester<TReq, TResp>`、`Call<TResp>`、`serve`、`serve_with_cleanup` | [请求与应答](cpp.md#requester) |
| `<shuttle/broker.hpp>` | `broker::TopicInfo`、`broker::topics()`、`broker::topic_info()` | [内省](cpp.md#introspection) |
| `<shuttle/exception.hpp>` | `ShuttleError`、`PublishError`、`CapabilityError`、`TypeMismatchError`、`TopicPatternError`、`DecodeError`、`MailboxClosed`、`MailboxOverflowError` | [异常](cpp.md#exceptions) |
| `<shuttle/detail/abi.hpp>` | 公开模板依赖的稳定第二层；不属于用户 API | — |
| `<shuttle/detail/trace.hpp>` | simlog 模块日志器 | — |
| `<shuttle/detail/wait.hpp>` | `detail::wait_wake`，由 mailbox、requester 和 `Publication::wait` 共用 | — |

## SystemVerilog 包

| 单元 | 公开内容 | 参考 |
| --- | --- | --- |
| `shuttle_pkg` 核心 | `shuttle_meta`、常量、`shuttle_publisher #(T)`、`shuttle_publication`、`shuttle_subscription`、`shuttle_sink`、`shuttle_sink_nb`、`shuttle_cleanup_sink`、`shuttle_subscribe`、`shuttle_subscribe_nb`、`shuttle_subscribe_with_cleanup` | [发布与订阅](sv.md#publishing-and-subscribing) |
| 触发器 | `shuttle_trigger`、`shuttle_edge_watch_class` / `shuttle_posedge_watch_class` / `shuttle_negedge_watch_class`、`weave_edge`（来自 `weave_pkg`） | [延迟触发](sv.md#triggers) |
| mailbox | `shuttle_mailbox`、`shuttle_mailbox_item` | [Mailbox](sv.md#mailbox) |
| 请求 / 应答 | `shuttle_requester #(TReq, TResp)`、`shuttle_call #(TResp)`、`shuttle_serve #(TReq, TResp)`、`shuttle_responder`、`shuttle_responder_nb`、`shuttle_cleanup_responder` | [请求与应答](sv.md#request-and-response) |
| 对象引用 | `shuttle_ref_publisher #(T)`、`shuttle_ref_subscription #(T)`、`shuttle_ref_mailbox #(T)`、`shuttle_ref_mailbox_item #(T)`、`shuttle_ref_sink` / `shuttle_ref_sink_nb` / `shuttle_ref_cleanup_sink`、`shuttle_ref_msg`、`shuttle_ref_codec`、`free`、`clear` | [对象引用](sv.md#object-references) |
| 编解码 | `shuttle_reflect_begin` / `shuttle_field` / `shuttle_reflect_end`、`shuttle_base`、`shuttle_u8` … `shuttle_vec_string` | [编解码](sv.md#codec) |

## 阻塞点与任务上下文

**weave 任务上下文**是执行 weave 任务体的进程。C++ 阻塞调用（blocking 订阅回调、
`Publication::wait`、`Mailbox::recv`、`Call::recv`，以及分发任务进入的 `Trigger` 等待）都是该
上下文里的 weave 阻塞点。所属任务被取消时，`weave::CancelledError` 在这个点注入。

| 类别 | 成员 | 任务上下文之外 |
|---|---|---|
| 会挂起的 C++ 调用 | `Publication::wait` / `result`、批量 `wait_*` 与 `quiesce_*`、`Mailbox::recv`、`Call::recv` / `wait_for` / `wait_all`、`Trigger::wait`（仅 broker 分发）、`Gate(Trigger)` 构造、带两个或更多触发器的 `after_any({...})`（构造时就启动竞争任务） | **致命**（同时做参数校验的调用则抛异常）；只有任务持有该上下文时才用 `wait(duration)`。blocking 订阅入口由后台投递任务调用，因此它处于任务上下文中。 |
| 不挂起的 C++ 调用 | `publish_now` 的同步段、`publish_serial` / `publish_concurrent`（立即返回）、`revoke*`、`cancel`、`unsubscribe`、`close`、`try_recv`、计数器、`set_retained`、`subscribe*`、`after(duration/Event/Pulse/Edge/Task)`、`after_all`、零个或一个触发器的 `after_any` | 合法。两个及以上触发器的 `after_any`，以及条件非立即就绪的 `Gate`，仍然需要任务上下文来启动竞争任务。 |
| 会挂起的 SV 调用 | `shuttle_publication::wait_done`、`shuttle_wait_topic`、`shuttle_wait_all`、`shuttle_quiesce_topic`、`shuttle_quiesce_all`、`shuttle_mailbox::recv`、`shuttle_call::recv` / `wait_for` / `wait_all` | 属于调用它的 SV 进程：挂起的是这个进程。SV 进程没有任务身份，因此这类等待无法由任务取消。撤销帧在框架接管的等待上给出 `SHUTTLE_WAIT_CANCELLED`。 |
| 不挂起的 SV 调用 | `publish_now` / `publish_serial` / `publish_concurrent` / `reply`（除 `publish_now` 的同步回调外立即返回）、`revoke`、`cancel`、`unsubscribe`、`close`、`try_recv`、`fire`、计数器、`set_retained`、`shuttle_subscribe*` | 合法。`shuttle_sink` 的 `invoke` 任务由后台投递任务进入，可以消耗仿真时间；`shuttle_sink_nb::invoke_nb` 是函数，不能挂起。 |

自等待诊断在等待点进行，位于第一次挂起之前：一个只能靠调用者自己完成、因而永远不会完成的
等待，会通过 `weave::fatal` 结束本次运行，不存在对应的异常类型。这包括：`Publication::wait`
等待的帧排在当前等待任务所在的链后面；在投递回调里调用 `wait_all` / `quiesce_all`；以及
`wait_topic` / `quiesce_topic` 的匹配范围覆盖了正在投递的帧。回调里等待一个无关 topic 是合法的。

## 失败分级

失败分三级。各节的**失败**表只列出该节符号自己能产生的结果。

| 级别 | 类型 | 常见原因 |
|---|---|---|
| 可恢复的使用错误 | `std::logic_error`、`std::invalid_argument` | 空句柄（`Publication::wait`、`Mailbox::recv`、`Requester::send_*`）、有界 mailbox 选择 `OverflowPolicy::block`、请求和应答 topic 相同或为空。异常在任何状态改动之前抛出。 |
| 运行期失败 | `ShuttleError` 家族、`weave::CancelledError`、类似 `std::optional` 的返回值通道（`false`、`null`、`std::nullopt`） | `PublishError`（编码失败 / 长度上限 / `publish_now` 重入超过上限 / 帧无法按 `T` 解码）、`CapabilityError`（`NowPolicy::reject`）、`TypeMismatchError`（同一 topic 出现两个类型标签）、`TopicPatternError`（通配符或段语法错误）、`DecodeError`（字节截断或尾部多余）、`MailboxClosed`、`MailboxOverflowError`。超时用 `false` 或 `nullopt` 表示，不抛异常。 |
| 契约违反 | `weave::fatal`，本次运行终止 | 自等待；没有任务上下文时调用 `Trigger::wait`；没有任务上下文时构造带竞争任务的 `after_any`；`publish_now` 内 `nb(...)` / `shuttle_sink_nb` 发生挂起。核心打印诊断，再经 weave 的失败通道结束运行。 |

`ShuttleError` 继承 `std::runtime_error`；`weave::CancelledError` 是 weave 自己的类型，不继承
`ShuttleError`。订阅回调自己抛出的异常不会由 broker 转抛给其他订阅者；broker 把它记为该目标的
`Failure`，而 `Publication::result()` 会重抛第一个失败。

SystemVerilog 侧没有异常。返回句柄的入口用 `null` 或无效对象（`valid()` 为 false）表示失败，原因
放在 `last_error()` 或 DPI 错误通道 `shuttle_c_last_error_()`；返回值的等待用 `ok` 输出或状态
日志。只有会令解码无法继续的畸形长度才使用 `$fatal`。

## 两边共用的契约

- **Topic。** 名称使用 NATS 语法：每个通配符独占一段；`*` 可以出现在任意段，`>` 只能作为最后
  一段，匹配一个或多个后续段。通配符只出现在订阅模式里，发布方传具体名称。畸形名称和模式在
  创建任何 broker 状态之前抛 `TopicPatternError`；只读内省查询不做校验。
- **类型标签。** 目标集合取 topic 名称与类型标签的交集，并在发布调用取快照时固定。类型不相交
  的订阅者不是目标，不出现在任何计数器里。C++ 的标签由 `SHUTTLE_REFLECT` 给出，SV 由
  `type_tag` 给出；没有反射的 C++ 类型退回 `typeid(T).name()`，只适合纯 C++ topic。SV 订阅必须
  显式给出标签（`"*"` 匹配所有标签；`""` 被拒绝），`shuttle_ref_*` 例外，默认 `$typename(T)`。
- **时间。** 仿真时间统一由 weave 提供。C++ 读 `weave::now()`，`Meta::stamp` 是
  `weave::time_point`；SV 读 `weave_now()`，用 `weave_ns` / `weave_us` / `weave_ms` / `weave_s`
  构造时长。SV 的超时参数都是 `longint ..._fs`，`0` 表示无限等待。线上传递的
  `shuttle_meta::stamp` 是飞秒计数。
- **句柄共享状态。** `Publication`、`Subscription`、`Mailbox`、`Call`、`Trigger` 和 `Gate` 都是
  指向共享状态的值句柄，复制一个句柄等于复制一份引用。`Subscription` 和 `Mailbox` 在最后一个
  句柄销毁时退订；`Publication` 完成后仍可查询；`Trigger` / `Gate` 的副本共享同一个条件。
- **一次注册 = 一个订阅者 = 一个入口。** 注册调用决定入口形态：blocking 回调可以消耗仿真时间，
  只由后台投递调用；nonblocking 回调由 `publish_now` 同步调用，`serial` / `concurrent` 也会调用
  它。要同时拥有两种行为，就注册两次。
- **终态。** 一个目标的投递以 `delivered`、`failed`、`retired`、`revoked` 或 `skipped` 结束；
  `deferred` 只是过渡路由状态。topic 和订阅者两级的计数器都满足
  `dropped = retired + skipped + failed + revoked`，并且
  `finished() == delivered + retired + failed + revoked`。
- **快照。** 帧的消息副本和目标集合在发布时固定。之后新增或退订订阅者，不改变这次发布的目标
  集合；已经进入快照、但在回调运行前退订的订阅者以 `retired` 结束，不是 `delivered`。
- **没有线程。** 模型在每个时刻只有一个活跃仿真进程；broker 状态没有锁，也没有原子量；任何
  公开对象都不允许从 OS 线程操作。
- **挂起前公布状态。** 调用一旦挂起，另一个进程就可能运行并检查调用方写过的全部状态。进入
  挂起之前，先把共享状态保持在一致状态。
- **C++17 是下限。** 任何公开头文件都不要求 C++20。
- **ABI。** `Meta::topic_name` 和 `Meta::type_tag` 是指向 broker 自有存储的 `std::string_view`
  （topic 表键和类型绑定的标签），在进程生命周期内有效；升级 `libshuttle.so` 仍要求用新头文件
  重新编译用户翻译单元。`include/shuttle/detail/abi.hpp` 是随包安装的第二层，不是用户入口：
  改它就是 ABI 变更。
- **诊断。** `detail/trace.hpp` 和 `sv/shuttle_trace.svh` 中的八个 simlog 日志器按职责划分
  （`shuttle.broker`、`shuttle.sub`、`shuttle.dispatch`、`shuttle.pub`、`shuttle.trigger`、
  `shuttle.svdpi`、`shuttle.mailbox`、`shuttle.requester`）。设置
  `SIMLOG_LEVEL="shuttle*=debug"` 可以看到生命周期和故障诊断行；`error` 级日志标出调用方可能
  漏掉的失败。

## 相关页面

- [概念](../concepts.md)：执行模型、发布方式、终态和撤销规则。
- [配方](../recipes.md)：基于同一套 API 的任务导向示例。
- [架构](../architecture.md)：broker 和分发路径这样设计的原因。
- [后端](../backends.md)：DPI 协议和后端约束。
