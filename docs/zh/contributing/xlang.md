# 新增外部语言

外部语言接口是 `src/xlang/xlang.hpp` 端口契约的一种实现。端口契约和现有的 SV 实现见[外部语言接口](../xlang.md)。

新增一种语言时：

1. 新建 `src/xlang/<language>/`，在其中的 `bridge.cpp` 定义这门语言的 `detail::xlang::Language` 表（`dispatch`、`dispatch_nb`、`revoke`），并暴露给本目录的 FFI。这门语言自己的 FFI 接口、内部头文件、注册表和目标语言包源码都放在同一个目录里；broker 侧编排复用 `src/xlang/broker_facade.hpp/.cpp` 里的共享 facade，不要复制一份。还要在 `xmake.lua` 里登记这门语言：把它的 `add_requires` 和 `src/xlang/<language>/*.cpp` 放进 `xlang_enabled("<language>")` 条件，只有 `xlang` 启用这门语言时，`shuttle` 目标才加入这些源文件和包依赖。不要给这门语言单独增加构建选项，也不要用 `#if` 包住源文件；`backend=systemc` 始终不编任何外部接口。
2. 注册外部订阅者时传入这门语言的表（`Broker::register_sub` 把表保存到订阅者上）。broker 发布时匹配所有语言的订阅者，再调用各自所属的表，所以跨语言投递——比如 SystemVerilog 发给 Python、Python 再发回 SystemVerilog——不需要语言目录之间直接链接。订阅句柄只需在自己的表内唯一；broker 用 `(语言表, handle)` 保存外部订阅。
3. 语言相关的实现都留在自己的目录里：FFI 接口、内部头文件、注册表以及目标语言包源码。它们都不能进入 `xlang.hpp` 或公开头文件。不要另建一份语言自己的 broker 侧 facade；这部分编排由共享 facade 提供。只属于一门语言的 C++ 辅助符号也要避免与另一门语言的桥接符号重名。
4. 不要加入后端宏、把接口翻译单元包在 `#if` 里，也不要跨接口 include。现有端口确实无法表达投递时，改契约本身，不要加旁路。

新增语言不需要改动 broker 或 `xlang.hpp`；只有新语言完全无法通过端口投递时才需要改，而且那时要改的是契约，不是给这门语言开特例。

`sv` 是第一个实现。它的 `bridge.cpp` 定义 SV 的表，`dpi.cpp` 提供 DPI-C 接口和 SV 错误通道，`sv_internal.hpp` 放目录私有声明，三者都留在 `src/xlang/sv/`；broker 侧编排由共享的 `src/xlang/broker_facade.cpp` 提供。共享 facade 需要编排预检、信封构造和目标集合快照，所以它可以看见 broker 内部（`broker/broker.hpp`）；broker 核心仍然只通过 `Language` 表认识一门语言。以后的外部语言沿用同一份共享 facade，自己的目录只放桥接、FFI、注册表和传输。
