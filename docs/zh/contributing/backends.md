# 新增后端

每个后端实现一次 `src/backend/backend.hpp` 里的端口契约。契约本身和现有两个实现的说明见[后端](../backends.md)。

新增后端时：

1. 新建 `src/backend/<name>/`，在 `bridge.cpp` 中定义全部七个入口和 `FrameScope`。`available()` 必须如实反映实际情况：返回 `false` 表示没有外部订阅者通道，这时配置正确的 broker 不会调用投递入口。
2. 把 `<name>` 加进 `xmake.lua` 的 `backend` 选项取值。库目标已经会按该选项枚举 `src/backend/<name>/**.cpp`；核心源码仍然单独枚举。
3. 后端专属内容都留在自己的目录里：FFI 接口、外部门面、内部头文件，以及 `sv/` 下的 SV 包源码。它们都不进入 `backend.hpp`，也不进入公开头文件。
4. 不要加后端宏、包住后端翻译单元的 `#if`，也不要让后端互相 include。现有端口表达不了投递时，改契约本身，不要另开旁路。

新增后端时 broker 和 `backend.hpp` 都不改；只有新后端根本提供不了投递时才是例外。那种情况下错的是契约本身，应当修改契约，而不是给某个后端开特例。

只有 svdpi 带 FFI。它的 `dpi.cpp`（DPI-C 接口）和 `facade.cpp`（外部门面与 FFI 错误通道）留在 svdpi 目录里，systemc 构建不编译它们。这是有意保留的永久不对称：svdpi 目录可以看见 broker 内部（`broker/broker.hpp`），因为 `facade.cpp` 要编排 preflight、封套构造和目标集快照；systemc 后端只通过七个入口认识 broker。以后带外部订阅者的新后端沿用 svdpi 的安排：FFI 接口放在自己的目录里，broker 看到的仍然只有这个端口。
