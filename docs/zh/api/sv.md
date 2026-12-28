# SystemVerilog API

SV 侧的公开接口都在包 `sv/shuttle/shuttle_pkg.sv` 里，编译时依赖 `weave_pkg` 和 `simlog_pkg`，用 `import shuttle_pkg::*;` 引入。消息反射宏和外部编解码器宏在 `sv/shuttle/reflect.svh`，在包之后、编译单元作用域里包含。包定义了主题页引用的公开类、接口和函数；以 `_` 结尾的标识符是内部辅助标识符，不在这些页面中列出。

各主题页同时展示对应的 C++ 声明。SV 与 C++ 共用的类型映射和二进制布局见[编解码与二进制布局](codec.md)，反射宏见[反射宏](reflection.md)，类型标识见[类型标签](typetag.md)。

SV 侧没有异常。返回句柄的构造函数或工厂用 `null` 报告失败，或者返回一个 `valid()` 为 false 的对象；原因写在所属 simlog logger 的 `error` 级日志里，`shuttle_requester` 和 `shuttle_publisher` 还用 `last_error()` 暴露原因。等待结果通过 `ok == 0` 输出或 trace 日志报告超时和失败。

## 约定

所有 SV 超时都是 `longint ..._fs` 参数，单位为飞秒，这是整个仿真统一的单位；`0` 表示一直等。时间界用 `weave_ns` / `weave_us` / `weave_ms` / `weave_s` 构造，不要写裸整数字面量去赌某个 timescale；读当前时间用 `weave_now()`。包自己的 timeunit/timeprecision 是 `1ps/1ps`，时间值过边界时仍然一律用飞秒。

## 包内单元

| 单元 | 公开内容 | 参考 |
| --- | --- | --- |
| 发布与订阅 | `shuttle_publisher #(T, C)`、`shuttle_publication`、`shuttle_subscription`、`shuttle_subscriber #(T)`、`shuttle_subscribe_bytes` / `_nb` / `_with_cleanup`、`shuttle_sink`、`shuttle_sink_nb`、`shuttle_sink_with_cleanup`、`shuttle_meta` | [发布与订阅](publish.md) |
| 延迟触发 | `shuttle_trigger`、`shuttle_edge_watch_class` / `shuttle_posedge_watch_class` / `shuttle_negedge_watch_class`、`weave_edge`（来自 `weave_pkg`） | [SystemVerilog 触发器](triggers.md#sv-triggers) |
| Mailbox | `shuttle_mailbox #(T, C)` / `shuttle_mailbox_bytes`、`shuttle_mailbox_item #(T)` | [Mailbox](mailbox.md) |
| 类型标签 | `shuttle_type_tag #(T)::get()`、`` `shuttle_register_type(T, "Tag") `` | [类型标签](typetag.md) |
| 反射 | `shuttle_reflect_begin` / `shuttle_field` / `shuttle_base` / `shuttle_reflect_end`、`shuttle_reflect_this(T)`、`shuttle_codec_begin` / `shuttle_codec_end`、`shuttle_codec_base`、生成的 `type_tag` / `encode` / `decode` | [反射宏](reflection.md) |
| 请求与应答 | `shuttle_requester #(TReq, TResp, CReq, CResp)`、`shuttle_request_handle #(TResp)`、`shuttle_publisher #(TResp, CResp)::reply` | [请求与应答](requester.md) |
| 编解码 | `shuttle_packer #(T, C)::unpack`、`shuttle_codec_u8` … `shuttle_codec_vec_string`、`shuttle_codec_vec #(E, C)`、`shuttle_codec_vec_enum #(E)`、`shuttle_codec_vec_ref #(T)`、`shuttle_codec_ref #(T)::free` / `clear` | [编解码与二进制布局](codec.md) |
