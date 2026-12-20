# API 参考

shuttle 在 C++ 和 SystemVerilog 两侧提供同一组消息原语。两边共用 topic 名称、类型标签、顺序、帧元数据
和终态计数，跨语言帧由 `svdpi` 后端传送。

本参考说明每个符号的行为：调用位置、是否到达阻塞点、取消和撤销能否到达、失败如何报告，以及失败后
计数器怎么读。示例说明预期用法；规则本身在[概念](../concepts.md)和[架构](../architecture.md)
两页。

## 参考页面

- [编解码与二进制布局](codec.md)：C++ 和 SV 共用的类型映射与二进制布局。
- [C++ API](cpp.md)：头文件、公开符号和主题页面。
- [SystemVerilog API](sv.md)：包内单元、公开类和主题页面。

## 失败分级

失败分三级。各节的**失败**表只列出该节符号自己能产生的结果。

| 级别 | 类型 | 常见原因 |
|---|---|---|
| 可恢复的使用错误 | `std::logic_error`、`std::invalid_argument` | 空句柄（`Publication::wait`、`Mailbox::recv`、`Requester::send_*`）、请求和应答 topic 相同或为空。异常在任何状态改动之前抛出。 |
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
