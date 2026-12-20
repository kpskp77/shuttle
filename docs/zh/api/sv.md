# SystemVerilog API

SV 侧的公开接口都在包 `sv/shuttle/shuttle_pkg.sv` 里，编译时依赖 `weave_pkg` 和 `simlog_pkg`，用 `import shuttle_pkg::*;` 引入。消息反射宏在 `sv/shuttle/reflect.svh`，在包之后、编译单元作用域里包含。包定义了下文各页引用的公开类、接口和函数；以 `_` 结尾的标识符是内部辅助项，不在这些页面中列出。

SV 侧没有异常。返回句柄的构造函数或工厂用 `null` 报告失败，或者返回一个 `valid()` 为 false 的对象；原因记在所属 simlog logger 的 `error` 级日志里，`shuttle_requester` 还通过 `last_error()` 暴露它。等待则通过 `ok == 0` 输出或 trace 日志报告超时和失败。

## 包内单元

| 单元 | 公开内容 | 参考 |
| --- | --- | --- |
| 核心约定 | `shuttle_meta`、共享常量、元数据与载荷辅助 | [约定与诊断](sv/core.md) |
| 发布与订阅 | `shuttle_publisher #(T)`、`shuttle_publication`、`shuttle_subscription`、`shuttle_sink`、`shuttle_sink_nb`、`shuttle_cleanup_sink`、`shuttle_subscribe`、`shuttle_subscribe_nb`、`shuttle_subscribe_with_cleanup` | [发布与订阅](sv/publish.md) |
| 触发器 | `shuttle_trigger`、`shuttle_edge_watch_class` / `shuttle_posedge_watch_class` / `shuttle_negedge_watch_class`、`weave_edge`（来自 `weave_pkg`） | [延迟触发](sv/triggers.md) |
| mailbox | `shuttle_mailbox #(T)` / `shuttle_mailbox_bytes`、`shuttle_mailbox_item #(T)` | [Mailbox](sv/mailbox.md) |
| 请求 / 应答 | `shuttle_requester #(TReq, TResp)`、`shuttle_call #(TResp)`、`shuttle_publisher #(T)::reply` | [请求与应答](sv/requester.md) |
| 对象引用 | `` `shuttle_reflect_begin(T) `` + `` `shuttle_this(shuttle_ref #(T)) ``、`shuttle_ref #(T)::free` / `clear` | [对象引用](sv/codec-and-refs.md#object-references) |
| 编解码 | `shuttle_reflect_begin` / `shuttle_field` / `shuttle_reflect_end`、`shuttle_base`、`shuttle_u8` … `shuttle_vec_string` | [编解码](sv/codec-and-refs.md#codec) |
