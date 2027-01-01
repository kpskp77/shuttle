# shuttle

[English](README.md) | 简体中文

面向 EDA 验证环境的**类型化发布-订阅框架**。C++ 组件、SystemVerilog 组件以及两者之间的通信，共用同一个 broker、同一套类型系统、同一套投递语义。仿真内的时间、任务和事件由 weave 提供，跨语言的帧经 SV 外部语言接口走 DPI。

```mermaid
flowchart TB
    subgraph SIM["shuttle"]
        direction TB
        CP["<b>C++ 发布</b>"]
        SP["<b>SV 发布</b>"]
        B["<b>broker</b>"]
        CS["<b>C++ 订阅</b>"]
        SS["<b>SV 订阅</b>"]
    end

    CP -->|"publish"| B
    SP -->|"publish (DPI)"| B
    B -->|"deliver"| CS
    B -->|"deliver (DPI)"| SS

    classDef cpp fill:#e8f1fb,stroke:#4a7dbd,stroke-width:1.5px,color:#10233a
    classDef sv fill:#e9f8ef,stroke:#2f9e63,stroke-width:1.5px,color:#0d3b26
    classDef core fill:#fff3dd,stroke:#c98a1a,stroke-width:2px,color:#3d3a00
    class CP,CS cpp
    class SP,SS sv
    class B core
```

所有路径都经过同一个 broker：同语言投递不碰桥，跨语言投递过一次 DPI 边界。shuttle 不是 RPC 框架，不是总线功能模型，也不是 UVM 适配层。它只管一件事：把一帧送到匹配的订阅者手里，并记下是否调用了每个目标、何时调用、从哪个入口进入、最后以什么终态结束。任务、时间、事件等并发编排全部交给 [weave](https://github.com/kpskp77/weave)。

## 安装

shuttle 发布在 [`kpskp77/xmake-repo`](https://github.com/kpskp77/xmake-repo)。先注册仓库，再声明包：

```console
xrepo add-repo eda https://github.com:kpskp77/xmake-repo.git
```

```lua
add_requires("shuttle 0.1.0", { configs = { backend = "svdpi" } })
-- 本地纯 C++ 运行用 { backend = "systemc" }

target("my_test")
    set_languages("c++17")
    set_kind("shared")            -- svdpi：仿真器用 -sv_lib 加载
    add_files("src/*.cpp")
    add_packages("shuttle")
```

`backend = "svdpi"` 会编译 SystemVerilog 接口。把 `sv/shuttle/shuttle_pkg.sv` 加进 simv 的编译顺序，SV 组件就能在同一个 broker 上发布和订阅。`backend = "systemc"` 只构建本地 C++ 包。

## 发布第一帧

```cpp
#include <shuttle/shuttle.hpp>

struct UartTx { std::uint32_t addr, data; };
SHUTTLE_REFLECT(UartTx, addr, data)

shuttle::Publisher<UartTx> pub("uart0.tx");
auto mon = shuttle::subscribe<UartTx>("uart0.tx",
    [](const UartTx& tx, const shuttle::Meta&) { /* blocking 入口：可以等待 */ });

auto h = pub.publish_serial(UartTx{0x11, 0x5A});   // 每 topic FIFO，后台执行
h.result();                                        // 等待完成；失败时重抛第一个失败
```

SystemVerilog 侧用同样的 topic 和类型标签发布、订阅，两种语言在同一个 broker 上碰面。
C++ 句柄的 `C` 默认是 `Codec<T>`。类型自带内置、反射或自定义编解码器时，不用重复写编解码器，帧就能到达 SV 或字节订阅者；没有编解码器的类型仍可只在 C++ 内部投递。SV 句柄默认把消息类本身当作编解码器。想换一种编码方式，就把另一个编解码器写成第二个模板参数。[安装与构建](docs/zh/getting-started.md)讲 SV 编译顺序、仿真器加载路径和两个仿真后端。

## 文档

文档站由 [`docs/`](docs/) 下的 VitePress 生成。

| 页面 | 回答什么 |
| --- | --- |
| [开始使用](docs/zh/getting-started.md) | 安装、构建、SV 编译顺序、仿真器加载路径、仿真后端选择 |
| [概念](docs/zh/concepts.md) | 执行模型与术语 |
| [常见任务](docs/zh/recipes.md) | 按任务组织的示例 |
| [API 参考](docs/zh/api/index.md) | C++ 与 SystemVerilog 共用的主题页面 |
| [架构](docs/zh/architecture.md) | 实现为什么长成这样 |
| [外部语言接口](docs/zh/xlang.md) | 外部端口契约与 SV 实现 |
| [定位](docs/zh/positioning.md) | shuttle 不提供什么，会撞上哪些限制 |
| [新增外部语言](docs/zh/contributing/xlang.md) | 新语言要满足的移植契约 |

本地预览：

```bash
just docs-install && just docs-dev
```

## 构建与验证本仓库

```bash
just example-sc    # systemc 后端，本地运行；最后一行 "WEAVE TEST PASSED"
just example-vcs   # svdpi 后端，接 SV 接口并跑真实 VCS；以 "SHUTTLE DEMO PASSED" 判过
just example-all   # 两个仿真后端都运行示例
just test-all      # 两个仿真后端的完整测试套件
```

没有 VCS 时，`tests/run-eda.sh` 会打印 `[svdpi-test] skipped` 并返回 0，VCS 相关配方退化为只编译，同样算通过。

## 语言标准

库按 **C++17** 构建，公开 API 在 C++17 下完整。`Meta::topic_name` 与 `Meta::type_tag` 是指向 broker 自有存储的 `std::string_view`。`include/shuttle/detail/interface.hpp` 随包安装，只供公开模板使用，不是用户入口；库和用户代码始终用同一套头文件编译。

## 目录布局

```
include/shuttle/    公开 C++ API：shuttle.hpp（总头）+ 每主题一个头文件；detail/ = 与公开模板共用的内部接口
src/                与外部语言、仿真后端都无关的翻译单元
src/broker/         broker 内部：模型、路由/校验/绑定、投递调度
src/xlang/       外部语言边界（xlang.hpp、Language 表、xlang.cpp 里的 FrameScope、共享 broker_facade）+ 每种语言一个目录（sv/）
sv/                 sv/shuttle/shuttle_pkg.sv——SV 侧包（在 weave_pkg.sv + simlog_pkg.sv 之后编译）
examples/           公开 API 的分主题示例，两种语言
tests/              测试套件，每套在每种语言下各有一个主题文件；另有 VCS 运行脚本
docs/               VitePress 文档站，英文在根，中文在 zh/
```

[AGENTS.md](AGENTS.md) 是每次改动都要逐条对照的约束清单。
