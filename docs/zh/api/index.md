# API 参考

shuttle 在 C++ 和 SystemVerilog 两侧提供同一组消息原语。绝大多数 API 语义在两种语言里完全一致，差别只在声明形式。因此这份参考按概念组织，不按语言拆开：每个主题页只讲一次共享行为，再把 C++ 和 SystemVerilog 的写法并列展示。

两边共用 topic 名称、类型标签、顺序、帧元数据和终态计数，跨语言帧由 `sv` 外部语言接口传送。行为规则本身在[概念](../concepts.md)和[架构](../architecture.md)里。

## 主题页面

- [发布与订阅](publish.md)：订阅、帧元数据、发布者、发布句柄、撤销、批量等待和内省。
- [触发器](triggers.md)：延迟启动、C++ 的 `Trigger` / `Gate`、SV 触发器类型、自定义 SV 触发器、RTL 信号触发条件工厂。
- [Mailbox](mailbox.md)：用于接收帧的排队订阅、容量与溢出策略、关闭。
- [请求与应答](requester.md)：`Requester` / `shuttle_requester`、`RequestHandle` / `shuttle_request_handle`、应答方、关联 id 与取消。
- [类型标签](typetag.md)：逻辑类型标识、`TypeTag<T>`、SV 类型标签注册表和登记方式。
- [反射宏](reflection.md)：C++ 和 SystemVerilog 的字段列表反射宏、生成的消息接口和外部编解码器。
- [编解码与二进制布局](codec.md)：内置编解码器、二进制布局、自定义编解码器和对象引用。

每个主题页说明符号的行为：调用位置、是否到达阻塞点、取消和撤销能否到达、失败如何报告，以及失败后计数器怎么读。示例说明预期用法。

## 语言索引

- [C++ 头文件](cpp.md)：头文件层次、全部公开头文件和 C++ 异常体系。
- [SystemVerilog package 单元](sv.md)：package 单元、公开类和 SV 约定。
