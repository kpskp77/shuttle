# SystemVerilog API

SV 侧的公开接口都在包 `sv/shuttle/shuttle_pkg.sv` 里，编译时依赖 `weave_pkg` 和 `simlog_pkg`，用 `import shuttle_pkg::*;` 引入。消息反射宏在 `sv/shuttle/reflect.svh`，在包之后、编译单元作用域里包含。包定义了下文各页引用的公开类、接口和函数；以 `_` 结尾的标识符是内部辅助项，不在这些页面中列出。

SV 侧没有异常。返回句柄的构造函数或工厂用 `null` 报告失败，或者返回一个 `valid()` 为 false 的对象；如果类有 `last_error()`，失败原因就从那里读取。其余失败写入 simlog trace，等待则通过 `ok == 0` 输出或 `SHUTTLE_WAIT_*` 状态报告超时和失败。`shuttle_c_last_error_()` 是 DPI 错误通道，供那些没有 `last_error()` 的立即返回入口使用。

## 按主题查阅

- [约定与诊断](sv/core.md)：超时和调度规则、共享常量、元数据与载荷布局、原语选择、失败和诊断。
- [发布与订阅](sv/publish.md)：接口、注册函数、句柄、发布方式和批量操作。
- [延迟触发](sv/triggers.md)：`shuttle_trigger` 和接口边沿监听的包装类。
- [Mailbox](sv/mailbox.md)：`shuttle_mailbox`、`shuttle_mailbox_item` 和字节 mailbox。
- [请求与应答](sv/requester.md)：`shuttle_requester`、`shuttle_call`，以及发布者的 `reply`。
- [编解码与对象引用](sv/codec-and-refs.md)：反射宏、载荷辅助、字段编解码器和 `shuttle_ref #(T)`。

## 相关页面

- [C++ API](cpp.md) — 这里每个类在 C++ 侧的对应接口。
- [概念](../concepts.md) — 顺序、快照、终态和撤销这些共用规则。
- [做法](../recipes.md) — 面向任务的 SV 与混合语言示例。
- [后端](../backends.md) — DPI 入口表、错误通道和 `SvScopeGuard` 行为。
